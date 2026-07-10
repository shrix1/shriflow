//! ElevenLabs STT — Scribe v1 batch + Scribe v2 Realtime WS.
//!
//! Batch: `POST https://api.elevenlabs.io/v1/speech-to-text` as
//! multipart/form-data (`model_id` + a WAV `file`), auth header `xi-api-key`.
//! Response `{ "text": ... }` (plus language + word timings we ignore).
//!
//! Realtime: Scribe v2 Realtime over WebSocket. ⚠️ The exact realtime message
//! schema is not pinned in the plan (marked uncertain), so `handleMessage`
//! keys `final` off a `type` of "final*"/an `is_final` bool and reads `text` —
//! a reasonable shape that MUST be verified against the live API (see the
//! fixture). The frame codec + pump are the same tested machinery Deepgram
//! uses, so ordering/flag logic is covered headlessly regardless.

const std = @import("std");
const contracts = @import("../contracts.zig");
const net_http = @import("net_http.zig");
const net_ws = @import("net_ws.zig");
const wav = @import("wav.zig");

const SttEngine = contracts.SttEngine;
const SttOpts = contracts.SttOpts;
const SttSink = contracts.SttSink;
const SttEvent = contracts.SttEvent;
const StreamSession = contracts.StreamSession;
const AudioChunk = contracts.AudioChunk;

pub const batch_url = "https://api.elevenlabs.io/v1/speech-to-text";
pub const realtime_url = "wss://api.elevenlabs.io/v1/speech-to-text/realtime";
const default_batch_model = "scribe_v1";
const default_realtime_model = "scribe_v2_realtime";

fn durationMs(sample_count: usize) u32 {
    return @intCast(sample_count * 1000 / contracts.sample_rate_hz);
}

fn postErr(sink: SttSink, kind: contracts.EngineErrorKind, status: u16, detail: []const u8) void {
    sink.post(.{ .err = .{ .kind = kind, .http_status = status, .engine = .elevenlabs, .detail = contracts.Buf(160).init(detail) } });
}

var boundary_counter: std.atomic.Value(u64) = .{ .raw = 0x11_ba_b1_e5 };
fn makeBoundary(buf: *[48]u8) []const u8 {
    const n = boundary_counter.fetchAdd(1, .monotonic);
    return std.fmt.bufPrint(buf, "----shriflowELBoundary{x}", .{n}) catch unreachable;
}

// ------------------------------------------------------------------- batch

const BatchResponse = struct { text: []const u8 = "" };

pub fn parseBatch(scratch: std.mem.Allocator, body: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(BatchResponse, scratch, body, .{ .ignore_unknown_fields = true });
    return scratch.dupe(u8, std.mem.trim(u8, parsed.value.text, " \t\r\n"));
}

pub fn runBatch(
    scratch: std.mem.Allocator,
    ev: std.mem.Allocator,
    samples: []const i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
) void {
    const model = if (opts.model.len > 0) opts.model.slice() else default_batch_model;
    const wav_bytes = wav.encode(scratch, samples, contracts.sample_rate_hz) catch {
        postErr(sink, .internal, 0, "wav encode failed");
        return;
    };
    var boundary_buf: [48]u8 = undefined;
    const boundary = makeBoundary(&boundary_buf);
    var parts: std.ArrayList(net_http.Part) = .empty;
    parts.append(scratch, .{ .field = .{ .name = "model_id", .value = model } }) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    parts.append(scratch, .{ .file = .{ .name = "file", .filename = "audio.wav", .content_type = "audio/wav", .bytes = wav_bytes } }) catch {};
    if (opts.language.len > 0) {
        parts.append(scratch, .{ .field = .{ .name = "language_code", .value = opts.language.slice() } }) catch {};
    }

    const body = net_http.buildMultipart(scratch, boundary, parts.items) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    const content_type = net_http.multipartContentType(scratch, boundary) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    const headers = [_]net_http.Header{
        .{ .name = "xi-api-key", .value = opts.api_key.slice() },
        .{ .name = "content-type", .value = content_type },
    };

    var resp = transport.send(scratch, .POST, batch_url, &headers, body, 30_000) catch |e| {
        postErr(sink, net_http.sendErrorKind(e), 0, @errorName(e));
        return;
    };
    defer resp.deinit(scratch);
    if (!net_http.isOk(resp.status)) {
        postErr(sink, net_http.statusKind(resp.status), resp.status, "");
        return;
    }
    const text = parseBatch(scratch, resp.body) catch {
        postErr(sink, .decode, resp.status, "malformed scribe JSON");
        return;
    };
    const owned = ev.dupe(u8, text) catch {
        postErr(sink, .internal, resp.status, "oom");
        return;
    };
    sink.post(.{ .done = .{ .text = owned, .duration_ms = durationMs(samples.len), .engine = .elevenlabs } });
}

