//! Dev-only live fixtures for P2a — a real-latency harness and a cross-engine
//! "Test key" dispatcher. The latency harness makes REAL network calls with the
//! USER's API keys, so it is GATED behind env vars and cannot run headlessly in
//! CI (it returns `error.SkipZigTest` when the gate is unset). The dispatcher's
//! logic is unit-tested with a mock transport.
//!
//! Run the latency harness (needs a Groq key, which is the batch + LLM default):
//!   SHRIFLOW_LIVE_STT=1 GROQ_API_KEY=gsk_... zig build test
//! It prints per-stage timings (STT upload+transcribe, format) against the
//! PLAN.md §0 budgets (cloud batch p50 ≤ 900 ms).

const std = @import("std");
const native_sdk = @import("native_sdk");
const contracts = @import("../contracts.zig");
const net_http = @import("net_http.zig");
const stt_openai = @import("stt_openai_compat.zig");
const format_oai = @import("format_openai_compat.zig");

const SttOpts = contracts.SttOpts;
const SttSink = contracts.SttSink;
const SttEvent = contracts.SttEvent;
const FormatCtx = contracts.FormatCtx;
const EngineId = contracts.EngineId;

// ---------------------------------------------------- test-key dispatcher

/// Route a "Test key" probe to the right engine module. `base_url` is required
/// for `.custom_compat` (empty = provider default for the rest). Synchronous —
/// call from a worker thread with the shared transport.
pub fn probeSttKey(scratch: std.mem.Allocator, engine: EngineId, key: []const u8, base_url: []const u8, transport: net_http.Transport) net_http.TestKeyOutcome {
    const opts: SttOpts = .{
        .engine = engine,
        .model = contracts.Buf(64).init(""),
        .api_key = contracts.Buf(256).init(key),
        .base_url = contracts.Buf(256).init(base_url),
    };
    return switch (engine) {
        .groq, .openai, .mistral, .custom_compat => stt_openai.testKey(scratch, opts, transport),
        else => .error_other,
    };
}

/// "Test key" probe for a formatter provider (`base_url` required for custom).
pub fn probeFormatKey(scratch: std.mem.Allocator, engine: EngineId, key: []const u8, base_url: []const u8, transport: net_http.Transport) net_http.TestKeyOutcome {
    const fctx: FormatCtx = .{
        .engine = engine,
        .model = contracts.Buf(64).init(""),
        .api_key = contracts.Buf(256).init(key),
        .base_url = contracts.Buf(256).init(base_url),
    };
    return format_oai.testKey(scratch, fctx, transport);
}

// ------------------------------------------------------- live latency harness

const CaptureSink = struct {
    text: ?[]const u8 = null,
    err: ?contracts.EngineError = null,
    fn sink(self: *CaptureSink) SttSink {
        return .{ .ctx = self, .post_fn = post };
    }
    fn post(ctx: *anyopaque, event: SttEvent) void {
        const self: *CaptureSink = @ptrCast(@alignCast(ctx));
        switch (event) {
            .done => |d| self.text = d.text,
            .err => |e| self.err = e,
        }
    }
};

/// Real round-trip against Groq (batch STT default + LLM cleanup default),
/// printing stage timings vs §0. Uses a 3 s silent clip — silence still
/// exercises the full upload→STT→format latency the budget targets.
pub fn runGroqLatency(gpa: std.mem.Allocator, stt_key: []const u8, llm_key: []const u8) !void {
    const transport = net_http.sharedTransport() orelse return error.NoTransport;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const samples = try a.alloc(i16, contracts.sample_rate_hz * 3);
    @memset(samples, 0);

    // STT stage (runTranscribe is synchronous: it does the HTTP inline and
    // posts to the sink before returning, so timing brackets the whole call).
    var stt_cap = CaptureSink{};
    const t0 = native_sdk.monotonicMs();
    stt_openai.runTranscribe(a, a, samples, .{
        .engine = .groq,
        .model = contracts.Buf(64).init("whisper-large-v3-turbo"),
        .api_key = contracts.Buf(256).init(stt_key),
    }, transport, stt_cap.sink());
    const t1 = native_sdk.monotonicMs();

    if (stt_cap.err) |e| {
        std.debug.print("[fixture] STT failed: {t} status={d}\n", .{ e.kind, e.http_status });
        return error.SttFailed;
    }
    const transcript = stt_cap.text orelse "";
    const stt_ms = t1 - t0;

    // Format stage.
    const t2 = native_sdk.monotonicMs();
    const result = format_oai.runCore(a, if (transcript.len > 0) transcript else "this is a test of the dictation pipeline", &.{
        .engine = .groq,
        .model = contracts.Buf(64).init("llama-3.1-8b-instant"),
        .api_key = contracts.Buf(256).init(llm_key),
    }, transport);
    const t3 = native_sdk.monotonicMs();
    const fmt_ms = t3 - t2;

    const total = stt_ms + fmt_ms;
    std.debug.print(
        \\
        \\── Shriflow cloud-batch latency (Groq) ──────────────────
        \\  STT (upload+transcribe): {d} ms   [§0 budget 450–650]
        \\  Format (LLM cleanup):    {d} ms   [§0 budget 250–350]
        \\  ── total (excl. inject): {d} ms   [§0 budget ≤ {d}]
        \\  transcript: "{s}"
        \\  cleaned:    "{s}"
        \\─────────────────────────────────────────────────────────
        \\
    , .{
        stt_ms,                                                 fmt_ms, total, contracts.budget_cloud_batch_total_ms,
        transcript,                                             switch (result) {
            .ok => |t| t,
            .err => "<format error>",
        },
    });
    if (total > contracts.budget_cloud_batch_total_ms) {
        std.debug.print("  ⚠ over p50 budget by {d} ms\n", .{total - contracts.budget_cloud_batch_total_ms});
    }
}

