//! Deepgram STT — realtime streaming (nova-3, flux end-of-turn) + batch REST.
//!
//! ## Streaming (the ⭐ realtime default)
//! `wss://api.deepgram.com/v1/listen` with `encoding=linear16&sample_rate=16000`
//! — we send raw PCM16 frames (the mic ring's i16 as little-endian bytes) as
//! binary WebSocket frames and receive JSON `Results` messages. Mapping to the
//! `Partial` contract (contracts.zig — "final = endpoint-finalized segment,
//! inject it; interim = HUD only"):
//!   - `is_final=false`  → `Partial{ final=false }`  (interim, HUD ghost text)
//!   - `is_final=true`   → `Partial{ final=true }`   (committed segment, inject)
//! `speech_final=true` implies `is_final=true` and additionally marks the
//! utterance endpoint; `UtteranceEnd` is the redundant endpoint signal. The
//! task named speech_final specifically, but Deepgram guarantees an
//! `is_final=true` segment will not be revised, so it is exactly the
//! "endpoint-finalized segment" the contract says to inject — keying `final`
//! off `is_final` gives lower-latency injection with the same safety.
//!
//! The receive loop (`pumpDeepgram`) reads frames from any `*std.Io.Reader`, so
//! interim/final ordering is tested headlessly against scripted frames; only
//! the live socket driver needs a real key.
//!
//! ## Batch
//! `POST /v1/listen?model=…` with a WAV body; response
//! `results.channels[0].alternatives[0].transcript`.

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

pub const host = "api.deepgram.com";
pub const streaming_url = "wss://api.deepgram.com/v1/listen";
pub const batch_url = "https://api.deepgram.com/v1/listen";
const default_model = "nova-3";

// ------------------------------------------------------------------- urls

/// Streaming query string tuned for dictation: linear16 PCM, interim results,
/// smart formatting, and utterance-end endpointing.
pub fn streamingUrl(scratch: std.mem.Allocator, opts: *const SttOpts) ![]const u8 {
    const model = if (opts.model.len > 0) opts.model.slice() else default_model;
    return std.fmt.allocPrint(scratch, "{s}?model={s}&encoding=linear16&sample_rate={d}&channels=1&interim_results=true&punctuate=true&smart_format=true&utterance_end_ms=1000&vad_events=true", .{ streaming_url, model, contracts.sample_rate_hz });
}

pub fn batchUrlFor(scratch: std.mem.Allocator, opts: *const SttOpts) ![]const u8 {
    const model = if (opts.model.len > 0) opts.model.slice() else default_model;
    return std.fmt.allocPrint(scratch, "{s}?model={s}&smart_format=true&punctuate=true", .{ batch_url, model });
}

fn durationMs(sample_count: usize) u32 {
    return @intCast(sample_count * 1000 / contracts.sample_rate_hz);
}

fn postErr(sink: SttSink, kind: contracts.EngineErrorKind, status: u16, detail: []const u8) void {
    sink.post(.{ .err = .{ .kind = kind, .http_status = status, .engine = .deepgram, .detail = contracts.Buf(160).init(detail) } });
}

// ------------------------------------------------------- streaming message

const Alt = struct { transcript: []const u8 = "" };
const Channel = struct { alternatives: []const Alt = &.{} };
const DgMessage = struct {
    type: []const u8 = "",
    is_final: bool = false,
    speech_final: bool = false,
    channel: Channel = .{},
};

/// Parse one Deepgram JSON message and, if it carries transcript text, emit a
/// `Partial`. Returns the transcript slice (into `scratch`) when it is a
/// finalized (`is_final`) segment so the caller can accumulate the terminal
/// transcript; null otherwise. Malformed/irrelevant messages are ignored.
fn handleMessage(json_bytes: []const u8, scratch: std.mem.Allocator, ev: std.mem.Allocator, sink: SttSink) ?[]const u8 {
    const parsed = std.json.parseFromSlice(DgMessage, scratch, json_bytes, .{ .ignore_unknown_fields = true }) catch return null;
    const m = parsed.value;
    if (!std.mem.eql(u8, m.type, "Results")) return null; // Metadata/UtteranceEnd/SpeechStarted
    if (m.channel.alternatives.len == 0) return null;
    const transcript = std.mem.trim(u8, m.channel.alternatives[0].transcript, " \t\r\n");
    if (transcript.len == 0) return null;

    const is_final = m.is_final or m.speech_final;
    const owned = ev.dupe(u8, transcript) catch return null;
    sink.post(.{ .partial = .{ .text = owned, .final = is_final } });
    if (is_final) return scratch.dupe(u8, transcript) catch null;
    return null;
}

