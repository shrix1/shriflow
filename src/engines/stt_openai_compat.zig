//! OpenAI-compatible batch STT — Groq / OpenAI / Mistral / custom base URL.
//!
//! `POST {base}/audio/transcriptions` with `multipart/form-data`: a 16 kHz mono
//! PCM16 WAV file part plus `model`, `response_format=verbose_json`, and an
//! optional `language` field. Response is `{ "text": ... }` (verbose_json adds
//! segments/duration we ignore). The provider comes from `SttOpts` each call,
//! so ONE engine instance serves groq/openai/mistral/custom.
//!
//! `fx.fetch`'s 64 KiB request cap can't carry audio, so this runs a real
//! `std.http.Client` (via `net_http.Transport`) on a worker thread and posts
//! exactly one terminal `SttEvent` to the sink (contracts.zig). Batch only —
//! these providers don't stream.

const std = @import("std");
const contracts = @import("../contracts.zig");
const net_http = @import("net_http.zig");
const wav = @import("wav.zig");

const SttEngine = contracts.SttEngine;
const SttOpts = contracts.SttOpts;
const SttSink = contracts.SttSink;
const SttEvent = contracts.SttEvent;
const EngineId = contracts.EngineId;

pub const default_base_urls = std.StaticStringMap([]const u8).initComptime(.{
    .{ "groq", "https://api.groq.com/openai/v1" },
    .{ "openai", "https://api.openai.com/v1" },
    .{ "mistral", "https://api.mistral.ai/v1" },
});

/// Whole-exchange budget; a slow upload is a network failure, not a hang. The
/// session owns the user-visible latency budget and can cancel.
const request_timeout_ms: u32 = 30_000;

// ------------------------------------------------------------- url + defaults

pub fn defaultBaseUrl(id: EngineId) ?[]const u8 {
    return default_base_urls.get(@tagName(id));
}

/// Resolve the base URL: explicit `opts.base_url` wins (required for
/// `custom_compat`), else the provider default. Trailing '/' trimmed. Takes a
/// pointer so the returned slice stays valid in the caller's `opts` (a by-value
/// `Buf.slice()` would dangle into the dead parameter copy).
fn baseUrl(opts: *const SttOpts) ?[]const u8 {
    const explicit = opts.base_url.slice();
    const base = if (explicit.len > 0) explicit else (defaultBaseUrl(opts.engine) orelse return null);
    return std.mem.trimEnd(u8, base, "/");
}

fn transcriptionsUrl(scratch: std.mem.Allocator, opts: *const SttOpts) ![]const u8 {
    const base = baseUrl(opts) orelse return error.NoBaseUrl;
    return std.fmt.allocPrint(scratch, "{s}/audio/transcriptions", .{base});
}

fn durationMs(sample_count: usize) u32 {
    return @intCast(sample_count * 1000 / contracts.sample_rate_hz);
}

// ------------------------------------------------------------- response parse

const VerboseJson = struct { text: []const u8 };

/// Extract the transcript text from a verbose_json / json response body.
/// Returns a slice into `scratch` (copy before scratch is freed).
pub fn parseTranscript(scratch: std.mem.Allocator, body: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(VerboseJson, scratch, body, .{ .ignore_unknown_fields = true });
    // parsed arena lives in scratch; dupe so the slice outlives `parsed`.
    return scratch.dupe(u8, std.mem.trim(u8, parsed.value.text, " \t\r\n"));
}

// --------------------------------------------------------------- error helper

fn postErr(sink: SttSink, engine_id: EngineId, kind: contracts.EngineErrorKind, status: u16, detail: []const u8) void {
    sink.post(.{ .err = .{
        .kind = kind,
        .http_status = status,
        .engine = engine_id,
        .detail = contracts.Buf(160).init(detail),
    } });
}

/// A short, safe detail for an HTTP error: first line of the body, capped.
fn bodyDetail(body: []const u8) []const u8 {
    const line = if (std.mem.indexOfScalar(u8, body, '\n')) |i| body[0..i] else body;
    return line[0..@min(line.len, 159)];
}

