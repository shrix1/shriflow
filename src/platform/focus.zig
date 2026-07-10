//! Focused-element probe via AXUIElement — TODO(P1).
//! System-wide → kAXFocusedUIElementAttribute; editable roles + AXValue
//! settability; kAXSecureTextField subrole → secure; per-app quirks table
//! (terminals prefer type_unicode).

const std = @import("std");
const contracts = @import("../contracts.zig");

/// Per-app injection overrides (P1 fills from QA; P5 extends).
pub fn preferredMethod(bundle_id: []const u8) ?contracts.InjectMethod {
    const typed_apps = [_][]const u8{ "com.apple.Terminal", "com.googlecode.iterm2" };
    for (typed_apps) |app| {
        if (std.mem.eql(u8, bundle_id, app)) return .type_unicode;
    }
    return null;
}

pub fn probe() contracts.FocusInfo {
    return .{ .ax_ok = false }; // TODO(P1): real AX probe
}

test "terminal apps prefer typing" {
    try std.testing.expectEqual(contracts.InjectMethod.type_unicode, preferredMethod("com.apple.Terminal").?);
    try std.testing.expectEqual(@as(?contracts.InjectMethod, null), preferredMethod("com.google.Chrome"));
}
