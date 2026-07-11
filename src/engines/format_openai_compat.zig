//! OpenAI-compatible chat-completions formatter — Groq / Cerebras / Gemini
//! (OpenAI-compat) / OpenAI / custom. Cleans up dictated transcripts per
//! `contracts.format_system_prompt`: fix grammar/punctuation/casing, strip
//! fillers + self-corrections, THEN shape for readability (code names in
//! `backticks`, dictated snippets as fenced blocks, spoken enumerations as
//! bullet/numbered lists, prose left as prose) — never adding content.
//!
//! ## Contract friction (reported to the orchestrator)
//! The frozen `Formatter.format_fn(ctx, raw, fctx, sink)` vtable passes NO
//! `*Effects`, yet the header + task say "use fx.fetch + a one-shot fx timer".
//! A literal implementation of the vtable therefore cannot reach `fx`. We honor
//! the vtable as-is: the formatter runs its small chat request on a worker
//! thread via the shared `std.http.Client` transport (identical to the STT
//! path) and enforces the hard `format_timeout_ms` deadline with a watchdog
//! thread racing an atomic one-shot latch → `.fallback_raw`. The pure request
//! builder (`buildChatBody`) + response parsers (`parseChatContent`,
//! `SseAccumulator`) are also exported so P3 CAN drive the formatter through
//! `fx.fetch` (fmt_fetch/fmt_line) + a one-shot `fx.startTimer` if it prefers —
//! `net_fixture.zig` proves that path with the SDK fake executor.
//!
//! Skip heuristic and deadline are OWNED here (contract): ≤
//! `format_skip_max_words` words → `.fallback_raw` immediately;
//! `format_timeout_ms` elapsed → `.fallback_raw` (speed is never held hostage).

const std = @import("std");
const contracts = @import("../contracts.zig");
const net_http = @import("net_http.zig");
const format = @import("format.zig");

const Formatter = contracts.Formatter;
const FormatCtx = contracts.FormatCtx;
const FormatSink = contracts.FormatSink;
const FormatEvent = contracts.FormatEvent;
const EngineId = contracts.EngineId;

pub const default_base_urls = std.StaticStringMap([]const u8).initComptime(.{
    // Vercel AI Gateway: OpenAI Chat-Completions compatible; auto-routes
    // `creator/model` strings (e.g. gpt-oss to Cerebras/Groq) with fallback.
    // Auth is `Authorization: Bearer <AI_GATEWAY_API_KEY>` — same as the rest.
    .{ "vercel_gateway", "https://ai-gateway.vercel.sh/v1" },
    .{ "groq", "https://api.groq.com/openai/v1" },
    .{ "cerebras", "https://api.cerebras.ai/v1" },
    .{ "gemini", "https://generativelanguage.googleapis.com/v1beta/openai" },
    .{ "openai", "https://api.openai.com/v1" },
});

pub fn defaultBaseUrl(id: EngineId) ?[]const u8 {
    return default_base_urls.get(@tagName(id));
}

fn baseUrl(fctx: *const FormatCtx) ?[]const u8 {
    const explicit = fctx.base_url.slice();
    const base = if (explicit.len > 0) explicit else (defaultBaseUrl(fctx.engine) orelse return null);
    return std.mem.trimEnd(u8, base, "/");
}

fn chatUrl(scratch: std.mem.Allocator, fctx: *const FormatCtx) ![]const u8 {
    const base = baseUrl(fctx) orelse return error.NoBaseUrl;
    return std.fmt.allocPrint(scratch, "{s}/chat/completions", .{base});
}

/// max_tokens = 2× the input token estimate (≈ chars/4), floored + capped so a
/// short utterance still has room and a long one can't request an absurd cap.
pub fn maxTokensFor(raw: []const u8) u32 {
    const est_in: u32 = @intCast(raw.len / 4 + 1);
    return std.math.clamp(est_in * 2, 64, 4096);
}

// --------------------------------------------------------------- request

const ChatMessage = struct { role: []const u8, content: []const u8 };
const ChatRequest = struct {
    model: []const u8,
    temperature: f32,
    max_tokens: u32,
    stream: bool,
    messages: []const ChatMessage,
};

/// Build the chat-completions JSON body (temperature 0.2, non-streaming). The
/// returned slice is owned by `scratch`.
pub fn buildChatBody(scratch: std.mem.Allocator, raw: []const u8, fctx: *const FormatCtx) ![]u8 {
    const req = ChatRequest{
        .model = fctx.model.slice(),
        .temperature = 0.2,
        .max_tokens = maxTokensFor(raw),
        .stream = false,
        .messages = &.{
            .{ .role = "system", .content = contracts.format_system_prompt },
            .{ .role = "user", .content = raw },
        },
    };
    return std.json.Stringify.valueAlloc(scratch, req, .{});
}