// --------------------------------------------------------------- realtime

const RtMessage = struct {
    type: []const u8 = "",
    text: []const u8 = "",
    transcript: []const u8 = "",
    is_final: bool = false,
};

/// Parse one realtime message → optional `Partial`. Returns the finalized
/// transcript (into `scratch`) for accumulation, else null. ⚠️ shape assumed.
fn handleMessage(json_bytes: []const u8, scratch: std.mem.Allocator, ev: std.mem.Allocator, sink: SttSink) ?[]const u8 {
    const parsed = std.json.parseFromSlice(RtMessage, scratch, json_bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const m = parsed.value;
    const raw = if (m.text.len > 0) m.text else m.transcript;
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len == 0) return null;
    const is_final = m.is_final or std.mem.indexOf(u8, m.type, "final") != null;
    const owned = ev.dupe(u8, text) catch return null;
    sink.post(.{ .partial = .{ .text = owned, .final = is_final } });
    if (is_final) return scratch.dupe(u8, text) catch null;
    return null;
}

/// Receive loop over `reader` (same contract as Deepgram's pump).
pub fn pumpElevenLabs(reader: *std.Io.Reader, frame_gpa: std.mem.Allocator, ev: std.mem.Allocator, sink: SttSink) void {
    var acc: std.ArrayList(u8) = .empty;
    defer acc.deinit(frame_gpa);
    while (true) {
        var frame = net_ws.readFrame(reader, frame_gpa, net_ws.max_message_bytes) catch break;
        defer frame.deinit(frame_gpa);
        switch (frame.opcode) {
            .text => {
                var seg_arena = std.heap.ArenaAllocator.init(frame_gpa);
                defer seg_arena.deinit();
                if (handleMessage(frame.payload, seg_arena.allocator(), ev, sink)) |seg| {
                    if (acc.items.len > 0) acc.append(frame_gpa, ' ') catch {};
                    acc.appendSlice(frame_gpa, seg) catch {};
                }
            },
            .close => break,
            else => {},
        }
    }
    const text = ev.dupe(u8, acc.items) catch "";
    sink.post(.{ .done = .{ .text = text, .duration_ms = 0, .engine = .elevenlabs } });
}

// ----------------------------------------------------------------- test key

pub fn testKey(scratch: std.mem.Allocator, opts: SttOpts, transport: net_http.Transport) net_http.TestKeyOutcome {
    const headers = [_]net_http.Header{.{ .name = "xi-api-key", .value = opts.api_key.slice() }};
    var resp = transport.send(scratch, .GET, "https://api.elevenlabs.io/v1/user", &headers, "", 5_000) catch |e| return net_http.TestKeyOutcome.fromSendError(e);
    defer resp.deinit(scratch);
    return net_http.TestKeyOutcome.fromStatus(resp.status);
}

// -------------------------------------------------------- threaded plumbing

var singleton: u8 = 0;

const BatchJob = struct {
    alloc: std.mem.Allocator,
    samples: []i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
};

/// Registry entry point. caps: batch + streaming (Scribe v2 realtime).
pub fn engine(gpa: std.mem.Allocator) ?SttEngine {
    _ = gpa;
    return .{
        .ctx = &singleton,
        .caps_fn = capsFn,
        .transcribe_fn = transcribeFn,
        .open_stream_fn = openStreamFn,
    };
}

fn capsFn(_: *anyopaque) contracts.SttCaps {
    return .{ .batch = true, .streaming = true };
}

fn transcribeFn(_: *anyopaque, samples: []const i16, opts: SttOpts, sink: SttSink) void {
    const transport = net_http.sharedTransport() orelse {
        postErr(sink, .internal, 0, "no HTTP transport");
        return;
    };
    const a = contracts.event_alloc;
    const samples_copy = a.dupe(i16, samples) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    const job = a.create(BatchJob) catch {
        a.free(samples_copy);
        postErr(sink, .internal, 0, "oom");
        return;
    };
    job.* = .{ .alloc = a, .samples = samples_copy, .opts = opts, .transport = transport, .sink = sink };
    const thread = std.Thread.spawn(.{}, batchWorker, .{job}) catch {
        a.free(samples_copy);
        a.destroy(job);
        postErr(sink, .internal, 0, "thread spawn failed");
        return;
    };
    thread.detach();
}

fn batchWorker(job: *BatchJob) void {
    var arena = std.heap.ArenaAllocator.init(job.alloc);
    defer arena.deinit();
    runBatch(arena.allocator(), job.alloc, job.samples, job.opts, job.transport, job.sink);
    job.alloc.free(job.samples);
    job.alloc.destroy(job);
}

