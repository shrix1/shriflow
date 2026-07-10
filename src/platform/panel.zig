//! HUD panel host + drawing (P1). The Path A/B decision lives here.
//!
//! ============================ DECISION: PATH B ============================
//! path  = B — a real non-activating `NSPanel` created and drawn by the shim
//!         (panel_shim.m), NOT the SDK-declared `hud` window of Path A.
//! why   = 1. Focus-steal is the project's #1 risk (PLAN.md §6). An
//!            `NSPanel` with `NSWindowStyleMaskNonactivatingPanel` +
//!            `canBecomeKeyWindow == NO` + `.statusBar` level + collection
//!            behavior {canJoinAllSpaces, fullScreenAuxiliary, stationary,
//!            ignoresCycle} CANNOT become key/main — the guarantee is by
//!            construction, not by munging a window the SDK owns.
//!         2. Path A needs `Options.windows_fn` + `.window_view` wired in
//!            src/main.zig (owned by P4/P3, frozen against P1 edits). Path B
//!            is entirely inside P1's files (panel.zig + panel_shim.m) — host
//!            AND drawing — exactly as the P1 work order requires, with zero
//!            cross-owner coordination.
//!         3. The pill (✕ | waveform | ✓), spinner, success/error flash, and
//!            fallback card are drawn by one AppKit `NSView.drawRect` from
//!            theme.zig tokens, driven by state pushed from here — no SDK
//!            gpu_surface/chart dependency, no rebuild coupling.
//! cost  = the HUD is not visible to `native automate` snapshots/screenshots
//!         (those cover SDK gpu_surface views only), so HUD visual + focus QA
//!         is manual on the user's Mac (tests/platform-qa.md).
//! (Also recorded in PLAN.md's decision log.)
//! =========================================================================
//!
//! Session/UI code talks ONLY `PlatformCmd.hud` (a `contracts.HudState`); the
//! Path-B choice never leaks upward. Bottom-center of the screen owning the
//! frontmost window, multi-display correct; button hits → `PlatformEvent.panel`.

const std = @import("std");
const contracts = @import("../contracts.zig");
const theme = @import("../theme.zig");
const bus = @import("bus.zig");

// ------------------------------------------------ pure geometry (unit-tested)

pub const Rect = struct { x: f64, y: f64, w: f64, h: f64 };
pub const Point = struct { x: f64, y: f64 };

/// Index of the screen that owns `center` (contains it), else the screen whose
/// center is nearest, else 0. All rects and the point are in one coordinate
/// space (Cocoa global, bottom-left origin). Never panics: empty list → 0.
pub fn pickScreen(center: Point, screens: []const Rect) usize {
    if (screens.len == 0) return 0;
    for (screens, 0..) |s, i| {
        if (center.x >= s.x and center.x < s.x + s.w and
            center.y >= s.y and center.y < s.y + s.h) return i;
    }
    // No containment (frontmost window off every screen / bad input): nearest.
    var best: usize = 0;
    var best_d: f64 = std.math.floatMax(f64);
    for (screens, 0..) |s, i| {
        const dx = (s.x + s.w / 2) - center.x;
        const dy = (s.y + s.h / 2) - center.y;
        const d = dx * dx + dy * dy;
        if (d < best_d) {
            best_d = d;
            best = i;
        }
    }
    return best;
}

/// Bottom-left origin of a `w`×`h` surface horizontally centered on `screen`
/// and sitting `bottom_margin` points above its bottom edge (Cocoa coords).
pub fn bottomCenterOrigin(screen: Rect, w: f64, h: f64, bottom_margin: f64) Point {
    _ = h;
    return .{
        .x = screen.x + (screen.w - w) / 2,
        .y = screen.y + bottom_margin,
    };
}

/// Bottom-left origin of the fallback card: centered on `screen`, stacked
/// `gap` points above the pill (whose top edge is `pill_y + pill_h`).
pub fn cardOrigin(screen: Rect, card_w: f64, card_h: f64, pill_y: f64, pill_h: f64, gap: f64) Point {
    _ = card_h;
    return .{
        .x = screen.x + (screen.w - card_w) / 2,
        .y = pill_y + pill_h + gap,
    };
}