// --------------------------------------------------------------- response

const RespMessage = struct { content: []const u8 = "" };
const Choice = struct { message: RespMessage = .{} };
const ChatResponse = struct { choices: []const Choice = &.{} };

/// Extract `choices[0].message.content`, trimmed. Slice owned by `scratch`.
pub fn parseChatContent(scratch: std.mem.Allocator, body: []const u8) ![]const u8 {
    const parsed = try std.json.parseFromSlice(ChatResponse, scratch, body, .{ .ignore_unknown_fields = true });
    if (parsed.value.choices.len == 0) return error.NoChoice;
    return scratch.dupe(u8, std.mem.trim(u8, parsed.value.choices[0].message.content, " \t\r\n"));
}

/// Accumulates `delta.content` across SSE `data:` lines for the fx.fetch stream
/// path (P3). `pushLine` parses one line; `text()` is the running content.
pub const SseAccumulator = struct {
    buf: std.ArrayList(u8) = .empty,
    done: bool = false,

    const StreamDelta = struct { content: []const u8 = "" };
    const StreamChoice = struct { delta: StreamDelta = .{} };
    const StreamChunk = struct { choices: []const StreamChoice = &.{} };

    pub fn deinit(self: *SseAccumulator, gpa: std.mem.Allocator) void {
        self.buf.deinit(gpa);
    }

    /// Feed one raw SSE line. `gpa` owns the accumulated buffer; `scratch` is
    /// per-line JSON parse scratch.
    pub fn pushLine(self: *SseAccumulator, gpa: std.mem.Allocator, scratch: std.mem.Allocator, line: []const u8) void {
        const l = std.mem.trim(u8, line, " \t\r\n");
        if (l.len == 0 or !std.mem.startsWith(u8, l, "data:")) return;
        const payload = std.mem.trim(u8, l["data:".len..], " ");
        if (std.mem.eql(u8, payload, "[DONE]")) {
            self.done = true;
            return;
        }
        const parsed = std.json.parseFromSlice(StreamChunk, scratch, payload, .{ .ignore_unknown_fields = true }) catch return;
        if (parsed.value.choices.len > 0) {
            self.buf.appendSlice(gpa, parsed.value.choices[0].delta.content) catch {};
        }
    }

    pub fn text(self: *const SseAccumulator) []const u8 {
        return self.buf.items;
    }
};

// --------------------------------------------------------------- core

fn engineErr(engine: EngineId, kind: contracts.EngineErrorKind, status: u16, detail: []const u8) contracts.EngineError {
    return .{ .kind = kind, .http_status = status, .engine = engine, .detail = contracts.Buf(160).init(detail) };
}

pub const CoreResult = union(enum) {
    ok: []const u8, // owned by the scratch passed to runCore
    err: contracts.EngineError,
};

/// Synchronous chat request → cleaned text (in `scratch`) or an EngineError.
/// The skip check and deadline live in the vtable wrapper, not here.
pub fn runCore(scratch: std.mem.Allocator, raw: []const u8, fctx: *const FormatCtx, transport: net_http.Transport) CoreResult {
    const url = chatUrl(scratch, fctx) catch return .{ .err = engineErr(fctx.engine, .bad_request, 0, "missing base URL") };
    const body = buildChatBody(scratch, raw, fctx) catch return .{ .err = engineErr(fctx.engine, .internal, 0, "oom") };
    const auth = std.fmt.allocPrint(scratch, "Bearer {s}", .{fctx.api_key.slice()}) catch return .{ .err = engineErr(fctx.engine, .internal, 0, "oom") };
    const headers = [_]net_http.Header{
        .{ .name = "authorization", .value = auth },
        .{ .name = "content-type", .value = "application/json" },
    };
    var resp = transport.send(scratch, .POST, url, &headers, body, fctx.timeout_ms) catch |e|
        return .{ .err = engineErr(fctx.engine, net_http.sendErrorKind(e), 0, @errorName(e)) };
    defer resp.deinit(scratch);
    if (!net_http.isOk(resp.status))
        return .{ .err = engineErr(fctx.engine, net_http.statusKind(resp.status), resp.status, "") };
    const content = parseChatContent(scratch, resp.body) catch
        return .{ .err = engineErr(fctx.engine, .decode, resp.status, "malformed chat JSON") };
    return .{ .ok = content };
}

// ----------------------------------------------------------------- test key

