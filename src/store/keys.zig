//! API-key storage — TODO(P2c).
//! macOS Keychain via the runtime credentials service (service =
//! contracts.keychain_service, account = provider id, e.g. "groq").
//! Never write keys to settings JSON or logs.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn accountName(engine: contracts.EngineId) []const u8 {
    return @tagName(engine);
}

test "account names are provider tags" {
    try std.testing.expectEqualStrings("groq", accountName(.groq));
    try std.testing.expectEqualStrings("deepgram", accountName(.deepgram));
}