/// Theme adapters: the shim (Obj-C, can't import Zig) draws the HUD straight
/// from theme.zig tokens through these — one source of truth, so a P4 token
/// change reaches the pill/card with no shim edit.
export fn shriflow_theme_color(token: c_int, r: *f64, g: *f64, b: *f64, a: *f64) callconv(.c) void {
    const c: theme.Rgba = switch (token) {
        0 => theme.hud_bg,
        1 => theme.hud_text,
        2 => theme.hud_muted,
        3 => theme.hud_cancel,
        4 => theme.hud_confirm,
        5 => theme.hud_wave,
        6 => theme.hud_error,
        else => theme.hud_bg,
    };
    r.* = c.r;
    g.* = c.g;
    b.* = c.b;
    a.* = c.a;
}

export fn shriflow_theme_metric(id: c_int) callconv(.c) f64 {
    return switch (id) {
        0 => theme.pill_width,
        1 => theme.pill_height,
        2 => theme.pill_bottom_margin,
        3 => theme.card_width,
        4 => theme.card_min_height,
        5 => theme.radius_pill,
        6 => theme.radius_card,
        else => 0,
    };
}

/// C-ABI entry the shim calls with its live NSScreen frames + frontmost-window
/// center: picks the owning screen and returns the pill's bottom-left origin.
/// `screens` is flat [x,y,w,h]×n. Keeps all HUD placement math in tested Zig.
export fn shriflow_panel_pill_origin(
    screens: [*]const f64,
    n: usize,
    center_x: f64,
    center_y: f64,
    pill_w: f64,
    pill_h: f64,
    bottom_margin: f64,
    out_x: *f64,
    out_y: *f64,
) callconv(.c) void {
    var buf: [8]Rect = undefined;
    const count = @min(n, buf.len);
    for (0..count) |i| {
        buf[i] = .{ .x = screens[i * 4], .y = screens[i * 4 + 1], .w = screens[i * 4 + 2], .h = screens[i * 4 + 3] };
    }
    const idx = pickScreen(.{ .x = center_x, .y = center_y }, buf[0..count]);
    const screen = if (count == 0) Rect{ .x = 0, .y = 0, .w = 1440, .h = 900 } else buf[idx];
    const origin = bottomCenterOrigin(screen, pill_w, pill_h, bottom_margin);
    out_x.* = origin.x;
    out_y.* = origin.y;
}

// ------------------------------------------------------------ shim interface

/// Wire state (matches shriflow_hud_apply in panel_shim.m).
const WireState = enum(c_int) { hidden = 0, recording = 1, processing = 2, success = 3, err = 4, card = 5 };

const HudActionCb = *const fn (ctx: ?*anyopaque, action: c_int) callconv(.c) void;

extern fn shriflow_hud_apply(state: c_int, text: [*]const u8, text_len: usize, hint_no_target: c_int) void;
extern fn shriflow_hud_set_level(rms: f32) void;
extern fn shriflow_hud_set_action_cb(cb: HudActionCb, ctx: ?*anyopaque) void;

// ------------------------------------------------------------------- driver