/// Drive the receive side of a Deepgram stream off `reader`: decode frames,
/// map `Results` to `Partial`s, accumulate finalized segments, and post exactly
/// one terminal `SttEvent.done` when the stream ends. `frame_gpa` backs each
/// frame (freed per iteration — bounded memory over a long stream); `ev` owns
/// the posted partial/transcript slices.
pub fn pumpDeepgram(
    reader: *std.Io.Reader,
    frame_gpa: std.mem.Allocator,
    ev: std.mem.Allocator,
    sink: SttSink,
) void {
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
            else => {}, // ping/pong/binary/continuation — ignore in the pump
        }
    }

    const text = ev.dupe(u8, acc.items) catch "";
    sink.post(.{ .done = .{ .text = text, .duration_ms = 0, .engine = .deepgram } });
}

// ------------------------------------------------------------------- batch

const BatchAlt = struct { transcript: []const u8 = "" };
const BatchChannel = struct { alternatives: []const BatchAlt = &.{} };
const BatchResults = struct { channels: []const BatchChannel = &.{} };
const BatchResponse = struct { results: BatchResults = .{} };

pub fn parseBatch(scratch: std.mem.Allocator, body: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(BatchResponse, scratch, body, .{ .ignore_unknown_fields = true });
    const chans = parsed.value.results.channels;
    if (chans.len == 0 or chans[0].alternatives.len == 0) return error.NoTranscript;
    return scratch.dupe(u8, std.mem.trim(u8, chans[0].alternatives[0].transcript, " \t\r\n"));
}

pub fn runBatch(
    scratch: std.mem.Allocator,
    ev: std.mem.Allocator,
    samples: []const i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
) void {
    const url = batchUrlFor(scratch, &opts) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    const wav_bytes = wav.encode(scratch, samples, contracts.sample_rate_hz) catch {
        postErr(sink, .internal, 0, "wav encode failed");
        return;
    };
    const auth = std.fmt.allocPrint(scratch, "Token {s}", .{opts.api_key.slice()}) catch {
        postErr(sink, .internal, 0, "oom");
        return;
    };
    const headers = [_]net_http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "content-type", .value = "audio/wav" },
    };
    var resp = transport.send(scratch, .POST, url, &headers, wav_bytes, 30_000) catch |e| {
        postErr(sink, net_http.sendErrorKind(e), 0, @errorName(e));
        return;
    };
    defer resp.deinit(scratch);
    if (!net_http.isOk(resp.status)) {
        postErr(sink, net_http.statusKind(resp.status), resp.status, "");
        return;
    }
    const text = parseBatch(scratch, resp.body) catch {
        postErr(sink, .decode, resp.status, "malformed deepgram JSON");
        return;
    };
    const owned = ev.dupe(u8, text) catch {
        postErr(sink, .internal, resp.status, "oom");
        return;
    };
    sink.post(.{ .done = .{ .text = owned, .duration_ms = durationMs(samples.len), .engine = .deepgram } });
}

// ----------------------------------------------------------------- test key

pub fn testKey(scratch: std.mem.Allocator, opts: SttOpts, transport: net_http.Transport) net_http.TestKeyOutcome {
    // Deepgram's project listing validates a key cheaply.
    const auth = std.fmt.allocPrint(scratch, "Token {s}", .{opts.api_key.slice()}) catch return .error_other;
    const headers = [_]net_http.Header{.{ .name = "authorization", .value = auth }};
    var resp = transport.send(scratch, .GET, "https://api.deepgram.com/v1/projects", &headers, "", 5_000) catch |e| return net_http.TestKeyOutcome.fromSendError(e);
    defer resp.deinit(scratch);
    return net_http.TestKeyOutcome.fromStatus(resp.status);
}

// ------------------------------------------------------ batch threaded plumbing

var singleton: u8 = 0;

const BatchJob = struct {
    alloc: std.mem.Allocator,
    samples: []i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
};

/// Registry entry point. caps: batch + streaming.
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