pub fn testKey(scratch: std.mem.Allocator, fctx: FormatCtx, transport: net_http.Transport) net_http.TestKeyOutcome {
    const base = baseUrl(&fctx) orelse return .error_other;
    const url = std.fmt.allocPrint(scratch, "{s}/models", .{base}) catch return .error_other;
    const auth = std.fmt.allocPrint(scratch, "Bearer {s}", .{fctx.api_key.slice()}) catch return .error_other;
    const headers = [_]net_http.Header{.{ .name = "authorization", .value = auth }};
    var resp = transport.send(scratch, .GET, url, &headers, "", 5_000) catch |e| return net_http.TestKeyOutcome.fromSendError(e);
    defer resp.deinit(scratch);
    return net_http.TestKeyOutcome.fromStatus(resp.status);
}

// ----------------------------------------------------- vtable + deadline race

var singleton: u8 = 0;

/// Registry entry point. One instance serves all OpenAI-compatible chat
/// providers; the concrete one comes from `FormatCtx`.
pub fn formatter(gpa: std.mem.Allocator, id: EngineId) ?Formatter {
    _ = gpa;
    _ = id;
    return .{ .ctx = &singleton, .format_fn = formatFn };
}

fn formatFn(_: *anyopaque, raw: []const u8, fctx: FormatCtx, sink: FormatSink) void {
    // Skip heuristic: ≤ format_skip_max_words → inject raw immediately.
    if (format.shouldSkip(raw)) {
        sink.post(.fallback_raw);
        return;
    }
    const transport = net_http.sharedTransport() orelse {
        // No transport (unsupported platform) → never block the paste.
        sink.post(.fallback_raw);
        return;
    };
    spawnFormat(raw, fctx, transport, sink);
}

const FmtJob = struct {
    alloc: std.mem.Allocator,
    raw: []u8,
    fctx: FormatCtx,
    transport: net_http.Transport,
    sink: FormatSink,
    one: net_http.OneShot = .{},
    refs: std.atomic.Value(u8) = .{ .raw = 2 },
};

fn releaseJob(job: *FmtJob) void {
    if (job.refs.fetchSub(1, .acq_rel) == 1) {
        job.alloc.free(job.raw);
        job.alloc.destroy(job);
    }
}

/// Spawn the HTTP worker + the deadline watchdog; whichever claims the one-shot
/// latch first posts the single terminal event.
fn spawnFormat(raw: []const u8, fctx: FormatCtx, transport: net_http.Transport, sink: FormatSink) void {
    const a = contracts.event_alloc;
    const raw_copy = a.dupe(u8, raw) catch {
        sink.post(.fallback_raw);
        return;
    };
    const job = a.create(FmtJob) catch {
        a.free(raw_copy);
        sink.post(.fallback_raw);
        return;
    };
    job.* = .{ .alloc = a, .raw = raw_copy, .fctx = fctx, .transport = transport, .sink = sink };

    const worker = std.Thread.spawn(.{}, formatWorker, .{job}) catch {
        a.free(raw_copy);
        a.destroy(job);
        sink.post(.fallback_raw);
        return;
    };
    worker.detach();

    const watchdog = std.Thread.spawn(.{}, formatWatchdog, .{job}) catch {
        // Worker owns 1 ref and will post/free; drop the watchdog's ref. The
        // deadline is unenforced in this rare case, but the worker still posts.
        releaseJob(job);
        return;
    };
    watchdog.detach();
}

fn formatWorker(job: *FmtJob) void {
    var arena = std.heap.ArenaAllocator.init(job.alloc);
    const result = runCore(arena.allocator(), job.raw, &job.fctx, job.transport);
    if (job.one.claim()) {
        switch (result) {
            .ok => |content| {
                if (job.alloc.dupe(u8, content)) |owned| {
                    job.sink.post(.{ .ok = owned });
                } else |_| {
                    job.sink.post(.fallback_raw);
                }
            },
            .err => |e| job.sink.post(.{ .err = e }),
        }
    }
    arena.deinit();
    releaseJob(job);
}

fn formatWatchdog(job: *FmtJob) void {
    if (net_http.io_supported) {
        var threaded = std.Io.Threaded.init(job.alloc, .{});
        std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(job.fctx.timeout_ms), .awake) catch {};
        threaded.deinit();
    }
    if (job.one.claim()) job.sink.post(.fallback_raw);
    releaseJob(job);
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

fn ctxFor(engine: EngineId, model: []const u8, key: []const u8) FormatCtx {
    return .{ .engine = engine, .model = contracts.Buf(64).init(model), .api_key = contracts.Buf(256).init(key) };
}