// -------------------------------------------------------------------- tests

const testing = std.testing;

const MockT = struct {
    status: u16,
    fn t(self: *MockT) net_http.Transport {
        return .{ .ctx = self, .send_fn = send };
    }
    fn send(ctx: *anyopaque, gpa: std.mem.Allocator, _: net_http.Method, _: []const u8, _: []const net_http.Header, _: []const u8, _: u32) net_http.SendError!net_http.Response {
        const self: *MockT = @ptrCast(@alignCast(ctx));
        return .{ .status = self.status, .body = try gpa.dupe(u8, "{}") };
    }
};

test "test-key dispatcher routes every provider" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ok = MockT{ .status = 200 };
    // A non-empty base_url satisfies custom_compat and harmlessly overrides the
    // others' defaults (the mock answers 200 regardless of URL).
    const base = "https://api.test/v1";
    inline for (.{ .groq, .openai, .mistral, .custom_compat }) |e| {
        try testing.expectEqual(net_http.TestKeyOutcome.ok, probeSttKey(arena.allocator(), e, "k", base, ok.t()));
    }
    try testing.expectEqual(net_http.TestKeyOutcome.ok, probeFormatKey(arena.allocator(), .cerebras, "k", "", ok.t()));
    // custom_compat without a base_url can't be probed → error_other.
    try testing.expectEqual(net_http.TestKeyOutcome.error_other, probeSttKey(arena.allocator(), .custom_compat, "k", "", ok.t()));
    var bad = MockT{ .status = 401 };
    try testing.expectEqual(net_http.TestKeyOutcome.auth_failed, probeSttKey(arena.allocator(), .groq, "k", "", bad.t()));
    try testing.expectEqual(net_http.TestKeyOutcome.auth_failed, probeFormatKey(arena.allocator(), .groq, "k", "", bad.t()));
}

test "live Groq latency fixture (gated: SHRIFLOW_LIVE_STT + GROQ_API_KEY)" {
    if (std.c.getenv("SHRIFLOW_LIVE_STT") == null) return error.SkipZigTest;
    const key_z = std.c.getenv("GROQ_API_KEY") orelse return error.SkipZigTest;
    const key = std.mem.span(key_z);
    try runGroqLatency(testing.allocator, key, key);
}

// The default formatter is the Vercel AI Gateway (openai/gpt-oss-20b). This makes
// a REAL cleanup call against it, printing latency vs the §0 format budget.
//   SHRIFLOW_LIVE_FMT=1 AI_GATEWAY_API_KEY=... zig build test
test "live Vercel AI Gateway formatter (gated: SHRIFLOW_LIVE_FMT + AI_GATEWAY_API_KEY)" {
    if (std.c.getenv("SHRIFLOW_LIVE_FMT") == null) return error.SkipZigTest;
    const key_z = std.c.getenv("AI_GATEWAY_API_KEY") orelse return error.SkipZigTest;
    const key = std.mem.span(key_z);
    const transport = net_http.sharedTransport() orelse return error.NoTransport;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fctx = contracts.FormatCtx{
        .engine = .vercel_gateway,
        .model = contracts.Buf(64).init("openai/gpt-oss-20b"),
        .api_key = contracts.Buf(256).init(key),
    };
    const t0 = native_sdk.monotonicMs();
    const result = format_oai.runCore(a, "um so like clean up this dictated sentence for me okay", &fctx, transport);
    const dt = native_sdk.monotonicMs() - t0;
    switch (result) {
        .ok => |cleaned| std.debug.print(
            \\
            \\── Shriflow Vercel AI Gateway formatter (openai/gpt-oss-20b) ──
            \\  latency: {d} ms   [§0 format budget 250–350]
            \\  cleaned: "{s}"
            \\──────────────────────────────────────────────────────────────
            \\
        , .{ dt, cleaned }),
        .err => |e| {
            std.debug.print("[fixture] Gateway formatter failed: {t} status={d}\n", .{ e.kind, e.http_status });
            return error.FormatFailed;
        },
    }
}