// -------------------------------------------------------------- pipeline core

/// Synchronous transcription: build the multipart upload, send it, map the
/// outcome to exactly one `SttEvent` posted to `sink`. `scratch` should be an
/// arena (bulk-freed by the caller); the posted `Transcript.text` is allocated
/// from `ev` (contracts.event_alloc in production) and owned by the consumer.
pub fn runTranscribe(
    scratch: std.mem.Allocator,
    ev: std.mem.Allocator,
    samples: []const i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
) void {
    const url = transcriptionsUrl(scratch, &opts) catch {
        postErr(sink, opts.engine, .bad_request, 0, "missing base URL for custom_compat");
        return;
    };

    const wav_bytes = wav.encode(scratch, samples, contracts.sample_rate_hz) catch {
        postErr(sink, opts.engine, .internal, 0, "wav encode failed");
        return;
    };

    // Unique-per-request boundary.
    var boundary_buf: [48]u8 = undefined;
    const boundary = makeBoundary(&boundary_buf);

    var parts: std.ArrayList(net_http.Part) = .empty;
    parts.append(scratch, .{ .file = .{ .name = "file", .filename = "audio.wav", .content_type = "audio/wav", .bytes = wav_bytes } }) catch {
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    parts.append(scratch, .{ .field = .{ .name = "model", .value = opts.model.slice() } }) catch {};
    parts.append(scratch, .{ .field = .{ .name = "response_format", .value = "verbose_json" } }) catch {};
    if (opts.language.len > 0) {
        parts.append(scratch, .{ .field = .{ .name = "language", .value = opts.language.slice() } }) catch {};
    }
    // Deterministic decode (provider recommendation; parity with the local
    // whisper path, which has always pinned temperature 0).
    var temp_buf: [16]u8 = undefined;
    const temp = std.fmt.bufPrint(&temp_buf, "{d}", .{opts.temperature}) catch "0";
    parts.append(scratch, .{ .field = .{ .name = "temperature", .value = temp } }) catch {};
    // Vocabulary/context bias — see contracts.stt_bias_prompt.
    if (opts.prompt.len > 0) {
        parts.append(scratch, .{ .field = .{ .name = "prompt", .value = opts.prompt.slice() } }) catch {};
    }

    const body = net_http.buildMultipart(scratch, boundary, parts.items) catch {
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    const content_type = net_http.multipartContentType(scratch, boundary) catch {
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    const auth = std.fmt.allocPrint(scratch, "Bearer {s}", .{opts.api_key.slice()}) catch {
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    const headers = [_]net_http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "content-type", .value = content_type },
    };

    var resp = transport.send(scratch, .POST, url, &headers, body, request_timeout_ms) catch |e| {
        postErr(sink, opts.engine, net_http.sendErrorKind(e), 0, @errorName(e));
        return;
    };
    defer resp.deinit(scratch);

    if (!net_http.isOk(resp.status)) {
        postErr(sink, opts.engine, net_http.statusKind(resp.status), resp.status, bodyDetail(resp.body));
        return;
    }

    const text = parseTranscript(scratch, resp.body) catch {
        postErr(sink, opts.engine, .decode, resp.status, "malformed transcription JSON");
        return;
    };
    const owned = ev.dupe(u8, text) catch {
        postErr(sink, opts.engine, .internal, resp.status, "oom");
        return;
    };
    sink.post(.{ .done = .{ .text = owned, .duration_ms = durationMs(samples.len), .engine = opts.engine } });
}

var boundary_counter: std.atomic.Value(u64) = .{ .raw = 0x5352_4946 };

/// A per-request multipart boundary. Uniqueness within the live process is all
/// RFC 7578 requires; a monotonic counter gives that without a RNG dependency.
fn makeBoundary(buf: *[48]u8) []const u8 {
    const n = boundary_counter.fetchAdd(1, .monotonic);
    return std.fmt.bufPrint(buf, "----shriflowBoundary{x}", .{n}) catch unreachable;
}

// ----------------------------------------------------------------- test key

/// One-shot micro-request that validates a key without transcribing: `GET
/// {base}/models`. Synchronous; call from a worker thread.
pub fn testKey(scratch: std.mem.Allocator, opts: SttOpts, transport: net_http.Transport) net_http.TestKeyOutcome {
    const base = baseUrl(&opts) orelse return .error_other;
    const url = std.fmt.allocPrint(scratch, "{s}/models", .{base}) catch return .error_other;
    const auth = std.fmt.allocPrint(scratch, "Bearer {s}", .{opts.api_key.slice()}) catch return .error_other;
    const headers = [_]net_http.Header{.{ .name = "authorization", .value = auth }};
    var resp = transport.send(scratch, .GET, url, &headers, "", 5_000) catch |e| return net_http.TestKeyOutcome.fromSendError(e);
    defer resp.deinit(scratch);
    return net_http.TestKeyOutcome.fromStatus(resp.status);
}

// --------------------------------------------------------- threaded plumbing

const Job = struct {
    alloc: std.mem.Allocator,
    samples: []i16,
    opts: SttOpts,
    transport: net_http.Transport,
    sink: SttSink,
};

// The vtable's `ctx` is unused (the provider comes from `SttOpts`, the
// transport from the shared singleton), but must be a valid pointer.
var singleton: u8 = 0;

/// Registry entry point. One instance serves groq/openai/mistral/custom; the
/// concrete provider comes from `SttOpts` each call. Allocation-free from the
/// caller's `gpa` — networking rides `net_http.sharedTransport()` (a
/// process-lifetime singleton), so nothing is leaked into a leak-checked test.
pub fn engine(gpa: std.mem.Allocator, id: EngineId) ?SttEngine {
    _ = gpa;
    _ = id;
    return .{
        .ctx = &singleton,
        .transcribe_fn = transcribeFn,
    };
}

fn transcribeFn(_: *anyopaque, samples: []const i16, opts: SttOpts, sink: SttSink) void {
    const transport = net_http.sharedTransport() orelse {
        postErr(sink, opts.engine, .internal, 0, "no HTTP transport on this platform");
        return;
    };
    spawnTranscribe(transport, samples, opts, sink);
}

/// Copy the audio (the ring slice is transient), then transcribe on a detached
/// worker thread. Falls back to posting the error inline on setup failure.
fn spawnTranscribe(transport: net_http.Transport, samples: []const i16, opts: SttOpts, sink: SttSink) void {
    const a = contracts.event_alloc;
    const samples_copy = a.dupe(i16, samples) catch {
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    const job = a.create(Job) catch {
        a.free(samples_copy);
        postErr(sink, opts.engine, .internal, 0, "oom");
        return;
    };
    job.* = .{ .alloc = a, .samples = samples_copy, .opts = opts, .transport = transport, .sink = sink };
    const thread = std.Thread.spawn(.{}, workerTranscribe, .{job}) catch {
        a.free(samples_copy);
        a.destroy(job);
        postErr(sink, opts.engine, .internal, 0, "thread spawn failed");
        return;
    };
    thread.detach();
}

fn workerTranscribe(job: *Job) void {
    var arena = std.heap.ArenaAllocator.init(job.alloc);
    defer arena.deinit();
    runTranscribe(arena.allocator(), job.alloc, job.samples, job.opts, job.transport, job.sink);
    job.alloc.free(job.samples);
    job.alloc.destroy(job);
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

/// A capturing STT sink + a mock transport for headless pipeline tests.
const CaptureSink = struct {
    event: ?SttEvent = null,
    count: usize = 0,

    fn sink(self: *CaptureSink) SttSink {
        return .{ .ctx = self, .post_fn = post };
    }
    fn post(ctx: *anyopaque, event: SttEvent) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        self.event = event;
        self.count += 1;
    }
    /// Free an `event_alloc`-owned done payload.
    fn deinit(self: *CaptureSink, ev: std.mem.Allocator) void {
        if (self.event) |e| if (e == .done) ev.free(e.done.text);
    }
};

const MockTransport = struct {
    // scripted result
    status: u16 = 200,
    resp_body: []const u8 = "{\"text\":\"hello world\"}",
    fail: ?net_http.SendError = null,
    // capture into stable in-struct storage (no scratch-arena lifetime coupling)
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    captured_method: net_http.Method = .GET,
    captured_body_has: bool = false,
    saw_temperature: bool = false,
    saw_prompt: bool = false,
    saw_language: bool = false,
    saw_auth: bool = false,

    fn transport(self: *MockTransport) net_http.Transport {
        return .{ .ctx = self, .send_fn = send };
    }
    fn capturedUrl(self: *const MockTransport) []const u8 {
        return self.url_buf[0..self.url_len];
    }
    fn send(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        method: net_http.Method,
        url: []const u8,
        headers: []const net_http.Header,
        body: []const u8,
        timeout_ms: u32,
    ) net_http.SendError!net_http.Response {
        _ = timeout_ms;
        const self: *MockTransport = @ptrCast(@alignCast(ctx));
        self.captured_method = method;
        self.url_len = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..self.url_len], url[0..self.url_len]);
        self.captured_body_has = std.mem.indexOf(u8, body, "verbose_json") != null and
            std.mem.indexOf(u8, body, "RIFF") != null;
        self.saw_temperature = std.mem.indexOf(u8, body, "name=\"temperature\"") != null;
        self.saw_prompt = std.mem.indexOf(u8, body, "name=\"prompt\"") != null;
        self.saw_language = std.mem.indexOf(u8, body, "name=\"language\"") != null;
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization") and std.mem.startsWith(u8, h.value, "Bearer ")) self.saw_auth = true;
        }
        if (self.fail) |e| return e;
        return .{ .status = self.status, .body = gpa.dupe(u8, self.resp_body) catch return error.OutOfMemory };
    }
};