const MockT = struct {
    status: u16 = 200,
    body: []const u8 = "",
    fail: ?net_http.SendError = null,
    delay_ms: u32 = 0,
    saw_json_ct: bool = false,
    // Captured request URL + body (stable in-struct storage, no scratch coupling).
    url_buf: [256]u8 = undefined,
    url_len: usize = 0,
    req_buf: [1024]u8 = undefined,
    req_len: usize = 0,
    fn t(self: *MockT) net_http.Transport {
        return .{ .ctx = self, .send_fn = send };
    }
    fn capturedUrl(self: *const MockT) []const u8 {
        return self.url_buf[0..self.url_len];
    }
    fn capturedBody(self: *const MockT) []const u8 {
        return self.req_buf[0..self.req_len];
    }
    fn send(ctx: *anyopaque, gpa: std.mem.Allocator, _: net_http.Method, url: []const u8, headers: []const net_http.Header, req_body: []const u8, _: u32) net_http.SendError!net_http.Response {
        const self: *MockT = @ptrCast(@alignCast(ctx));
        self.url_len = @min(url.len, self.url_buf.len);
        @memcpy(self.url_buf[0..self.url_len], url[0..self.url_len]);
        self.req_len = @min(req_body.len, self.req_buf.len);
        @memcpy(self.req_buf[0..self.req_len], req_body[0..self.req_len]);
        for (headers) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "content-type") and std.mem.indexOf(u8, h.value, "application/json") != null) self.saw_json_ct = true;
        }
        if (self.delay_ms > 0 and net_http.io_supported) {
            var threaded = std.Io.Threaded.init(gpa, .{});
            std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(self.delay_ms), .awake) catch {};
            threaded.deinit();
        }
        if (self.fail) |e| return e;
        return .{ .status = self.status, .body = try gpa.dupe(u8, self.body) };
    }
};

test "max tokens scales with input, clamped" {
    try testing.expectEqual(@as(u32, 64), maxTokensFor("hi"));
    try testing.expect(maxTokensFor("x" ** 1000) > 64);
    try testing.expectEqual(@as(u32, 4096), maxTokensFor("x" ** 100000));
}

test "chat body carries model, temperature, system prompt, and user text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fctx = ctxFor(.groq, "llama-3.1-8b-instant", "k");
    const body = try buildChatBody(arena.allocator(), "um so like send the email", &fctx);
    try testing.expect(std.mem.indexOf(u8, body, "\"model\":\"llama-3.1-8b-instant\"") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"temperature\":0.2") != null);
    try testing.expect(std.mem.indexOf(u8, body, "clean up dictated speech") != null);
    // The smart-structure instructions ride along: code names in backticks,
    // spoken enumerations as lists, prose kept as prose.
    try testing.expect(std.mem.indexOf(u8, body, "backticks") != null);
    try testing.expect(std.mem.indexOf(u8, body, "bullet") != null);
    try testing.expect(std.mem.indexOf(u8, body, "Never force structure") != null);
    try testing.expect(std.mem.indexOf(u8, body, "um so like send the email") != null);
    try testing.expect(std.mem.indexOf(u8, body, "\"stream\":false") != null);
}

test "parse chat content trims and pulls choice[0]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\" Send the email. \"}}]}";
    try testing.expectEqualStrings("Send the email.", try parseChatContent(arena.allocator(), body));
}

test "parse chat content: empty choices errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.NoChoice, parseChatContent(arena.allocator(), "{\"choices\":[]}"));
}

test "SSE accumulator concatenates deltas until DONE" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var acc = SseAccumulator{};
    defer acc.deinit(testing.allocator);
    const lines = [_][]const u8{
        "data: {\"choices\":[{\"delta\":{\"content\":\"Send \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"the \"}}]}",
        "data: {\"choices\":[{\"delta\":{\"content\":\"email.\"}}]}",
        "data: [DONE]",
    };
    for (lines) |l| acc.pushLine(testing.allocator, arena.allocator(), l);
    try testing.expect(acc.done);
    try testing.expectEqualStrings("Send the email.", acc.text());
}

test "runCore happy path returns cleaned text + sends JSON content-type" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ok = MockT{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"Send the email.\"}}]}" };
    const fctx = ctxFor(.groq, "llama-3.1-8b-instant", "k");
    const r = runCore(arena.allocator(), "um send the email", &fctx, ok.t());
    try testing.expect(r == .ok);
    try testing.expectEqualStrings("Send the email.", r.ok);
    try testing.expect(ok.saw_json_ct);
}

