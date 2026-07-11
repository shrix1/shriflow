//! API-key storage (P2c). Keys live in the macOS Keychain via the SDK runtime
//! credentials service (service = contracts.keychain_service, account =
//! provider tag). Keys never touch settings.json, history, logs, or traces.
//!
//! The runtime credential calls need a live `*Runtime` (they hit the platform
//! Keychain), so the thin wrappers here take one. Pure, runtime-free logic —
//! account naming, presence bookkeeping, redaction — is unit-tested. The P3
//! session holds the Runtime and calls get/set/delete; engines receive the
//! resolved key by value in SttOpts/FormatCtx and never see the store.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const service = contracts.keychain_service;

/// Keychain account for a provider's key. STT and formatter share one key per
/// provider (e.g. Groq STT + Groq LLM = one "groq" entry), matching the
/// settings UX of one field per provider.
pub fn accountName(engine: contracts.EngineId) []const u8 {
    return @tagName(engine);
}

/// Providers that require a user-supplied key (local engines never do).
pub fn requiresKey(engine: contracts.EngineId) bool {
    return !engine.isLocal();
}

/// Redact a key for any human-facing surface: keep the last 4 chars, mask the
/// rest. Used by the settings "•••• 1a2b" affordance and safe logging.
pub fn redact(buf: []u8, key: []const u8) []const u8 {
    if (key.len == 0) return "";
    const tail = @min(key.len, 4);
    var n: usize = 0;
    const dots = @min(buf.len -| tail, 4);
    while (n < dots) : (n += 1) buf[n] = '.';
    const keep = key[key.len - tail ..];
    const room = @min(keep.len, buf.len -| n);
    @memcpy(buf[n .. n + room], keep[0..room]);
    return buf[0 .. n + room];
}

/// Runtime-backed store. `RuntimeT` is duck-typed (native_sdk.Runtime in the
/// app; a fake in tests) exposing setCredential/getCredential/deleteCredential.
pub fn Store(comptime RuntimeT: type) type {
    return struct {
        runtime: *RuntimeT,
        const Self = @This();

        pub fn set(self: Self, engine: contracts.EngineId, secret: []const u8) !void {
            try self.runtime.setCredential(.{ .service = service, .account = accountName(engine), .secret = secret });
        }

        /// Reads the key into `out`, returning the slice, or null when absent.
        pub fn get(self: Self, engine: contracts.EngineId, out: []u8) !?[]const u8 {
            return self.runtime.getCredential(.{ .service = service, .account = accountName(engine) }, out);
        }

        pub fn delete(self: Self, engine: contracts.EngineId) !void {
            try self.runtime.deleteCredential(.{ .service = service, .account = accountName(engine) });
        }

        pub fn has(self: Self, engine: contracts.EngineId) bool {
            var buf: [256]u8 = undefined;
            const got = self.get(engine, &buf) catch return false;
            return got != null and got.?.len > 0;
        }
    };
}

// -------------------------------------------------------------------- tests

/// In-memory Keychain double conforming to the runtime credential shape.
const FakeRuntime = struct {
    map: std.StringHashMap([]u8),
    alloc: std.mem.Allocator,

    fn init(a: std.mem.Allocator) FakeRuntime {
        return .{ .map = std.StringHashMap([]u8).init(a), .alloc = a };
    }
    fn deinit(self: *FakeRuntime) void {
        var it = self.map.iterator();
        while (it.next()) |e| {
            self.alloc.free(e.key_ptr.*);
            self.alloc.free(e.value_ptr.*);
        }
        self.map.deinit();
    }
    fn key(self: *FakeRuntime, service_: []const u8, account: []const u8) ![]u8 {
        return std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ service_, account });
    }
    fn setCredential(self: *FakeRuntime, o: struct { service: []const u8, account: []const u8, secret: []const u8 }) !void {
        const k = try self.key(o.service, o.account);
        if (self.map.fetchRemove(k)) |old| {
            self.alloc.free(old.key);
            self.alloc.free(old.value);
        }
        errdefer self.alloc.free(k);
        try self.map.put(k, try self.alloc.dupe(u8, o.secret));
    }
    fn getCredential(self: *FakeRuntime, o: struct { service: []const u8, account: []const u8 }, out: []u8) !?[]const u8 {
        const k = try self.key(o.service, o.account);
        defer self.alloc.free(k);
        const v = self.map.get(k) orelse return null;
        const n = @min(v.len, out.len);
        @memcpy(out[0..n], v[0..n]);
        return out[0..n];
    }
    fn deleteCredential(self: *FakeRuntime, o: struct { service: []const u8, account: []const u8 }) !void {
        const k = try self.key(o.service, o.account);
        defer self.alloc.free(k);
        if (self.map.fetchRemove(k)) |old| {
            self.alloc.free(old.key);
            self.alloc.free(old.value);
        }
    }
};

test "account names are provider tags" {
    try std.testing.expectEqualStrings("groq", accountName(.groq));
    try std.testing.expectEqualStrings("vercel_gateway", accountName(.vercel_gateway));
    try std.testing.expect(requiresKey(.groq));
    try std.testing.expect(!requiresKey(.whispercpp));
}

test "redaction keeps only the tail" {
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("....6b2c", redact(&buf, "gsk_secret_key_a96b2c"));
    try std.testing.expectEqualStrings("", redact(&buf, ""));
}

test "store set/get/delete via the fake keychain" {
    const a = std.testing.allocator;
    var fake = FakeRuntime.init(a);
    defer fake.deinit();
    const store = Store(FakeRuntime){ .runtime = &fake };

    try std.testing.expect(!store.has(.groq));
    try store.set(.groq, "gsk_live_123");
    try std.testing.expect(store.has(.groq));

    var out: [256]u8 = undefined;
    try std.testing.expectEqualStrings("gsk_live_123", (try store.get(.groq, &out)).?);

    // Providers are isolated by account.
    try std.testing.expect(!store.has(.mistral));

    try store.delete(.groq);
    try std.testing.expect(!store.has(.groq));
}
