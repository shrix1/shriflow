//! Minimal RFC 6455 WebSocket client — P2a helper for realtime STT (Deepgram
//! nova-3 stream, ElevenLabs Scribe v2 Realtime).
//!
//! ## Why hand-rolled
//! native-sdk 0.4.1 / Zig 0.16 std ships no WebSocket client. Rather than
//! vendor a third-party lib (churn, audit surface), we implement the sliver of
//! RFC 6455 a realtime STT client needs: the Upgrade handshake, masked client
//! frames, unmasked server frame decode, and close. TLS + the TCP connection
//! are REUSED from `std.http.Client`: we issue the Upgrade as an ordinary
//! `https` GET with `Connection: Upgrade` headers, and after the `101` take
//! over the connection's reader/writer for raw frames. That inherits the SDK's
//! cert bundle, TLS stack, and DNS — no second TLS implementation.
//!
//! ## Testability
//! The frame codec reads from any `*std.Io.Reader` and writes to any
//! `*std.Io.Writer`, so it's exercised headlessly with `Reader.fixed`
//! (scripted server frames) and an allocating writer — no socket. The
//! streaming engines pump their receive loop off a `*std.Io.Reader`, so
//! interim/final ordering is fully tested against canned frames. Only the live
//! socket/TLS driver (`TlsWsConn`) needs real network + keys to verify.

const std = @import("std");

pub const WsError = error{
    InvalidUrl,
    ConnectFailed,
    TlsFailed,
    HandshakeFailed,
    ProtocolError,
    Closed,
    MessageTooLarge,
    Unsupported,
    OutOfMemory,
};

/// Frame opcodes (RFC 6455 §5.2).
pub const Opcode = enum(u4) {
    continuation = 0x0,
    text = 0x1,
    binary = 0x2,
    close = 0x8,
    ping = 0x9,
    pong = 0xA,
    _,
};

/// Largest single message we accept from a server (defensive; STT JSON is tiny).
pub const max_message_bytes: usize = 1 << 20; // 1 MiB

pub const magic_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

// -------------------------------------------------------------- handshake key

/// Base64 of 16 random bytes → the 24-char `Sec-WebSocket-Key`. The nonce is a
/// parameter so tests are deterministic; production passes fresh bytes.
pub fn encodeKey(nonce: [16]u8, out: *[24]u8) void {
    _ = std.base64.standard.Encoder.encode(out, &nonce);
}

/// `Sec-WebSocket-Accept` for a given key: base64(sha1(key ++ GUID)) → 28 chars.
pub fn computeAccept(key: []const u8, out: *[28]u8) void {
    var sha = std.crypto.hash.Sha1.init(.{});
    sha.update(key);
    sha.update(magic_guid);
    var digest: [20]u8 = undefined;
    sha.final(&digest);
    _ = std.base64.standard.Encoder.encode(out, &digest);
}

// ------------------------------------------------------------------- frames

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    /// Owned by the allocator passed to `readFrame`.
    payload: []u8,

    pub fn deinit(self: *Frame, alloc: std.mem.Allocator) void {
        alloc.free(self.payload);
        self.payload = &.{};
    }
};

/// Bytes a masked client frame occupies for `payload_len`.
pub fn clientFrameSize(payload_len: usize) usize {
    var n: usize = 2 + 4; // base header + 4-byte mask key
    if (payload_len >= 65536) n += 8 else if (payload_len >= 126) n += 2;
    return n + payload_len;
}

/// Write one masked client frame (FIN set — we never fragment outbound). Client
/// frames MUST be masked (RFC 6455 §5.3).
pub fn writeFrame(
    w: *std.Io.Writer,
    opcode: Opcode,
    payload: []const u8,
    mask_key: [4]u8,
) std.Io.Writer.Error!void {
    try w.writeByte(0x80 | @as(u8, @intFromEnum(opcode)));
    const len = payload.len;
    if (len < 126) {
        try w.writeByte(0x80 | @as(u8, @intCast(len)));
    } else if (len < 65536) {
        try w.writeByte(0x80 | 126);
        try w.writeInt(u16, @intCast(len), .big);
    } else {
        try w.writeByte(0x80 | 127);
        try w.writeInt(u64, len, .big);
    }
    try w.writeAll(&mask_key);
    for (payload, 0..) |b, i| try w.writeByte(b ^ mask_key[i % 4]);
}

