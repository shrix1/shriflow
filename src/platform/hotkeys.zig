//! Global hotkeys via CGEventTap — TODO(P1).
//! keyDown/keyUp/flagsChanged session tap; Fn via kCGEventFlagMaskSecondaryFn
//! with event consumption; hold-vs-tap (< contracts.hold_tap_threshold_ms);
//! Esc-while-active → .cancel; tap re-enable on kCGEventTapDisabledByTimeout;
//! capture-next-binding mode for the settings recorder.

const std = @import("std");
const contracts = @import("../contracts.zig");

/// Pure hold-vs-tap disambiguator (unit-testable state machine).
pub const HoldTap = struct {
    down_at_ms: u64 = 0,
    is_down: bool = false,

    pub fn onDown(self: *HoldTap, at_ms: u64) void {
        self.down_at_ms = at_ms;
        self.is_down = true;
    }

    /// Returns .tap for a quick press, .up for a hold release.
    pub fn onUp(self: *HoldTap, at_ms: u64) contracts.HotkeyAction {
        self.is_down = false;
        return if (at_ms -| self.down_at_ms < contracts.hold_tap_threshold_ms) .tap else .up;
    }
};

test "hold vs tap threshold" {
    var ht = HoldTap{};
    ht.onDown(1000);
    try std.testing.expectEqual(contracts.HotkeyAction.tap, ht.onUp(1000 + contracts.hold_tap_threshold_ms - 1));
    ht.onDown(2000);
    try std.testing.expectEqual(contracts.HotkeyAction.up, ht.onUp(2000 + contracts.hold_tap_threshold_ms));
}