fn optsFor(engine_id: EngineId, model: []const u8, key: []const u8) SttOpts {
    return .{
        .engine = engine_id,
        .model = contracts.Buf(64).init(model),
        .api_key = contracts.Buf(256).init(key),
    };
}

fn runWithMock(mock: *MockTransport, opts: SttOpts) !CaptureSink {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var cap = CaptureSink{};
    const samples = [_]i16{ 1, 2, 3, 4, 5, 6, 7, 8 };
    runTranscribe(arena.allocator(), testing.allocator, &samples, opts, mock.transport(), cap.sink());
    return cap;
}

test "default base URLs" {
    try testing.expectEqualStrings("https://api.groq.com/openai/v1", defaultBaseUrl(.groq).?);
    try testing.expectEqualStrings("https://api.openai.com/v1", defaultBaseUrl(.openai).?);
    try testing.expectEqualStrings("https://api.mistral.ai/v1", defaultBaseUrl(.mistral).?);
    try testing.expect(defaultBaseUrl(.custom_compat) == null);
}

test "transcriptions URL join trims trailing slash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var opts = optsFor(.custom_compat, "m", "k");
    opts.base_url = contracts.Buf(256).init("https://host.example/v1/");
    const url = try transcriptionsUrl(arena.allocator(), &opts);
    try testing.expectEqualStrings("https://host.example/v1/audio/transcriptions", url);
}

