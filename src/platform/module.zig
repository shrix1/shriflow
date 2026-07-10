//! Platform module facade + Bridge — TODO(P1).
//! Owns: CGEventTap hotkeys, AudioUnit mic, AX focus/inject, permissions,
//! HUD panel host, and the cross-thread Bridge ring (contracts.Bridge).
//! Everything behind `cmd()`; events out via the Bridge.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const hotkeys = @import("hotkeys.zig");
pub const focus = @import("focus.zig");
pub const inject = @import("inject.zig");
pub const mic = @import("mic.zig");
pub const permissions = @import("permissions.zig");
pub const panel = @import("panel.zig");

extern fn shriflow_shim_version() c_int;

/// Compile/link probe for the Obj-C shim (headless-safe).
pub fn shimVersion() i32 {
    return @intCast(shriflow_shim_version());
}

pub const Platform = struct {
    /// TODO(P1): Bridge ring + deliver wiring + subsystem lifecycles.
    started: bool = false,

    pub fn start(self: *Platform) void {
        self.started = true; // TODO(P1)
    }

    pub fn cmd(self: *Platform, command: contracts.PlatformCmd) void {
        _ = self;
        _ = command; // TODO(P1)
    }

    /// Loop-thread drain: append pending events into `out`, return count.
    pub fn drain(self: *Platform, out: []contracts.PlatformEvent) usize {
        _ = self;
        _ = out; // TODO(P1)
        return 0;
    }
};

test {
    _ = hotkeys;
    _ = focus;
    _ = inject;
    _ = mic;
    _ = permissions;
    _ = panel;
}

test "platform stub" {
    var p = Platform{};
    p.start();
    try std.testing.expect(p.started);
    var buf: [4]contracts.PlatformEvent = undefined;
    try std.testing.expectEqual(@as(usize, 0), p.drain(&buf));
}