// -------- live realtime driver (needs a real key; pump is tested) ----------

const Stream = struct {
    alloc: std.mem.Allocator,
    threaded: std.Io.Threaded,
    client: std.http.Client,
    ws: net_ws.TlsWsConn,
    conn_ready: std.atomic.Value(bool) = .{ .raw = false },
    send_lock: std.atomic.Value(bool) = .{ .raw = false },
    stop: std.atomic.Value(bool) = .{ .raw = false },
    sink: SttSink,
    opts: SttOpts,

    fn acquire(self: *Stream) void {
        while (self.send_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) std.atomic.spinLoopHint();
    }
    fn release(self: *Stream) void {
        self.send_lock.store(false, .release);
    }
};

fn openStreamFn(_: *anyopaque, opts: SttOpts, sink: SttSink) ?*StreamSession {
    if (!net_http.io_supported) return null;
    const a = contracts.event_alloc;
    const stream = a.create(Stream) catch return null;
    stream.* = .{
        .alloc = a,
        .threaded = std.Io.Threaded.init(a, .{}),
        .client = undefined,
        .ws = undefined,
        .sink = sink,
        .opts = opts,
    };
    stream.client = .{ .allocator = a, .io = stream.threaded.io() };
    const session = a.create(StreamSession) catch {
        stream.threaded.deinit();
        a.destroy(stream);
        return null;
    };
    session.* = .{ .ctx = stream, .push_fn = pushThunk, .finish_fn = finishThunk, .cancel_fn = cancelThunk };
    const thread = std.Thread.spawn(.{}, streamWorker, .{stream}) catch {
        stream.threaded.deinit();
        a.destroy(stream);
        a.destroy(session);
        return null;
    };
    thread.detach();
    return session;
}

fn streamWorker(stream: *Stream) void {
    var url_arena = std.heap.ArenaAllocator.init(stream.alloc);
    defer url_arena.deinit();
    const model = if (stream.opts.model.len > 0) stream.opts.model.slice() else default_realtime_model;
    const url = std.fmt.allocPrint(url_arena.allocator(), "{s}?model_id={s}", .{ realtime_url, model }) catch {
        postErr(stream.sink, .internal, 0, "oom");
        return;
    };
    var nonce: [16]u8 = undefined;
    const seed = net_ws.nextMask();
    for (&nonce, 0..) |*b, i| b.* = seed[i % 4] ^ @as(u8, @intCast(i));
    stream.ws = net_ws.TlsWsConn.connect(stream.alloc, &stream.client, url, &.{.{ .name = "xi-api-key", .value = stream.opts.api_key.slice() }}, nonce) catch |e| {
        postErr(stream.sink, if (e == error.HandshakeFailed) .auth else .network, 0, @errorName(e));
        return;
    };
    stream.conn_ready.store(true, .release);
    pumpElevenLabs(stream.ws.request.connection.?.reader(), stream.alloc, contracts.event_alloc, stream.sink);
}

fn pushThunk(ctx: *anyopaque, chunk: AudioChunk) void {
    const stream: *Stream = @ptrCast(@alignCast(ctx));
    if (!stream.conn_ready.load(.acquire) or stream.stop.load(.acquire)) return;
    var buf: [4096]u8 = undefined;
    var i: usize = 0;
    while (i < chunk.samples.len) {
        const n = @min(chunk.samples.len - i, buf.len / 2);
        for (0..n) |j| std.mem.writeInt(i16, buf[j * 2 ..][0..2], chunk.samples[i + j], .little);
        stream.acquire();
        stream.ws.conn().sendBinary(buf[0 .. n * 2]) catch {};
        stream.release();
        i += n;
    }
}

fn finishThunk(ctx: *anyopaque) void {
    const stream: *Stream = @ptrCast(@alignCast(ctx));
    if (stream.conn_ready.load(.acquire)) {
        stream.acquire();
        stream.ws.conn().sendText("{\"type\":\"finalize\"}") catch {};
        stream.release();
    }
}