/// Read exactly one frame from `reader`. Handles the (rare, spec-legal) case of
/// a masked server frame too. Payload is copied into `alloc`. `error.Closed`
/// on end-of-stream mid-frame.
pub fn readFrame(reader: *std.Io.Reader, alloc: std.mem.Allocator, max_payload: usize) WsError!Frame {
    const b0 = reader.takeByte() catch return error.Closed;
    const fin = (b0 & 0x80) != 0;
    const opcode: Opcode = @enumFromInt(@as(u4, @truncate(b0)));

    const b1 = reader.takeByte() catch return error.Closed;
    const masked = (b1 & 0x80) != 0;
    var len: u64 = b1 & 0x7F;
    if (len == 126) {
        const a = reader.takeArray(2) catch return error.Closed;
        len = std.mem.readInt(u16, a, .big);
    } else if (len == 127) {
        const a = reader.takeArray(8) catch return error.Closed;
        len = std.mem.readInt(u64, a, .big);
    }
    if (len > max_payload) return error.MessageTooLarge;

    var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
    if (masked) {
        const a = reader.takeArray(4) catch return error.Closed;
        mask_key = a.*;
    }

    const payload = alloc.alloc(u8, @intCast(len)) catch return error.OutOfMemory;
    errdefer alloc.free(payload);
    reader.readSliceAll(payload) catch return error.Closed;
    if (masked) {
        for (payload, 0..) |*p, i| p.* ^= mask_key[i % 4];
    }
    return .{ .fin = fin, .opcode = opcode, .payload = payload };
}

/// Non-cryptographic per-frame mask. Masking exists to defeat transparent-proxy
/// cache poisoning; over TLS the key's unpredictability is not security
/// critical, so a monotonic counter is sufficient (and avoids a RNG that 0.16
/// gates behind `Io`). Tests pass explicit keys to `writeFrame`.
var mask_counter: std.atomic.Value(u64) = .{ .raw = 0x9E37_79B9_7F4A_7C15 };
pub fn nextMask() [4]u8 {
    const n = mask_counter.fetchAdd(0x1000_0193, .monotonic);
    var out: [4]u8 = undefined;
    std.mem.writeInt(u32, &out, @truncate(n ^ (n >> 29)), .little);
    return out;
}

// -------------------------------------------------------------- WsConn seam

pub const Message = struct {
    opcode: Opcode,
    /// Owned by the allocator passed to `read`.
    payload: []u8,
};

/// Duck-typed connection the streaming engines talk to. Production wires
/// `TlsWsConn`; tests can wire a scripted double. (The engines also pump
/// directly off a `*std.Io.Reader` for the frame-ordering tests.)
pub const WsConn = struct {
    ctx: *anyopaque,
    send_fn: *const fn (ctx: *anyopaque, opcode: Opcode, payload: []const u8) WsError!void,
    read_fn: *const fn (ctx: *anyopaque, alloc: std.mem.Allocator) WsError!Frame,
    close_fn: *const fn (ctx: *anyopaque) void,

    pub fn sendText(self: WsConn, payload: []const u8) WsError!void {
        return self.send_fn(self.ctx, .text, payload);
    }
    pub fn sendBinary(self: WsConn, payload: []const u8) WsError!void {
        return self.send_fn(self.ctx, .binary, payload);
    }
    pub fn send(self: WsConn, opcode: Opcode, payload: []const u8) WsError!void {
        return self.send_fn(self.ctx, opcode, payload);
    }
    pub fn readFrameC(self: WsConn, alloc: std.mem.Allocator) WsError!Frame {
        return self.read_fn(self.ctx, alloc);
    }
    pub fn close(self: WsConn) void {
        self.close_fn(self.ctx);
    }
};

