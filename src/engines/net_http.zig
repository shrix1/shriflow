//! Shared HTTP transport for cloud engines — P2a helper.
//!
//! Why not `fx.fetch`? Audio uploads exceed the effects channel's 64 KiB
//! request cap (contracts.zig header), so STT engines run their own
//! `std.http.Client` on a worker thread and deliver results through the sink /
//! Bridge. This module is that client, plus the multipart/form-data builder and
//! the HTTP→`EngineError` taxonomy every cloud engine shares.
//!
//! ## Transport seam
//! Engines never call `std.http.Client` directly — they call a `Transport`
//! vtable. Production wires `RealTransport` (real sockets, TLS, keep-alive);
//! tests wire a mock that returns canned responses or transport failures, so
//! the whole request→parse→event pipeline is exercised headlessly with no
//! network. This mirrors P2c's `Store(RuntimeT)` duck-typed-double pattern.
//!
//! ## Threading / lifetime
//! `RealTransport` owns one long-lived `std.Io.Threaded` + `std.http.Client`
//! (connection pool = keep-alive) guarded by a mutex — engines issue one
//! request per utterance, so serialized access is fine and gives connection
//! reuse. `send` runs the blocking exchange on the calling (worker) thread.

const std = @import("std");
const contracts = @import("../contracts.zig");

/// HTTP header — aliases the std shape so it threads straight into the client.
pub const Header = std.http.Header;
pub const Method = std.http.Method;

/// A completed HTTP response. `body` is owned by the allocator handed to
/// `Transport.send` — the caller frees it.
pub const Response = struct {
    status: u16,
    body: []u8,

    pub fn deinit(self: *Response, gpa: std.mem.Allocator) void {
        gpa.free(self.body);
        self.body = &.{};
    }
};

/// Transport-level failure (no HTTP status was obtained). HTTP error *statuses*
/// (401/429/5xx) are NOT errors here — they arrive as a `Response` with that
/// status and the engine maps them via `statusKind`.
pub const SendError = error{
    InvalidUrl,
    ConnectFailed,
    TlsFailed,
    Protocol,
    Timeout,
    OutOfMemory,
    Unsupported,
};

/// Map a transport failure to the engine error taxonomy.
pub fn sendErrorKind(e: SendError) contracts.EngineErrorKind {
    return switch (e) {
        error.InvalidUrl, error.Unsupported => .bad_request,
        error.ConnectFailed, error.TlsFailed, error.Protocol, error.Timeout => .network,
        error.OutOfMemory => .internal,
    };
}

/// Map an HTTP status to the engine error taxonomy (call only for non-2xx).
pub fn statusKind(status: u16) contracts.EngineErrorKind {
    return switch (status) {
        401, 403 => .auth,
        429 => .rate_limited,
        400, 402, 404, 405, 413, 415, 422 => .bad_request,
        else => if (status >= 500) .server else .bad_request,
    };
}

/// True for a successful HTTP status.
pub fn isOk(status: u16) bool {
    return status >= 200 and status < 300;
}

// ------------------------------------------------------------- transport seam

pub const Transport = struct {
    ctx: *anyopaque,
    send_fn: *const fn (
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        method: Method,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeout_ms: u32,
    ) SendError!Response,

    /// Perform one request. `gpa` owns the returned `Response.body`.
    pub fn send(
        self: Transport,
        gpa: std.mem.Allocator,
        method: Method,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeout_ms: u32,
    ) SendError!Response {
        return self.send_fn(self.ctx, gpa, method, url, headers, body, timeout_ms);
    }
};

// ---------------------------------------------------------------- real client

pub const io_supported = @import("builtin").target.cpu.arch != .wasm32;

