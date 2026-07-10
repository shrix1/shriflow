//! HUD panel host — TODO(P1). The Path A/B decision lives here.
//! Path A: SDK-declared `hud` window (windows_fn) munged non-activating via
//! panel_shim (level=.statusBar, collectionBehavior canJoinAllSpaces+
//! fullScreenAuxiliary+stationary, preventsActivation where possible).
//! Path B: real NSPanel(.nonactivatingPanel) drawn by the shim (CALayer pill),
//! actions back as PlatformEvent.panel.
//! Either way: bottom-center of the screen owning the frontmost window;
//! session/UI talk ONLY PlatformCmd.hud — the choice never leaks upward.
//! DECISION RECORD (P1 fills): path = ?, why = ?

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn apply(state: contracts.HudState) void {
    _ = state; // TODO(P1)
}

test {
    std.testing.refAllDecls(@This());
}