// ------------------------------------------------------- live TLS/TCP driver

/// wss→https, ws→http (std.http.Client only knows http/https; the Upgrade
/// headers switch the protocol). Returns the rewritten URL in `buf`.
pub fn httpUrlForWs(buf: []u8, ws_url: []const u8) WsError![]const u8 {
    if (std.mem.startsWith(u8, ws_url, "wss://")) {
        return std.fmt.bufPrint(buf, "https://{s}", .{ws_url[6..]}) catch return error.InvalidUrl;
    } else if (std.mem.startsWith(u8, ws_url, "ws://")) {
        return std.fmt.bufPrint(buf, "http://{s}", .{ws_url[5..]}) catch return error.InvalidUrl;
    } else if (std.mem.startsWith(u8, ws_url, "http")) {
        return std.fmt.bufPrint(buf, "{s}", .{ws_url}) catch return error.InvalidUrl;
    }
    return error.InvalidUrl;
}

/// Live WebSocket over TLS, reusing `std.http.Client` for the connection. Owned
/// by the caller: `deinit` closes the socket. Not exercised headlessly (needs
/// real network + key); the frame codec it delegates to IS.
pub const TlsWsConn = struct {
    client: *std.http.Client,
    request: std.http.Client.Request,

    /// Perform the Upgrade handshake. `io` backs the client; `extra` carries
    /// auth (e.g. `Authorization: Token <key>` / `xi-api-key`). `nonce` seeds
    /// the Sec-WebSocket-Key (pass fresh random bytes).
    pub fn connect(
        gpa: std.mem.Allocator,
        client: *std.http.Client,
        url: []const u8,
        extra: []const std.http.Header,
        nonce: [16]u8,
    ) WsError!TlsWsConn {
        var url_buf: [1024]u8 = undefined;
        const http_url = try httpUrlForWs(&url_buf, url);
        const uri = std.Uri.parse(http_url) catch return error.InvalidUrl;

        var key_buf: [24]u8 = undefined;
        encodeKey(nonce, &key_buf);

        // Assemble Upgrade headers (key first four are the protocol switch).
        var headers: std.ArrayList(std.http.Header) = .empty;
        defer headers.deinit(gpa);
        headers.appendSlice(gpa, &.{
            .{ .name = "Upgrade", .value = "websocket" },
            .{ .name = "Connection", .value = "Upgrade" },
            .{ .name = "Sec-WebSocket-Version", .value = "13" },
            .{ .name = "Sec-WebSocket-Key", .value = &key_buf },
        }) catch return error.OutOfMemory;
        headers.appendSlice(gpa, extra) catch return error.OutOfMemory;

        var request = client.request(.GET, uri, .{
            .keep_alive = true,
            .redirect_behavior = .unhandled,
            .extra_headers = headers.items,
        }) catch return error.ConnectFailed;
        errdefer request.deinit();

        request.sendBodiless() catch return error.ConnectFailed;
        var redirect_buffer: [2048]u8 = undefined;
        const response = request.receiveHead(&redirect_buffer) catch return error.HandshakeFailed;
        if (@intFromEnum(response.head.status) != 101) return error.HandshakeFailed;

        return .{ .client = client, .request = request };
    }

    pub fn conn(self: *TlsWsConn) WsConn {
        return .{ .ctx = self, .send_fn = sendThunk, .read_fn = readThunk, .close_fn = closeThunk };
    }

    fn sendThunk(ctx: *anyopaque, opcode: Opcode, payload: []const u8) WsError!void {
        const self: *TlsWsConn = @ptrCast(@alignCast(ctx));
        const c = self.request.connection orelse return error.Closed;
        const w = c.writer();
        writeFrame(w, opcode, payload, nextMask()) catch return error.Closed;
        c.flush() catch return error.Closed;
    }

    fn readThunk(ctx: *anyopaque, alloc: std.mem.Allocator) WsError!Frame {
        const self: *TlsWsConn = @ptrCast(@alignCast(ctx));
        const c = self.request.connection orelse return error.Closed;
        return readFrame(c.reader(), alloc, max_message_bytes);
    }

    fn closeThunk(ctx: *anyopaque) void {
        const self: *TlsWsConn = @ptrCast(@alignCast(ctx));
        if (self.request.connection) |c| {
            // Best-effort close frame, then drop the request (frees the conn).
            writeFrame(c.writer(), .close, "", nextMask()) catch {};
            c.flush() catch {};
        }
        self.request.deinit();
    }
};