/// Real socket/TLS transport. One per engine, long-lived: it owns a
/// `std.Io.Threaded` (the io backing every request) shared across worker
/// threads. Each `send` uses a fresh `std.http.Client` on that io — the client
/// is not threadsafe for concurrent requests, so per-send clients keep the
/// (rare, serial) requests isolated without a lock. (0.16 moved the sync
/// primitives under `std.Io`; a shared client would need `std.Io.Mutex` + an
/// enforced timeout to be safe under a hang — deferred; see module doc.)
pub const RealTransport = struct {
    gpa: std.mem.Allocator,
    threaded: std.Io.Threaded,

    /// Heap-allocate + initialize. Returns null on a platform without a
    /// threaded io (e.g. a wasm test build).
    pub fn create(gpa: std.mem.Allocator) ?*RealTransport {
        if (!io_supported) return null;
        const self = gpa.create(RealTransport) catch return null;
        self.* = .{ .gpa = gpa, .threaded = std.Io.Threaded.init(gpa, .{}) };
        return self;
    }

    pub fn destroy(self: *RealTransport) void {
        self.threaded.deinit();
        self.gpa.destroy(self);
    }

    pub fn transport(self: *RealTransport) Transport {
        return .{ .ctx = self, .send_fn = sendThunk };
    }

    /// Warm DNS + the TLS cert bundle before the user speaks (PLAN.md §0:
    /// pre-warm on record-start). Best-effort — failures are ignored.
    pub fn prewarm(self: *RealTransport, url: []const u8) void {
        var resp = self.send(contracts.event_alloc, .HEAD, url, &.{}, "", 2_000) catch return;
        resp.deinit(contracts.event_alloc);
    }

    fn send(
        self: *RealTransport,
        gpa: std.mem.Allocator,
        method: Method,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeout_ms: u32,
    ) SendError!Response {
        _ = timeout_ms; // per-request Io-supervised timeout deferred (see doc):
        // user-visible deadlines are owned by the formatter watchdog + session
        // cancel. The client allocator is thread-safe (smp) since the exchange
        // borrows the shared Threaded pool.
        var client: std.http.Client = .{ .allocator = contracts.event_alloc, .io = self.threaded.io() };
        defer client.deinit();
        return runExchange(&client, gpa, method, url, headers, body);
    }

    fn sendThunk(
        ctx: *anyopaque,
        gpa: std.mem.Allocator,
        method: Method,
        url: []const u8,
        headers: []const Header,
        body: []const u8,
        timeout_ms: u32,
    ) SendError!Response {
        const self: *RealTransport = @ptrCast(@alignCast(ctx));
        return self.send(gpa, method, url, headers, body, timeout_ms);
    }
};

/// Process-lifetime shared real transport, created lazily from the thread-safe
/// `smp` allocator. Engines are app-lifetime singletons with NO deinit hook
/// (the `SttEngine`/`Formatter` vtables have none), so a constructor that
/// allocated from the caller's `gpa` would leak under leak-checked tests.
/// Routing every engine through this shared, never-freed transport keeps engine
/// construction allocation-free from the caller's perspective. Constructed once
/// at session startup (serial), so the lazy init needs no lock.
var shared_real: ?*RealTransport = null;
var shared_real_tried: bool = false;

pub fn sharedTransport() ?Transport {
    if (!shared_real_tried) {
        shared_real = RealTransport.create(std.heap.smp_allocator);
        shared_real_tried = true;
    }
    if (shared_real) |r| return r.transport();
    return null;
}

/// The blocking HTTP exchange. Mirrors the SDK's `effects.zig` runFetch: build
/// request, stream the body, read the (optionally decompressed) response into
/// an allocating writer. Body slice is owned by `gpa`.
fn runExchange(
    client: *std.http.Client,
    gpa: std.mem.Allocator,
    method: Method,
    url: []const u8,
    headers: []const Header,
    body: []const u8,
) SendError!Response {
    const uri = std.Uri.parse(url) catch return error.InvalidUrl;

    var req = client.request(method, uri, .{
        .keep_alive = true,
        .extra_headers = headers,
        // Payloads cannot be replayed across redirects (mirrors Client.fetch).
        .redirect_behavior = if (body.len > 0) .unhandled else @enumFromInt(@as(u2, 3)),
    }) catch |err| return classify(err);
    defer req.deinit();

    if (body.len > 0) {
        req.transfer_encoding = .{ .content_length = body.len };
        var bw = req.sendBodyUnflushed(&.{}) catch |e| return classify(e);
        bw.writer.writeAll(body) catch |e| return classify(e);
        bw.end() catch |e| return classify(e);
        (req.connection orelse return error.Protocol).flush() catch |e| return classify(e);
    } else {
        req.sendBodiless() catch |e| return classify(e);
    }

    var redirect_buffer: [8 * 1024]u8 = undefined;
    var response = req.receiveHead(&redirect_buffer) catch |e| return classify(e);
    const status: u16 = @intFromEnum(response.head.status);

    const decompress_buffer: []u8 = switch (response.head.content_encoding) {
        .identity => &.{},
        .zstd => gpa.alloc(u8, std.compress.zstd.default_window_len) catch return error.OutOfMemory,
        .deflate, .gzip => gpa.alloc(u8, std.compress.flate.max_window_len) catch return error.OutOfMemory,
        .compress => return error.Protocol,
    };
    defer if (decompress_buffer.len > 0) gpa.free(decompress_buffer);

    var transfer_buffer: [4096]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    const reader = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);

    var aw: std.Io.Writer.Allocating = .init(gpa);
    errdefer aw.deinit();
    _ = reader.streamRemaining(&aw.writer) catch return error.Protocol;
    const owned = aw.toOwnedSlice() catch return error.OutOfMemory;
    return .{ .status = status, .body = owned };
}