// ---------------------------------------------------- fake-executor fx path
//
// The frozen Formatter vtable can't reach `fx`, so production formats on a
// worker thread. But the pure building blocks (buildChatBody/parseChatContent)
// let P3 drive the formatter through `fx.fetch` instead — this test proves that
// path end-to-end with the SDK fake executor (no network): build the request,
// enqueue it as an fx.fetch, feed a synthetic chat response, and confirm the
// cleaned text lands in the model.

const FxModel = struct {
    cleaned: [256]u8 = @splat(0),
    cleaned_len: usize = 0,
    fn record(self: *FxModel, s: []const u8) void {
        const n = @min(s.len, self.cleaned.len);
        @memcpy(self.cleaned[0..n], s[0..n]);
        self.cleaned_len = n;
    }
    fn text(self: *const FxModel) []const u8 {
        return self.cleaned[0..self.cleaned_len];
    }
};

const FxMsg = union(enum) {
    go,
    fetched: native_sdk.EffectResponse,
};

const FxApp = native_sdk.UiApp(FxModel, FxMsg);
const fx_key: u64 = 42;
var fx_body: []const u8 = ""; // set before dispatch (keeps update closure-free)

fn fxUpdate(model: *FxModel, msg: FxMsg, fx: *FxApp.Effects) void {
    switch (msg) {
        .go => fx.fetch(.{
            .key = fx_key,
            .method = .POST,
            .url = "https://api.groq.com/openai/v1/chat/completions",
            .headers = &.{.{ .name = "authorization", .value = "Bearer test" }},
            .body = fx_body,
            .on_response = FxApp.Effects.responseMsg(.fetched),
        }),
        .fetched => |resp| {
            if (resp.outcome == .ok and resp.status == 200) {
                var buf: [4096]u8 = undefined;
                var fba = std.heap.FixedBufferAllocator.init(&buf);
                const content = format_oai.parseChatContent(fba.allocator(), resp.body) catch return;
                model.record(content);
            }
        },
    }
}

fn fxView(ui: *FxApp.Ui, model: *const FxModel) FxApp.Ui.Node {
    return ui.text(.{}, model.text());
}

const fx_canvas = "fxfmt-canvas";
const fx_views = [_]native_sdk.ShellView{.{ .label = fx_canvas, .kind = .gpu_surface, .fill = true, .gpu_backend = .metal }};
const fx_windows = [_]native_sdk.ShellWindow{.{ .label = "main", .title = "fx", .width = 400, .height = 300, .views = &fx_views }};
const fx_scene: native_sdk.ShellConfig = .{ .windows = &fx_windows };

test "fake executor drives the formatter fx.fetch path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const fctx: FormatCtx = .{ .engine = .groq, .model = contracts.Buf(64).init("llama-3.1-8b-instant"), .api_key = contracts.Buf(256).init("k") };
    fx_body = try format_oai.buildChatBody(arena.allocator(), "um so like clean this up okay", &fctx);

    const harness = try native_sdk.TestHarness().create(testing.allocator, .{ .size = native_sdk.geometry.SizeF.init(400, 300) });
    defer harness.destroy(testing.allocator);
    harness.null_platform.gpu_surfaces = true;

    const app_state = try testing.allocator.create(FxApp);
    defer testing.allocator.destroy(app_state);
    app_state.* = FxApp.init(std.heap.page_allocator, .{}, .{
        .name = "fxfmt",
        .scene = fx_scene,
        .canvas_label = fx_canvas,
        .update_fx = fxUpdate,
        .view = fxView,
    });
    defer app_state.deinit();
    const app = app_state.app();
    try harness.start(app);
    try harness.runtime.dispatchPlatformEvent(app, .{ .gpu_surface_frame = .{
        .label = fx_canvas,
        .size = native_sdk.geometry.SizeF.init(400, 300),
        .scale_factor = 1,
        .frame_index = 1,
        .timestamp_ns = 1_000_000,
        .nonblank = true,
    } });

    app_state.effects.executor = .fake;
    try app_state.dispatch(&harness.runtime, 1, .go);

    // The request was captured (buildChatBody output), not executed.
    const req = app_state.effects.pendingFetchAt(0).?;
    try testing.expectEqual(fx_key, req.key);
    try testing.expectEqual(std.http.Method.POST, req.method);
    try testing.expect(std.mem.indexOf(u8, req.body, "llama-3.1-8b-instant") != null);

    // Feed a synthetic chat response; it drains through the wake path.
    try app_state.effects.feedResponse(fx_key, 200, "{\"choices\":[{\"message\":{\"content\":\"Clean this up, okay.\"}}]}");
    var nudged = false;
    while (harness.null_platform.takeWake()) |_| nudged = true;
    if (nudged) try harness.runtime.dispatchPlatformEvent(app, .wake);

    try testing.expectEqualStrings("Clean this up, okay.", app_state.model.text());
}
