//! Settings persistence — TODO(P2c).
//! Versioned JSON at ~/Library/Application Support/Shriflow/settings.json,
//! atomic writes (tmp+rename), migrations from schema_version. In-memory
//! shape is contracts.Settings. Persistence via fx.readFile/writeFile from
//! update arms (1 MiB cap is plenty).

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn defaultSettings() contracts.Settings {
    return .{};
}

test "defaults match plan" {
    const s = defaultSettings();
    try std.testing.expectEqual(contracts.EngineId.groq, s.cloud_engine);
    try std.testing.expect(s.formatter_enabled);
    try std.testing.expectEqual(contracts.BindingKind.fn_key, s.dictation_binding.kind);
}