/// Classify a `std.http.Client` error into our transport taxonomy (mirrors the
/// SDK's `classifyFetchError`, collapsed to the four transport buckets).
fn classify(err: anyerror) SendError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.UnsupportedUriScheme, error.UriMissingHost => error.InvalidUrl,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => error.TlsFailed,
        error.UnknownHostName,
        error.ConnectionRefused,
        error.HostUnreachable,
        error.NetworkUnreachable,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.Timeout,
        => error.ConnectFailed,
        else => error.Protocol,
    };
}

// ------------------------------------------------------- multipart/form-data

/// One multipart part: a plain text field or a binary file part.
pub const Part = union(enum) {
    field: struct { name: []const u8, value: []const u8 },
    file: struct {
        name: []const u8,
        filename: []const u8,
        content_type: []const u8,
        bytes: []const u8,
    },
};

fn partSize(p: Part, boundary: []const u8) usize {
    // "--" + boundary + CRLF
    var n: usize = 2 + boundary.len + 2;
    switch (p) {
        .field => |f| {
            n += "Content-Disposition: form-data; name=\"".len + f.name.len + "\"".len + 2; // CRLF
            n += 2; // blank line CRLF
            n += f.value.len + 2; // value CRLF
        },
        .file => |f| {
            n += "Content-Disposition: form-data; name=\"".len + f.name.len;
            n += "\"; filename=\"".len + f.filename.len + "\"".len + 2; // CRLF
            n += "Content-Type: ".len + f.content_type.len + 2; // CRLF
            n += 2; // blank line CRLF
            n += f.bytes.len + 2; // bytes CRLF
        },
    }
    return n;
}

/// Exact encoded size of a multipart body for `parts` under `boundary`.
pub fn multipartSize(boundary: []const u8, parts: []const Part) usize {
    var n: usize = 0;
    for (parts) |p| n += partSize(p, boundary);
    n += 2 + boundary.len + 2 + 2; // closing "--" boundary "--" CRLF
    return n;
}

fn writeMultipart(w: *std.Io.Writer, boundary: []const u8, parts: []const Part) std.Io.Writer.Error!void {
    for (parts) |p| {
        try w.writeAll("--");
        try w.writeAll(boundary);
        try w.writeAll("\r\n");
        switch (p) {
            .field => |f| {
                try w.writeAll("Content-Disposition: form-data; name=\"");
                try w.writeAll(f.name);
                try w.writeAll("\"\r\n\r\n");
                try w.writeAll(f.value);
                try w.writeAll("\r\n");
            },
            .file => |f| {
                try w.writeAll("Content-Disposition: form-data; name=\"");
                try w.writeAll(f.name);
                try w.writeAll("\"; filename=\"");
                try w.writeAll(f.filename);
                try w.writeAll("\"\r\n");
                try w.writeAll("Content-Type: ");
                try w.writeAll(f.content_type);
                try w.writeAll("\r\n\r\n");
                try w.writeAll(f.bytes);
                try w.writeAll("\r\n");
            },
        }
    }
    try w.writeAll("--");
    try w.writeAll(boundary);
    try w.writeAll("--\r\n");
}

/// Build a multipart/form-data body. Caller frees.
pub fn buildMultipart(alloc: std.mem.Allocator, boundary: []const u8, parts: []const Part) ![]u8 {
    const buf = try alloc.alloc(u8, multipartSize(boundary, parts));
    errdefer alloc.free(buf);
    var w = std.Io.Writer.fixed(buf);
    writeMultipart(&w, boundary, parts) catch unreachable; // exact-sized sink
    return buf;
}

/// A stable-ish boundary. Uniqueness within a request is all that's required;
/// callers pass a per-request nonce.
pub fn multipartContentType(alloc: std.mem.Allocator, boundary: []const u8) ![]u8 {
    return std.fmt.allocPrint(alloc, "multipart/form-data; boundary={s}", .{boundary});
}

// ------------------------------------------------------------- test-key probe