test "happy path posts one done with parsed text" {
    var mock = MockTransport{ .status = 200, .resp_body = "{\"text\":\" hello world \",\"duration\":0.5}" };
    var cap = try runWithMock(&mock, optsFor(.groq, "whisper-large-v3-turbo", "sk-abc"));
    defer cap.deinit(testing.allocator);

    try testing.expectEqual(@as(usize, 1), cap.count);
    try testing.expect(cap.event.? == .done);
    try testing.expectEqualStrings("hello world", cap.event.?.done.text); // trimmed
    try testing.expectEqual(EngineId.groq, cap.event.?.done.engine);
    // request shape
    try testing.expectEqual(net_http.Method.POST, mock.captured_method);
    try testing.expect(std.mem.endsWith(u8, mock.capturedUrl(), "/audio/transcriptions"));
    try testing.expect(mock.captured_body_has); // WAV + verbose_json in the multipart
    try testing.expect(mock.saw_auth); // Bearer key sent
    // Accuracy levers ride every request: temperature always; prompt/language
    // when the session provides them (see the dedicated test below).
    try testing.expect(mock.saw_temperature);
}

test "accuracy fields (language, temperature, prompt) reach the multipart body" {
    var mock = MockTransport{ .status = 200, .resp_body = "{\"text\":\"ok\",\"duration\":0.5}" };
    var opts = optsFor(.groq, "whisper-large-v3", "sk-abc");
    opts.language = contracts.Buf(8).init("en");
    opts.prompt = contracts.Buf(512).init(contracts.stt_bias_prompt);
    var cap = try runWithMock(&mock, opts);
    defer cap.deinit(testing.allocator);

    try testing.expect(mock.saw_language);
    try testing.expect(mock.saw_temperature);
    try testing.expect(mock.saw_prompt);
}

