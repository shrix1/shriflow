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

// ------------------------------------------------ notch geometry (pure, tested)
// The notch overlay: pure-black wings extending the physical camera housing,
// with the fallback card / error message expanding as a dropdown below it.
// The shim feeds raw NSScreen facts (frame, safeAreaInsets.top, auxiliary-area
// widths); ALL layout math lives here so it stays unit-tested.

/// HUD placement preference (wire ints; mirrors contracts.HudPlacement and the
/// shim's gPlacement): what the user picked in Settings → Behavior.
pub const Placement = enum(c_int) { auto = 0, notch = 1, bottom = 2 };

/// Resolved layout mode for one show (mirrors the shim's gHudMode).
pub const Mode = enum(c_int) { bottom = 0, notch = 1 };

/// True only when the screen reports a real camera housing. The aux-width
/// guards follow NotchDrop: some configurations report a non-zero safe-area
/// top with zero-width auxiliary areas — treat those as no-notch.
pub fn hasNotch(safe_top: f64, aux_left_w: f64, aux_right_w: f64) bool {
    return safe_top > 0 and aux_left_w > 0 and aux_right_w > 0;
}

/// Physical notch rect in Cocoa global coords (the de-facto standard formula
/// used by boring.notch / NotchDrop / DynamicNotchKit): width = screen width
/// minus both auxiliary areas, horizontally centered, flush with the top edge.
pub fn notchRect(screen: Rect, safe_top: f64, aux_left_w: f64, aux_right_w: f64) Rect {
    const w = screen.w - aux_left_w - aux_right_w;
    return .{
        .x = screen.x + (screen.w - w) / 2,
        .y = screen.y + screen.h - safe_top,
        .w = w,
        .h = safe_top,
    };
}

/// The notch overlay's full layout for one show. `panel` is the NSPanel frame
/// in Cocoa GLOBAL coords (fixed per show, sized for the largest state, top
/// edge flush with the screen top). The other rects are VIEW-LOCAL
/// (bottom-left origin, non-flipped — matching the shim's isFlipped == NO):
/// `shape` is the black slab strip (wings + notch) hugging the top of the
/// view, `left_wing` hosts the bars/spinner/check, and `dropdown` is the
/// card/error extension directly below the shape.
pub const NotchLayout = struct {
    panel: Rect,
    shape: Rect,
    left_wing: Rect,
    dropdown: Rect,
};

/// null when the screen has no real notch (caller falls back to the bottom
/// pill). Panel width = notch + a wing each side; height = notch + dropdown.
pub fn notchLayout(
    screen: Rect,
    safe_top: f64,
    aux_left_w: f64,
    aux_right_w: f64,
    wing_w: f64,
    card_h: f64,
) ?NotchLayout {
    if (!hasNotch(safe_top, aux_left_w, aux_right_w)) return null;
    const notch = notchRect(screen, safe_top, aux_left_w, aux_right_w);
    const pw = notch.w + 2 * wing_w;
    const ph = notch.h + card_h;
    return .{
        .panel = .{ .x = notch.x - wing_w, .y = screen.y + screen.h - ph, .w = pw, .h = ph },
        .shape = .{ .x = 0, .y = card_h, .w = pw, .h = notch.h },
        .left_wing = .{ .x = 0, .y = card_h, .w = wing_w, .h = notch.h },
        .dropdown = .{ .x = 0, .y = 0, .w = pw, .h = card_h },
    };
}