/// Owns the HUD lifecycle for the Platform. All methods run on the loop
/// (main) thread — `Platform.cmd` is dispatched from `update`.
pub const Panel = struct {
    poster: bus.Poster = .{},
    bound: bool = false,

    pub fn bind(self: *Panel, poster: bus.Poster) void {
        self.poster = poster;
        if (!self.bound) {
            shriflow_hud_set_action_cb(onAction, self);
            self.bound = true;
        }
    }

    /// Render a HUD state. The card/error carry text; other states ignore it.
    pub fn apply(self: *Panel, state: contracts.HudState) void {
        _ = self;
        switch (state) {
            .hidden => call(.hidden, "", false),
            .recording => call(.recording, "", false),
            .processing => call(.processing, "", false),
            .success => call(.success, "", false),
            .err => |m| call(.err, m.slice(), false),
            .card => |c| {
                // The transcript is already on the clipboard when the card
                // shows (session guarantees it); the card renders the hint +
                // a Copy affordance. Text is supplied out-of-band by the shim's
                // last clipboard write, so we pass the hint flag only.
                call(.card, "", c.hint_no_target);
            },
        }
    }

    /// Feed one RMS sample to the waveform (called on each `.audio_level`).
    pub fn level(_: *Panel, rms: f32) void {
        shriflow_hud_set_level(rms);
    }

    fn onAction(ctx: ?*anyopaque, action: c_int) callconv(.c) void {
        const self: *Panel = @ptrCast(@alignCast(ctx.?));
        const pa: contracts.PanelAction = switch (action) {
            0 => .cancel_pressed,
            1 => .confirm_pressed,
            2 => .copy_pressed,
            else => .card_dismissed,
        };
        self.poster.post(.{ .panel = pa });
    }
};

fn call(state: WireState, text: []const u8, hint: bool) void {
    shriflow_hud_apply(@intFromEnum(state), text.ptr, text.len, @intFromBool(hint));
}

// -------------------------------------------------------------------- tests

test "pickScreen: containment wins" {
    const screens = [_]Rect{
        .{ .x = 0, .y = 0, .w = 1440, .h = 900 }, // primary
        .{ .x = 1440, .y = 0, .w = 2560, .h = 1440 }, // right, larger
    };
    try std.testing.expectEqual(@as(usize, 0), pickScreen(.{ .x = 700, .y = 400 }, &screens));
    try std.testing.expectEqual(@as(usize, 1), pickScreen(.{ .x = 2000, .y = 700 }, &screens));
}

test "pickScreen: off-screen point falls to nearest, never panics" {
    const screens = [_]Rect{
        .{ .x = 0, .y = 0, .w = 1440, .h = 900 },
        .{ .x = 1440, .y = 0, .w = 1440, .h = 900 },
    };
    // Far to the right of both → nearest is screen 1.
    try std.testing.expectEqual(@as(usize, 1), pickScreen(.{ .x = 9000, .y = 450 }, &screens));
    // Empty list is safe.
    try std.testing.expectEqual(@as(usize, 0), pickScreen(.{ .x = 0, .y = 0 }, &.{}));
}

test "bottomCenterOrigin centers horizontally and lifts off the bottom" {
    const screen = Rect{ .x = 0, .y = 0, .w = 1440, .h = 900 };
    const o = bottomCenterOrigin(screen, theme.pill_width, theme.pill_height, theme.pill_bottom_margin);
    try std.testing.expectEqual(@as(f64, (1440 - theme.pill_width) / 2), o.x);
    try std.testing.expectEqual(@as(f64, theme.pill_bottom_margin), o.y);
}

test "bottomCenterOrigin respects a non-zero screen origin (second display)" {
    const screen = Rect{ .x = 1440, .y = -200, .w = 1000, .h = 600 };
    const o = bottomCenterOrigin(screen, 100, 40, 48);
    try std.testing.expectEqual(@as(f64, 1440 + (1000 - 100) / 2), o.x);
    try std.testing.expectEqual(@as(f64, -200 + 48), o.y);
}

test "cardOrigin stacks above the pill on the same screen" {
    const screen = Rect{ .x = 0, .y = 0, .w = 1440, .h = 900 };
    const pill = bottomCenterOrigin(screen, theme.pill_width, theme.pill_height, theme.pill_bottom_margin);
    const c = cardOrigin(screen, theme.card_width, theme.card_min_height, pill.y, theme.pill_height, 12);
    try std.testing.expectEqual(@as(f64, (1440 - theme.card_width) / 2), c.x);
    try std.testing.expect(c.y > pill.y + theme.pill_height); // strictly above the pill
}