test "401 maps to auth error" {
    var mock = MockTransport{ .status = 401, .resp_body = "{\"error\":\"invalid api key\"}" };
    var cap = try runWithMock(&mock, optsFor(.groq, "m", "bad"));
    defer cap.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), cap.count);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.auth, cap.event.?.err.kind);
    try testing.expectEqual(@as(u16, 401), cap.event.?.err.http_status);
}

test "429 maps to rate_limited" {
    var mock = MockTransport{ .status = 429, .resp_body = "rate limited" };
    var cap = try runWithMock(&mock, optsFor(.groq, "m", "k"));
    defer cap.deinit(testing.allocator);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.rate_limited, cap.event.?.err.kind);
}

test "5xx maps to server error" {
    var mock = MockTransport{ .status = 503, .resp_body = "upstream down" };
    var cap = try runWithMock(&mock, optsFor(.openai, "m", "k"));
    defer cap.deinit(testing.allocator);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.server, cap.event.?.err.kind);
}

test "transport failure maps to network error" {
    var mock = MockTransport{ .fail = error.ConnectFailed };
    var cap = try runWithMock(&mock, optsFor(.groq, "m", "k"));
    defer cap.deinit(testing.allocator);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.network, cap.event.?.err.kind);
}

test "malformed JSON maps to decode error" {
    var mock = MockTransport{ .status = 200, .resp_body = "not json at all" };
    var cap = try runWithMock(&mock, optsFor(.groq, "m", "k"));
    defer cap.deinit(testing.allocator);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.decode, cap.event.?.err.kind);
}

test "custom_compat without base URL is a bad_request" {
    var mock = MockTransport{};
    var cap = try runWithMock(&mock, optsFor(.custom_compat, "m", "k"));
    defer cap.deinit(testing.allocator);
    try testing.expect(cap.event.? == .err);
    try testing.expectEqual(contracts.EngineErrorKind.bad_request, cap.event.?.err.kind);
}

test "test-key probe classifies status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ok = MockTransport{ .status = 200 };
    try testing.expectEqual(net_http.TestKeyOutcome.ok, testKey(arena.allocator(), optsFor(.groq, "m", "k"), ok.transport()));
    var bad = MockTransport{ .status = 401 };
    try testing.expectEqual(net_http.TestKeyOutcome.auth_failed, testKey(arena.allocator(), optsFor(.groq, "m", "k"), bad.transport()));
    var down = MockTransport{ .fail = error.ConnectFailed };
    try testing.expectEqual(net_http.TestKeyOutcome.unreachable_provider, testKey(arena.allocator(), optsFor(.groq, "m", "k"), down.transport()));
}

test "duration is derived from sample count" {
    try testing.expectEqual(@as(u32, 10_000), durationMs(160_000));
    try testing.expectEqual(@as(u32, 0), durationMs(0));
}