// -------------------------------------------------------------------- tests

const testing = std.testing;

test "compute accept matches RFC 6455 example" {
    var out: [28]u8 = undefined;
    computeAccept("dGhlIHNhbXBsZSBub25jZQ==", &out);
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &out);
}

test "encode key is 24 base64 chars" {
    var out: [24]u8 = undefined;
    encodeKey(.{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 }, &out);
    try testing.expectEqualStrings("AAECAwQFBgcICQoLDA0ODw==", &out);
}

test "client frame round-trips through the decoder" {
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    try writeFrame(&aw.writer, .binary, "hello websocket", mask);
    const bytes = aw.written();
    try testing.expectEqual(clientFrameSize("hello websocket".len), bytes.len);

    var reader = std.Io.Reader.fixed(bytes);
    var frame = try readFrame(&reader, testing.allocator, max_message_bytes);
    defer frame.deinit(testing.allocator);
    try testing.expect(frame.fin);
    try testing.expectEqual(Opcode.binary, frame.opcode);
    try testing.expectEqualStrings("hello websocket", frame.payload);
}

test "unmasked server text frame decodes (RFC 6455 §5.7 example)" {
    // A single-frame unmasked "Hello": 0x81 0x05 H e l l o
    const bytes = [_]u8{ 0x81, 0x05, 0x48, 0x65, 0x6c, 0x6c, 0x6f };
    var reader = std.Io.Reader.fixed(&bytes);
    var frame = try readFrame(&reader, testing.allocator, max_message_bytes);
    defer frame.deinit(testing.allocator);
    try testing.expectEqual(Opcode.text, frame.opcode);
    try testing.expectEqualStrings("Hello", frame.payload);
}

test "extended 16-bit length frame decodes" {
    const payload = "x" ** 200;
    var aw: std.Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeFrame(&aw.writer, .text, payload, .{ 1, 2, 3, 4 });
    // 200 >= 126 → 2-byte extended length
    try testing.expectEqual(@as(usize, 2 + 2 + 4 + 200), aw.written().len);

    var reader = std.Io.Reader.fixed(aw.written());
    var frame = try readFrame(&reader, testing.allocator, max_message_bytes);
    defer frame.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 200), frame.payload.len);
    try testing.expectEqualStrings(payload, frame.payload);
}

test "message over cap is rejected" {
    const bytes = [_]u8{ 0x82, 126, 0x01, 0x00 }; // binary, len=256
    var reader = std.Io.Reader.fixed(&bytes);
    try testing.expectError(error.MessageTooLarge, readFrame(&reader, testing.allocator, 128));
}

test "truncated frame reports Closed" {
    const bytes = [_]u8{0x81}; // opcode byte only
    var reader = std.Io.Reader.fixed(&bytes);
    try testing.expectError(error.Closed, readFrame(&reader, testing.allocator, max_message_bytes));
}

test "ws→https url rewrite" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("https://api.deepgram.com/v1/listen", try httpUrlForWs(&buf, "wss://api.deepgram.com/v1/listen"));
    try testing.expectEqualStrings("http://localhost:8080/x", try httpUrlForWs(&buf, "ws://localhost:8080/x"));
    try testing.expectError(error.InvalidUrl, httpUrlForWs(&buf, "ftp://nope"));
}

test "TlsWsConn symbols type-check" {
    _ = &TlsWsConn.connect;
    _ = &TlsWsConn.conn;
    _ = &nextMask;
}