/// Result of a provider "Test key" micro-request (settings UI affordance).
pub const TestKeyOutcome = enum {
    ok, // 2xx: key works
    auth_failed, // 401/403: bad or missing key
    rate_limited, // 429: key valid but throttled
    unreachable_provider, // DNS/TCP/TLS/timeout
    error_other, // 5xx / unexpected

    pub fn fromStatus(status: u16) TestKeyOutcome {
        if (isOk(status)) return .ok;
        return switch (status) {
            401, 403 => .auth_failed,
            429 => .rate_limited,
            else => if (status >= 500) .error_other else .auth_failed,
        };
    }

    pub fn fromSendError(e: SendError) TestKeyOutcome {
        return switch (e) {
            error.ConnectFailed, error.TlsFailed, error.Protocol, error.Timeout => .unreachable_provider,
            else => .error_other,
        };
    }
};

// ------------------------------------------------------------- one-shot guard

/// A thread-safe "exactly one" latch: the first caller to `claim` gets `true`,
/// everyone after gets `false`. Used so exactly one of {network result,
/// deadline watchdog} posts the terminal event to a sink.
pub const OneShot = struct {
    taken: std.atomic.Value(bool) = .{ .raw = false },

    pub fn claim(self: *OneShot) bool {
        return self.taken.cmpxchgStrong(false, true, .acq_rel, .acquire) == null;
    }

    pub fn isTaken(self: *OneShot) bool {
        return self.taken.load(.acquire);
    }
};

// -------------------------------------------------------------------- tests

test "real transport + exchange symbols type-check" {
    // Forces semantic analysis of the std.http.Client path without hitting the
    // network (tests never construct a RealTransport — the mock stands in).
    _ = &RealTransport.create;
    _ = &RealTransport.destroy;
    _ = &RealTransport.transport;
    _ = &RealTransport.prewarm;
    _ = &runExchange;
    _ = &classify;
}

test "status taxonomy" {
    try std.testing.expectEqual(contracts.EngineErrorKind.auth, statusKind(401));
    try std.testing.expectEqual(contracts.EngineErrorKind.auth, statusKind(403));
    try std.testing.expectEqual(contracts.EngineErrorKind.rate_limited, statusKind(429));
    try std.testing.expectEqual(contracts.EngineErrorKind.bad_request, statusKind(400));
    try std.testing.expectEqual(contracts.EngineErrorKind.bad_request, statusKind(422));
    try std.testing.expectEqual(contracts.EngineErrorKind.server, statusKind(500));
    try std.testing.expectEqual(contracts.EngineErrorKind.server, statusKind(503));
    try std.testing.expect(isOk(200));
    try std.testing.expect(isOk(299));
    try std.testing.expect(!isOk(300));
    try std.testing.expect(!isOk(199));
}

test "send-error taxonomy" {
    try std.testing.expectEqual(contracts.EngineErrorKind.network, sendErrorKind(error.ConnectFailed));
    try std.testing.expectEqual(contracts.EngineErrorKind.network, sendErrorKind(error.Timeout));
    try std.testing.expectEqual(contracts.EngineErrorKind.bad_request, sendErrorKind(error.InvalidUrl));
    try std.testing.expectEqual(contracts.EngineErrorKind.internal, sendErrorKind(error.OutOfMemory));
}

test "multipart exact size + framing" {
    const parts = [_]Part{
        .{ .field = .{ .name = "model", .value = "whisper-large-v3-turbo" } },
        .{ .field = .{ .name = "response_format", .value = "verbose_json" } },
        .{ .file = .{ .name = "file", .filename = "audio.wav", .content_type = "audio/wav", .bytes = "RIFFxxxx" } },
    };
    const boundary = "shriflowBOUNDARY123";
    const body = try buildMultipart(std.testing.allocator, boundary, &parts);
    defer std.testing.allocator.free(body);

    try std.testing.expectEqual(multipartSize(boundary, &parts), body.len);
    // opens with the boundary
    try std.testing.expect(std.mem.startsWith(u8, body, "--shriflowBOUNDARY123\r\n"));
    // closes with the terminal boundary
    try std.testing.expect(std.mem.endsWith(u8, body, "--shriflowBOUNDARY123--\r\n"));
    // carries each field + the file part header + payload
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"model\"\r\n\r\nwhisper-large-v3-turbo\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, body, "name=\"file\"; filename=\"audio.wav\"\r\nContent-Type: audio/wav\r\n\r\nRIFFxxxx\r\n") != null);
}

test "multipart content-type header" {
    const ct = try multipartContentType(std.testing.allocator, "abc123");
    defer std.testing.allocator.free(ct);
    try std.testing.expectEqualStrings("multipart/form-data; boundary=abc123", ct);
}

test "one-shot latch admits exactly one claimant" {
    var one: OneShot = .{};
    try std.testing.expect(one.claim());
    try std.testing.expect(!one.claim());
    try std.testing.expect(!one.claim());
    try std.testing.expect(one.isTaken());
}
