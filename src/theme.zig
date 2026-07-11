//! Shared design tokens — FROZEN by P0 (P4 may APPEND new tokens; P1 only
//! reads). Dependency-light on purpose (plain constants, no SDK types) so the
//! HUD owner (P1) and the main-UI owner (P4) compile in independent worktrees.
//! Values come from PLAN.md §0 "Surfaces" + the reference screenshots.

/// sRGB 0..1 components with alpha. Convert to whatever the draw path wants.
pub const Rgba = struct {
    r: f32,
    g: f32,
    b: f32,
    a: f32 = 1.0,
    pub fn hex(comptime code: u24) Rgba {
        return .{
            .r = @as(f32, @floatFromInt((code >> 16) & 0xFF)) / 255.0,
            .g = @as(f32, @floatFromInt((code >> 8) & 0xFF)) / 255.0,
            .b = @as(f32, @floatFromInt(code & 0xFF)) / 255.0,
        };
    }
    pub fn withAlpha(self: Rgba, a: f32) Rgba {
        return .{ .r = self.r, .g = self.g, .b = self.b, .a = a };
    }
};

// --- Light "paper" theme (main window / settings / onboarding) ------------
pub const canvas_bg = Rgba.hex(0xFAF9F6); // cream/paper
pub const ink = Rgba.hex(0x1A1A1A); // primary text
pub const muted = Rgba.hex(0x8A8781); // secondary text / captions
pub const surface = Rgba.hex(0xFFFFFF);
pub const surface_subtle = Rgba.hex(0xF1F0EC);
pub const hairline = Rgba.hex(0xE6E4DE);
pub const accent = Rgba.hex(0x1A1A1A); // minimal: near-black accents

// --- Dark HUD (pill + fallback card) --------------------------------------
pub const hud_bg = Rgba.hex(0x161618).withAlpha(0.92);
pub const hud_text = Rgba.hex(0xF5F5F5);
pub const hud_muted = Rgba.hex(0x9A9AA0);
pub const hud_cancel = Rgba.hex(0x44444A); // ✕ chip (subtle gray)
pub const hud_confirm = Rgba.hex(0xFFFFFF); // ✓ chip
pub const hud_wave = Rgba.hex(0xE8E8EC); // waveform bars
pub const hud_error = Rgba.hex(0xE5533D);

// --- Radii / spacing (points) ---------------------------------------------
pub const radius_pill: f32 = 999;
pub const radius_card: f32 = 18;
pub const radius_sm: f32 = 8;
pub const radius_md: f32 = 12;
pub const grid: f32 = 8;

// --- HUD geometry (mini pill: dark 130×28, slim equalizer bars) ------------
// Sized down twice per owner feedback (210×48 → 160×36 → 130×28): the pill
// should whisper, not shout. Everything scales together; same 10-bar ripple.
pub const pill_width: f32 = 80;
pub const pill_height: f32 = 28;
pub const pill_bottom_margin: f32 = 48; // gap above screen bottom
pub const card_width: f32 = 380;
pub const card_min_height: f32 = 120;
// Round ✕ / ✓ chips flanking the wave (18pt circles, 3pt inset from the edges).
pub const chip_diameter: f32 = 18;
pub const chip_pad: f32 = 3;
// Wispr-style wave: dense thin bars, neighbor-smoothed at draw time so the
// ripple reads as one organic wave instead of discrete equalizer poles.
// 10 bars is the densest that fits the 80pt pill (span 30pt, pitch 3 ≥ 2).
pub const wave_bars: usize = 10;
pub const wave_bar_width: f32 = 2;
pub const wave_min_h: f32 = 3; // idle nub height
pub const wave_max_h: f32 = 16; // full-level height
pub const wave_inner_pad: f32 = 4; // gap between a chip and the wave block

// --- Notch HUD (camera-housing overlay) ------------------------------------
// Pure-black wings extending the physical notch left/right; a small equalizer
// ripples in the LEFT wing while recording; the fallback card / error message
// expands as a dropdown BELOW the notch (Dynamic-Island style). Pure black
// (opaque #000) is the point: the physical cutout is black, so exact-match
// pixels read as one seamless housing. Corner radii follow the de-facto
// standard from boring.notch / DynamicNotchKit (top square, bottom rounded).
pub const hud_notch_bg = Rgba.hex(0x000000); // MUST stay opaque true black
pub const notch_wing_w: f32 = 44; // black extension either side of the notch
pub const notch_bottom_radius: f32 = 14; // closed-shape bottom corners (top = 0)
pub const notch_bar_count: usize = 7; // small dense wave in the left wing
pub const notch_bar_w: f32 = 2;
pub const notch_bar_min_h: f32 = 4; // idle nub
pub const notch_bar_max_h: f32 = 16; // full-level
pub const notch_wave_inner_pad: f32 = 8; // wing edge → first/last bar
pub const notch_card_h: f32 = 132; // dropdown extension below the notch
pub const notch_card_radius: f32 = 18; // open-shape bottom corners

test "hex decode" {
    const std = @import("std");
    const c = Rgba.hex(0xFAF9F6);
    try std.testing.expect(@abs(c.r - 250.0 / 255.0) < 0.001);
    try std.testing.expect(@abs(c.a - 1.0) < 0.001);
    try std.testing.expect(@abs(hud_bg.a - 0.92) < 0.001);
}