fn cancelThunk(ctx: *anyopaque) void {
    const stream: *Stream = @ptrCast(@alignCast(ctx));
    stream.stop.store(true, .release);
    if (stream.conn_ready.load(.acquire)) stream.ws.conn().close();
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

const CaptureSink = struct {
    partials: std.ArrayList(struct { text: []const u8, final: bool }) = .empty,
    done_text: ?[]const u8 = null,
    err_kind: ?contracts.EngineErrorKind = null,
    terminal_count: usize = 0,
    gpa: std.mem.Allocator,

    fn sink(self: *CaptureSink) SttSink {
        return .{ .ctx = self, .post_fn = post };
    }
    fn post(ctx: *anyopaque, event: SttEvent) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        switch (event) {
            .partial => |p| self.partials.append(self.gpa, .{ .text = p.text, .final = p.final }) catch {},
            .done => |d| {
                self.done_text = d.text;
                self.terminal_count += 1;
            },
            .err => |e| {
                self.err_kind = e.kind;
                self.terminal_count += 1;
            },
        }
    }
    fn deinit(self: *CaptureSink) void {
        for (self.partials.items) |p| self.gpa.free(p.text);
        self.partials.deinit(self.gpa);
        if (self.done_text) |t| if (t.len > 0) self.gpa.free(t);
    }
};

fn serverTextFrame(alloc: std.mem.Allocator, json: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.writeByte(0x81);
    try aw.writer.writeByte(@intCast(json.len));
    try aw.writer.writeAll(json);
    return aw.toOwnedSlice();
}

const MockT = struct {
    status: u16,
    body: []const u8,
    saw_key: bool = false,
    fn t(self: *MockT) net_http.Transport {
        return .{ .ctx = self, .send_fn = send };
    }
    fn send(ctx: *anyopaque, gpa: std.mem.Allocator, _: net_http.Method, _: []const u8, headers: []const net_http.Header, _: []const u8, _: u32) net_http.SendError!net_http.Response {
        const self: *MockT = @ptrCast(@alignCast(ctx));
        for (headers) |h| if (std.ascii.eqlIgnoreCase(h.name, "xi-api-key")) {
            self.saw_key = true;
        };
        return .{ .status = self.status, .body = try gpa.dupe(u8, self.body) };
    }
};

test "batch happy path posts done + sends xi-api-key" {
    const samples = [_]i16{ 1, 2, 3, 4, 5, 6 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ok = MockT{ .status = 200, .body = "{\"language_code\":\"en\",\"text\":\" scribe result \"}" };
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    runBatch(arena.allocator(), testing.allocator, &samples, .{ .engine = .elevenlabs, .model = contracts.Buf(64).init("scribe_v1"), .api_key = contracts.Buf(256).init("xi-key") }, ok.t(), cap.sink());
    try testing.expectEqualStrings("scribe result", cap.done_text.?);
    try testing.expect(ok.saw_key);
}

test "batch 429 maps to rate_limited" {
    const samples = [_]i16{ 1, 2, 3, 4 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var limited = MockT{ .status = 429, .body = "slow down" };
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    runBatch(arena.allocator(), testing.allocator, &samples, .{ .engine = .elevenlabs, .model = contracts.Buf(64).init("scribe_v1"), .api_key = contracts.Buf(256).init("k") }, limited.t(), cap.sink());
    try testing.expectEqual(contracts.EngineErrorKind.rate_limited, cap.err_kind.?);
}

test "batch malformed JSON maps to decode" {
    const samples = [_]i16{ 1, 2, 3, 4 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bad = MockT{ .status = 200, .body = "<html>not json" };
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    runBatch(arena.allocator(), testing.allocator, &samples, .{ .engine = .elevenlabs, .model = contracts.Buf(64).init("scribe_v1"), .api_key = contracts.Buf(256).init("k") }, bad.t(), cap.sink());
    try testing.expectEqual(contracts.EngineErrorKind.decode, cap.err_kind.?);
}

test "realtime pump: partial then final flags + terminal" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const msgs = [_][]const u8{
        "{\"type\":\"partial_transcript\",\"text\":\"quick\"}",
        "{\"type\":\"partial_transcript\",\"text\":\"quick brown\"}",
        "{\"type\":\"final_transcript\",\"text\":\"quick brown fox\"}",
    };
    for (msgs) |m| {
        const f = try serverTextFrame(testing.allocator, m);
        defer testing.allocator.free(f);
        try buf.appendSlice(testing.allocator, f);
    }
    var reader = std.Io.Reader.fixed(buf.items);
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    pumpElevenLabs(&reader, testing.allocator, testing.allocator, cap.sink());

    try testing.expectEqual(@as(usize, 3), cap.partials.items.len);
    try testing.expect(!cap.partials.items[0].final);
    try testing.expect(!cap.partials.items[1].final);
    try testing.expect(cap.partials.items[2].final);
    try testing.expectEqual(@as(usize, 1), cap.terminal_count);
    try testing.expectEqualStrings("quick brown fox", cap.done_text.?);
}

test "live driver symbols type-check" {
    _ = &engine;
    _ = &openStreamFn;
    _ = &streamWorker;
    _ = &pushThunk;
    _ = &finishThunk;
    _ = &cancelThunk;
}