test "vercel gateway formatter hits the gateway URL with the gpt-oss model" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var mock = MockT{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"Clean.\"}}]}" };
    const fctx = ctxFor(.vercel_gateway, "openai/gpt-oss-20b", "gw_key");
    const r = runCore(arena.allocator(), "please clean up this dictated sentence", &fctx, mock.t());
    try testing.expect(r == .ok);
    // The gateway's default base URL + the OpenAI-compat chat-completions path.
    try testing.expectEqualStrings("https://ai-gateway.vercel.sh/v1/chat/completions", mock.capturedUrl());
    // The creator/model string rides the request body verbatim.
    try testing.expect(std.mem.indexOf(u8, mock.capturedBody(), "\"model\":\"openai/gpt-oss-20b\"") != null);
    try testing.expect(mock.saw_json_ct);
}

test "runCore 401 → auth error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var unauth = MockT{ .status = 401, .body = "no" };
    const fctx = ctxFor(.groq, "m", "bad");
    const r = runCore(arena.allocator(), "clean this up please", &fctx, unauth.t());
    try testing.expect(r == .err);
    try testing.expectEqual(contracts.EngineErrorKind.auth, r.err.kind);
}

test "runCore malformed JSON → decode error" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var bad = MockT{ .status = 200, .body = "definitely not json" };
    const fctx = ctxFor(.groq, "m", "k");
    const r = runCore(arena.allocator(), "clean this up please", &fctx, bad.t());
    try testing.expect(r == .err);
    try testing.expectEqual(contracts.EngineErrorKind.decode, r.err.kind);
}

// Capturing formatter sink with an atomic signal so threaded tests can wait
// without a busy race. `.ok` payloads are event_alloc-owned → freed here.
const FmtCapture = struct {
    posted: std.atomic.Value(u32) = .{ .raw = 0 },
    kind: enum { none, ok, fallback, err } = .none,
    ok_text: ?[]const u8 = null,

    fn sink(self: *FmtCapture) FormatSink {
        return .{ .ctx = self, .post_fn = post };
    }
    fn post(ctx: *anyopaque, event: FormatEvent) void {
        const self: *FmtCapture = @ptrCast(@alignCast(ctx));
        switch (event) {
            .ok => |t| {
                self.ok_text = t;
                self.kind = .ok;
            },
            .fallback_raw => self.kind = .fallback,
            .err => self.kind = .err,
        }
        self.posted.store(1, .release);
    }
    fn deinit(self: *FmtCapture) void {
        if (self.ok_text) |t| contracts.event_alloc.free(t);
    }
    /// Wait up to `max_ms` for a terminal event (own Io — no std sleep in 0.16).
    fn wait(self: *FmtCapture, max_ms: u32) void {
        if (!net_http.io_supported) return;
        var threaded = std.Io.Threaded.init(std.heap.smp_allocator, .{});
        defer threaded.deinit();
        var waited: u32 = 0;
        while (self.posted.load(.acquire) == 0 and waited < max_ms) : (waited += 5) {
            std.Io.sleep(threaded.io(), std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
    }
};

test "skip heuristic short-circuits to fallback_raw (synchronous)" {
    var cap = FmtCapture{};
    defer cap.deinit();
    formatFn(&singleton, "send it now", ctxFor(.groq, "m", "k"), cap.sink()); // 3 words ≤ 3
    try testing.expectEqual(@as(u32, 1), cap.posted.load(.acquire));
    try testing.expect(cap.kind == .fallback);
}

test "deadline: slow response loses to the watchdog → fallback_raw" {
    var cap = FmtCapture{};
    defer cap.deinit();
    var slow = MockT{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"too late\"}}]}", .delay_ms = 400 };
    var fctx = ctxFor(.groq, "m", "k");
    fctx.timeout_ms = 30; // deadline well under the 400ms response
    spawnFormat("please clean up this dictated sentence", fctx, slow.t(), cap.sink());
    cap.wait(3000);
    try testing.expect(cap.kind == .fallback);
}

test "deadline: fast response wins → ok" {
    var cap = FmtCapture{};
    defer cap.deinit();
    var fast = MockT{ .status = 200, .body = "{\"choices\":[{\"message\":{\"content\":\"Cleaned text.\"}}]}", .delay_ms = 0 };
    var fctx = ctxFor(.groq, "m", "k");
    fctx.timeout_ms = 1500;
    spawnFormat("please clean up this dictated sentence", fctx, fast.t(), cap.sink());
    cap.wait(3000);
    try testing.expect(cap.kind == .ok);
    try testing.expectEqualStrings("Cleaned text.", cap.ok_text.?);
}

test "formatter vtable + symbols type-check" {
    _ = formatter(testing.allocator, .groq).?;
    _ = &testKey;
    _ = &formatWatchdog;
}