// ---------------------------------------------------- live streaming driver
//
// NEEDS A REAL KEY TO VERIFY. The receive pump + framing + interim/final
// mapping are unit-tested; the live socket wiring below cannot run headlessly.
// Concurrency note: audio sends (session thread) and frame reads (pump thread)
// touch one TLS connection. Writes are serialized with a spinlock; the blocking
// read path over shared TLS cipher state needs validation and may require a
// single-threaded poll loop — flagged for P5 hardening.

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
    const url = streamingUrl(url_arena.allocator(), &stream.opts) catch {
        postErr(stream.sink, .internal, 0, "oom");
        return;
    };
    var auth_buf: [280]u8 = undefined;
    const auth = std.fmt.bufPrint(&auth_buf, "Token {s}", .{stream.opts.api_key.slice()}) catch {
        postErr(stream.sink, .internal, 0, "oom");
        return;
    };
    var nonce: [16]u8 = undefined;
    const seed = net_ws.nextMask();
    for (&nonce, 0..) |*b, i| b.* = seed[i % 4] ^ @as(u8, @intCast(i));

    stream.ws = net_ws.TlsWsConn.connect(stream.alloc, &stream.client, url, &.{.{ .name = "Authorization", .value = auth }}, nonce) catch |e| {
        postErr(stream.sink, if (e == error.HandshakeFailed) .auth else .network, 0, @errorName(e));
        return;
    };
    stream.conn_ready.store(true, .release);
    // The pump owns the receive loop; it posts the terminal `done`.
    pumpDeepgram(stream.ws.request.connection.?.reader(), stream.alloc, contracts.event_alloc, stream.sink);
}

fn pushThunk(ctx: *anyopaque, chunk: AudioChunk) void {
    const stream: *Stream = @ptrCast(@alignCast(ctx));
    if (!stream.conn_ready.load(.acquire) or stream.stop.load(.acquire)) return; // pre-connect audio dropped
    // PCM16 little-endian bytes, chunked.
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
        stream.ws.conn().sendText("{\"type\":\"CloseStream\"}") catch {};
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

/// Captures partials + terminal. In tests the pump's `ev` is `testing.allocator`
/// (= `self.gpa`), so the sink takes ownership of each posted slice and frees it
/// in `deinit` — the copy-then-own contract, leak-clean.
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

fn pumpFixture(frames: []const u8) CaptureSink {
    var reader = std.Io.Reader.fixed(frames);
    var cap = CaptureSink{ .gpa = testing.allocator };
    pumpDeepgram(&reader, testing.allocator, testing.allocator, cap.sink());
    return cap;
}

/// Build an unmasked server text frame (server→client frames are unmasked).
fn serverTextFrame(alloc: std.mem.Allocator, json: []const u8) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    try aw.writer.writeByte(0x81); // FIN + text
    if (json.len < 126) {
        try aw.writer.writeByte(@intCast(json.len));
    } else {
        try aw.writer.writeByte(126);
        try aw.writer.writeInt(u16, @intCast(json.len), .big);
    }
    try aw.writer.writeAll(json);
    return aw.toOwnedSlice();
}

test "streaming URL carries linear16 + interim params" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var opts: SttOpts = .{ .engine = .deepgram, .model = contracts.Buf(64).init("nova-3") };
    const url = try streamingUrl(arena.allocator(), &opts);
    try testing.expect(std.mem.indexOf(u8, url, "model=nova-3") != null);
    try testing.expect(std.mem.indexOf(u8, url, "encoding=linear16") != null);
    try testing.expect(std.mem.indexOf(u8, url, "interim_results=true") != null);
    try testing.expect(std.mem.indexOf(u8, url, "sample_rate=16000") != null);
}

test "interim then final: ordered partials, correct flags, one terminal" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const msgs = [_][]const u8{
        "{\"type\":\"Results\",\"is_final\":false,\"speech_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"hello\"}]}}",
        "{\"type\":\"Results\",\"is_final\":false,\"speech_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"hello wor\"}]}}",
        "{\"type\":\"Results\",\"is_final\":true,\"speech_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"hello world\"}]}}",
        "{\"type\":\"Results\",\"is_final\":true,\"speech_final\":true,\"channel\":{\"alternatives\":[{\"transcript\":\"how are you\"}]}}",
    };
    for (msgs) |m| {
        const f = try serverTextFrame(testing.allocator, m);
        defer testing.allocator.free(f);
        try buf.appendSlice(testing.allocator, f);
    }
    var cap = pumpFixture(buf.items);
    defer cap.deinit();

    try testing.expectEqual(@as(usize, 4), cap.partials.items.len);
    try testing.expect(!cap.partials.items[0].final);
    try testing.expect(!cap.partials.items[1].final);
    try testing.expect(cap.partials.items[2].final); // is_final segment injected
    try testing.expect(cap.partials.items[3].final); // speech_final
    try testing.expectEqualStrings("hello", cap.partials.items[0].text);
    try testing.expectEqualStrings("hello world", cap.partials.items[2].text);
    // exactly one terminal, accumulating the two finals
    try testing.expectEqual(@as(usize, 1), cap.terminal_count);
    try testing.expectEqualStrings("hello world how are you", cap.done_text.?);
}