/// Which layout runs this show. `target_is_notched` = the screen owning the
/// frontmost window IS the notched built-in; `builtin_has_notch` = a notched
/// built-in display exists at all.
/// - .bottom → always the bottom pill (user's explicit choice).
/// - .notch  → the notch overlay whenever a notched built-in exists (drawn on
///             the built-in even if the frontmost window is elsewhere), else
///             bottom.
/// - .auto   → notch only when dictating INTO the notched screen; a frontmost
///             window on an external display keeps the bottom pill there.
pub fn resolveMode(placement: Placement, target_is_notched: bool, builtin_has_notch: bool) Mode {
    return switch (placement) {
        .bottom => .bottom,
        .notch => if (builtin_has_notch) .notch else .bottom,
        .auto => if (target_is_notched) .notch else .bottom,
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
        7 => theme.hud_notch_bg,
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
        7 => @as(f64, @floatFromInt(theme.wave_bars)),
        8 => theme.wave_bar_width,
        9 => theme.wave_min_h,
        10 => theme.wave_max_h,
        11 => theme.chip_diameter,
        12 => theme.chip_pad,
        13 => theme.wave_inner_pad,
        // Notch overlay (append-only; mirror panel_shim.m M_NOTCH_*).
        14 => theme.notch_wing_w,
        15 => theme.notch_bottom_radius,
        16 => @as(f64, @floatFromInt(theme.notch_bar_count)),
        17 => theme.notch_bar_w,
        18 => theme.notch_bar_min_h,
        19 => theme.notch_bar_max_h,
        20 => theme.notch_wave_inner_pad,
        21 => theme.notch_card_h,
        22 => theme.notch_card_radius,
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

/// Which screen (index into the same flat [x,y,w,h]×n list the shim already
/// builds) owns the frontmost-window center. Thin wrapper over pickScreen so
/// the shim's notch path and pill path agree on screen selection.
export fn shriflow_panel_pick_screen(
    screens: [*]const f64,
    n: usize,
    center_x: f64,
    center_y: f64,
) callconv(.c) c_int {
    var buf: [8]Rect = undefined;
    const count = @min(n, buf.len);
    for (0..count) |i| {
        buf[i] = .{ .x = screens[i * 4], .y = screens[i * 4 + 1], .w = screens[i * 4 + 2], .h = screens[i * 4 + 3] };
    }
    return @intCast(pickScreen(.{ .x = center_x, .y = center_y }, buf[0..count]));
}

/// resolveMode over the wire (ints mirror Placement/Mode).
export fn shriflow_panel_resolve_mode(
    placement: c_int,
    target_is_notched: c_int,
    builtin_has_notch: c_int,
) callconv(.c) c_int {
    const p: Placement = switch (placement) {
        1 => .notch,
        2 => .bottom,
        else => .auto,
    };
    return @intFromEnum(resolveMode(p, target_is_notched != 0, builtin_has_notch != 0));
}

/// notchLayout over the wire: `out` receives 16 doubles — panel, shape,
/// left_wing, dropdown, each as {x,y,w,h}. Returns 1 when the screen has a
/// real notch (out is filled), 0 when the caller must fall back to bottom.
export fn shriflow_panel_notch_layout(
    sx: f64,
    sy: f64,
    sw: f64,
    sh: f64,
    safe_top: f64,
    aux_left_w: f64,
    aux_right_w: f64,
    wing_w: f64,
    card_h: f64,
    out: [*]f64,
) callconv(.c) c_int {
    const layout = notchLayout(
        .{ .x = sx, .y = sy, .w = sw, .h = sh },
        safe_top,
        aux_left_w,
        aux_right_w,
        wing_w,
        card_h,
    ) orelse return 0;
    const rects = [4]Rect{ layout.panel, layout.shape, layout.left_wing, layout.dropdown };
    for (rects, 0..) |r, i| {
        out[i * 4 + 0] = r.x;
        out[i * 4 + 1] = r.y;
        out[i * 4 + 2] = r.w;
        out[i * 4 + 3] = r.h;
    }
    return 1;
}

// --------------------------------------------- wave / equalizer bar math
// The recording pill's waveform is ~10 thick rounded bars that ripple with the
// mic level. All three primitives are pure + unit-tested here; the shim calls
// the `export` wrappers so the Obj-C draw path carries no geometry of its own.

/// Perceptual gain for one RMS sample: speech RMS is small, so lift it with
/// pow(rms*6, 0.7) and clamp to [0,1]. Monotonic in rms; silence → 0. The
/// negative-input guard keeps pow (NaN on a negative base) well-behaved.
pub fn waveGain(rms: f64) f64 {
    const x = @max(rms, 0.0) * 6.0;
    return std.math.clamp(std.math.pow(f64, x, 0.7), 0.0, 1.0);
}

/// Bar height for a normalized level `v` (0..1): linear from `min_h` at silence
/// to `max_h` at full level, with `v` clamped so out-of-range input is safe.
pub fn barHeight(v: f64, min_h: f64, max_h: f64) f64 {
    return min_h + std.math.clamp(v, 0.0, 1.0) * (max_h - min_h);
}

/// Neighbor-smoothed level for bar `i` of `levels[0..n]` — a 1-2-1 kernel
/// (edges clamp to self) that turns independent pole heights into one
/// continuous envelope: the Wispr-style organic wave. Weights sum to 1, so a
/// flat input passes through unchanged and no level ever exceeds the max of
/// its neighborhood.
pub fn smoothedLevel(levels: []const f32, i: usize) f64 {
    if (levels.len == 0) return 0;
    const cur: f64 = levels[i];
    const prev: f64 = if (i > 0) levels[i - 1] else cur;
    const next: f64 = if (i + 1 < levels.len) levels[i + 1] else cur;
    return 0.25 * prev + 0.5 * cur + 0.25 * next;
}

/// Left-edge x of bar `i` of `n` (each `bar_w` wide) laid out centered in
/// [left,right] with a uniform gap — symmetric about the span center, so bar i
/// and bar n-1-i mirror. Assumes n>=1 and pitch (span/n) >= bar_w (both hold
/// for the pill geometry), and never reads past the span.
pub fn barX(left: f64, right: f64, n: usize, bar_w: f64, i: usize) f64 {
    const pitch = (right - left) / @as(f64, @floatFromInt(n));
    return left + (@as(f64, @floatFromInt(i)) + 0.5) * pitch - bar_w / 2.0;
}

export fn shriflow_wave_gain(rms: f32) callconv(.c) f32 {
    return @floatCast(waveGain(rms));
}
export fn shriflow_bar_height(v: f64, min_h: f64, max_h: f64) callconv(.c) f64 {
    return barHeight(v, min_h, max_h);
}
/// Smoothed level for bar `i` over the shim's gBars ring (first `n` slots).
export fn shriflow_bar_level(levels: [*]const f32, n: c_int, i: c_int) callconv(.c) f64 {
    if (n <= 0 or i < 0 or i >= n) return 0;
    return smoothedLevel(levels[0..@intCast(n)], @intCast(i));
}
export fn shriflow_bar_x(left: f64, right: f64, n: c_int, bar_w: f64, i: c_int) callconv(.c) f64 {
    if (n <= 0) return left;
    const nn: usize = @intCast(n);
    const ii: usize = if (i < 0) 0 else @intCast(i);
    return barX(left, right, nn, bar_w, ii);
}

// ------------------------------------------------------------ shim interface

/// Wire state (matches shriflow_hud_apply in panel_shim.m).
const WireState = enum(c_int) { hidden = 0, recording = 1, processing = 2, success = 3, err = 4, card = 5 };

const HudActionCb = *const fn (ctx: ?*anyopaque, action: c_int) callconv(.c) void;

extern fn shriflow_hud_apply(state: c_int, text: [*]const u8, text_len: usize, hint_no_target: c_int) void;
extern fn shriflow_hud_set_level(rms: f32) void;
extern fn shriflow_hud_set_action_cb(cb: HudActionCb, ctx: ?*anyopaque) void;
extern fn shriflow_hud_set_placement(placement: c_int) void;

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

    /// Push the user's placement preference (Settings → Behavior) to the shim.
    /// Applied immediately if the HUD is visible, else at the next show.
    pub fn setPlacement(_: *Panel, p: contracts.HudPlacement) void {
        shriflow_hud_set_placement(switch (p) {
            .auto => 0,
            .notch => 1,
            .bottom => 2,
        });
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

test "waveGain: silence→0, monotonic below the clamp, clamps high + negative" {
    try std.testing.expectEqual(@as(f64, 0), waveGain(0)); // silence
    try std.testing.expect(waveGain(0.02) < waveGain(0.05)); // monotonic (below clamp)
    try std.testing.expect(waveGain(0.05) < waveGain(0.10));
    try std.testing.expectEqual(@as(f64, 1), waveGain(1.0)); // loud input saturates to 1
    try std.testing.expectEqual(@as(f64, 0), waveGain(-0.5)); // negative guarded to 0
    const g = waveGain(0.08);
    try std.testing.expect(g > 0 and g <= 1); // stays in range
}

test "barHeight: endpoints map to min/max, midpoint interpolates, clamps" {
    try std.testing.expectEqual(@as(f64, 6), barHeight(0, 6, 28)); // silence → min
    try std.testing.expectEqual(@as(f64, 28), barHeight(1, 6, 28)); // full → max
    try std.testing.expectEqual(@as(f64, 17), barHeight(0.5, 6, 28)); // linear midpoint
    try std.testing.expectEqual(@as(f64, 6), barHeight(-1, 6, 28)); // clamped low
    try std.testing.expectEqual(@as(f64, 28), barHeight(2, 6, 28)); // clamped high
}

test "hasNotch: requires a positive safe top AND both aux areas" {
    try std.testing.expect(hasNotch(32, 656, 656));
    try std.testing.expect(!hasNotch(0, 656, 656)); // no housing
    try std.testing.expect(!hasNotch(32, 0, 656)); // NotchDrop guard: zero-width aux
    try std.testing.expect(!hasNotch(32, 656, 0));
    try std.testing.expect(!hasNotch(0, 0, 0)); // external display
}

test "notchRect: the de-facto standard formula on a 14-inch MBP" {
    // 1512×982 default scaled resolution, 32pt housing, 656pt aux each side.
    const r = notchRect(.{ .x = 0, .y = 0, .w = 1512, .h = 982 }, 32, 656, 656);
    try std.testing.expectEqual(@as(f64, 656), r.x);
    try std.testing.expectEqual(@as(f64, 950), r.y);
    try std.testing.expectEqual(@as(f64, 200), r.w);
    try std.testing.expectEqual(@as(f64, 32), r.h);
}

test "notchLayout: top-flush panel centered on the notch, dropdown below" {
    const screen = Rect{ .x = 0, .y = 0, .w = 1512, .h = 982 };
    const l = notchLayout(screen, 32, 656, 656, 44, 132).?;
    // Panel: notch + a wing each side, top edge flush with the screen top.
    try std.testing.expectEqual(@as(f64, 200 + 88), l.panel.w);
    try std.testing.expectEqual(@as(f64, 32 + 132), l.panel.h);
    try std.testing.expectEqual(@as(f64, 656 - 44), l.panel.x);
    try std.testing.expectEqual(screen.y + screen.h, l.panel.y + l.panel.h);
    // View-local: shape strip hugs the top, dropdown sits directly below it,
    // both full width; the left wing occupies the shape's left edge.
    try std.testing.expectEqual(@as(f64, 132), l.shape.y);
    try std.testing.expectEqual(l.panel.w, l.shape.w);
    try std.testing.expectEqual(@as(f64, 32), l.shape.h);
    try std.testing.expectEqual(@as(f64, 0), l.dropdown.y);
    try std.testing.expectEqual(l.panel.w, l.dropdown.w);
    try std.testing.expectEqual(l.shape.y, l.dropdown.y + l.dropdown.h);
    try std.testing.expectEqual(@as(f64, 44), l.left_wing.w);
    try std.testing.expectEqual(l.shape.y, l.left_wing.y);
    // No notch → null (bottom fallback).
    try std.testing.expect(notchLayout(screen, 0, 0, 0, 44, 132) == null);
}

test "notchLayout: respects a non-zero screen origin (second display coords)" {
    const screen = Rect{ .x = 1512, .y = -200, .w = 1512, .h = 982 };
    const l = notchLayout(screen, 32, 656, 656, 44, 132).?;
    try std.testing.expectEqual(@as(f64, 1512 + 656 - 44), l.panel.x);
    try std.testing.expectEqual(screen.y + screen.h, l.panel.y + l.panel.h);
}

test "resolveMode: full placement matrix" {
    // bottom → always bottom.
    try std.testing.expectEqual(Mode.bottom, resolveMode(.bottom, true, true));
    try std.testing.expectEqual(Mode.bottom, resolveMode(.bottom, false, false));
    // notch → notch whenever a notched built-in exists, else bottom.
    try std.testing.expectEqual(Mode.notch, resolveMode(.notch, true, true));
    try std.testing.expectEqual(Mode.notch, resolveMode(.notch, false, true)); // frontmost external
    try std.testing.expectEqual(Mode.bottom, resolveMode(.notch, false, false)); // no housing anywhere
    // auto → notch only when dictating INTO the notched screen.
    try std.testing.expectEqual(Mode.notch, resolveMode(.auto, true, true));
    try std.testing.expectEqual(Mode.bottom, resolveMode(.auto, false, true)); // external target keeps bottom
    try std.testing.expectEqual(Mode.bottom, resolveMode(.auto, false, false));
}

test "smoothedLevel: 1-2-1 kernel, edge clamp, flat passthrough" {
    const eps = 1e-9;
    // Flat input is unchanged (weights sum to 1).
    const flat = [_]f32{ 0.5, 0.5, 0.5, 0.5 };
    for (0..flat.len) |i| try std.testing.expect(@abs(smoothedLevel(&flat, i) - 0.5) < eps);
    // A lone spike spreads into its neighbors and loses half its height.
    const spike = [_]f32{ 0, 0, 1, 0, 0 };
    try std.testing.expect(@abs(smoothedLevel(&spike, 2) - 0.5) < eps);
    try std.testing.expect(@abs(smoothedLevel(&spike, 1) - 0.25) < eps);
    try std.testing.expect(@abs(smoothedLevel(&spike, 3) - 0.25) < eps);
    try std.testing.expect(@abs(smoothedLevel(&spike, 0) - 0.0) < eps);
    // Edges clamp to self: a hot first bar keeps 3/4 of its level.
    const edge = [_]f32{ 1, 0 };
    try std.testing.expect(@abs(smoothedLevel(&edge, 0) - 0.75) < eps);
    // Empty input is safe.
    try std.testing.expectEqual(@as(f64, 0), smoothedLevel(&.{}, 0));
}

test "barX: fits the span, uniform gaps, symmetric about the center" {
    const left: f64 = 40;
    const right: f64 = 170;
    const n: usize = 10;
    const bar_w: f64 = 5;
    const eps: f64 = 1e-9;
    // fit: first bar starts at/after left, last bar ends at/before right
    try std.testing.expect(barX(left, right, n, bar_w, 0) >= left - eps);
    try std.testing.expect(barX(left, right, n, bar_w, n - 1) + bar_w <= right + eps);
    // uniform: the gap between consecutive bars is constant
    const g0 = barX(left, right, n, bar_w, 1) - barX(left, right, n, bar_w, 0);
    const g1 = barX(left, right, n, bar_w, 5) - barX(left, right, n, bar_w, 4);
    try std.testing.expect(@abs(g0 - g1) < eps);
    // symmetric: bar i and bar n-1-i mirror about the span center
    const center = (left + right) / 2.0;
    const c_first = barX(left, right, n, bar_w, 0) + bar_w / 2.0;
    const c_last = barX(left, right, n, bar_w, n - 1) + bar_w / 2.0;
    try std.testing.expect(@abs((center - c_first) - (c_last - center)) < eps);
}
