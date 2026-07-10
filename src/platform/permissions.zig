//! TCC permissions — TODO(P1).
//! Microphone (AVCaptureDevice), Accessibility (AXIsProcessTrustedWithOptions),
//! Input Monitoring (IOHIDCheckAccess/IOHIDRequestAccess); System Settings
//! deep links x-apple.systempreferences:com.apple.preference.security?Privacy_*.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn check(kind: contracts.PermKind) contracts.PermState {
    _ = kind; // TODO(P1)
    return .unknown;
}

pub fn settingsPaneUrl(kind: contracts.PermKind) []const u8 {
    return switch (kind) {
        .microphone => "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
        .accessibility => "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        .input_monitoring => "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
    };
}

test "pane urls" {
    try std.testing.expect(std.mem.endsWith(u8, settingsPaneUrl(.accessibility), "Privacy_Accessibility"));
}