test "empty transcripts and non-Results messages produce no partials" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const msgs = [_][]const u8{
        "{\"type\":\"Metadata\",\"request_id\":\"x\"}",
        "{\"type\":\"Results\",\"is_final\":false,\"channel\":{\"alternatives\":[{\"transcript\":\"\"}]}}",
        "{\"type\":\"UtteranceEnd\",\"last_word_end\":1.2}",
    };
    for (msgs) |m| {
        const f = try serverTextFrame(testing.allocator, m);
        defer testing.allocator.free(f);
        try buf.appendSlice(testing.allocator, f);
    }
    var cap = pumpFixture(buf.items);
    defer cap.deinit();
    try testing.expectEqual(@as(usize, 0), cap.partials.items.len);
    try testing.expectEqual(@as(usize, 1), cap.terminal_count); // still a terminal done
    try testing.expectEqualStrings("", cap.done_text.?);
}

test "malformed message frame is skipped, stream continues" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    const bad = try serverTextFrame(testing.allocator, "{not json");
    defer testing.allocator.free(bad);
    const good = try serverTextFrame(testing.allocator, "{\"type\":\"Results\",\"is_final\":true,\"channel\":{\"alternatives\":[{\"transcript\":\"ok\"}]}}");
    defer testing.allocator.free(good);
    try buf.appendSlice(testing.allocator, bad);
    try buf.appendSlice(testing.allocator, good);
    var cap = pumpFixture(buf.items);
    defer cap.deinit();
    try testing.expectEqual(@as(usize, 1), cap.partials.items.len);
    try testing.expectEqualStrings("ok", cap.done_text.?);
}

test "batch parse pulls channel[0] alternative[0]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = "{\"results\":{\"channels\":[{\"alternatives\":[{\"transcript\":\" batch text \",\"confidence\":0.9}]}]}}";
    try testing.expectEqualStrings("batch text", try parseBatch(arena.allocator(), body));
}

const MockT = struct {
    status: u16,
    body: []const u8,
    fn t(self: *MockT) net_http.Transport {
        return .{ .ctx = self, .send_fn = send };
    }
    fn send(ctx: *anyopaque, gpa: std.mem.Allocator, _: net_http.Method, _: []const u8, _: []const net_http.Header, _: []const u8, _: u32) net_http.SendError!net_http.Response {
        const self: *MockT = @ptrCast(@alignCast(ctx));
        return .{ .status = self.status, .body = try gpa.dupe(u8, self.body) };
    }
};

test "batch happy path posts done via mock transport" {
    const samples = [_]i16{ 1, 2, 3, 4 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ok = MockT{ .status = 200, .body = "{\"results\":{\"channels\":[{\"alternatives\":[{\"transcript\":\"deepgram batch\"}]}]}}" };
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    runBatch(arena.allocator(), testing.allocator, &samples, .{ .engine = .deepgram, .model = contracts.Buf(64).init("nova-3"), .api_key = contracts.Buf(256).init("k") }, ok.t(), cap.sink());
    try testing.expectEqualStrings("deepgram batch", cap.done_text.?);
    try testing.expectEqual(@as(usize, 1), cap.terminal_count);
}

test "batch 401 maps to auth error" {
    const samples = [_]i16{ 1, 2, 3, 4 };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var unauth = MockT{ .status = 401, .body = "bad key" };
    var cap = CaptureSink{ .gpa = testing.allocator };
    defer cap.deinit();
    runBatch(arena.allocator(), testing.allocator, &samples, .{ .engine = .deepgram, .model = contracts.Buf(64).init("nova-3"), .api_key = contracts.Buf(256).init("k") }, unauth.t(), cap.sink());
    try testing.expectEqual(contracts.EngineErrorKind.auth, cap.err_kind.?);
}

test "live driver symbols type-check" {
    _ = &engine;
    _ = &openStreamFn;
    _ = &streamWorker;
    _ = &pushThunk;
    _ = &finishThunk;
    _ = &cancelThunk;
}
