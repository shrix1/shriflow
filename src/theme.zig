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

// --- HUD geometry (redesigned pill: dark 210×48, thick equalizer bars) -----
pub const pill_width: f32 = 210;
pub const pill_height: f32 = 48;
pub const pill_bottom_margin: f32 = 48; // gap above screen bottom
pub const card_width: f32 = 380;
pub const card_min_height: f32 = 120;
// Round ✕ / ✓ chips flanking the wave (32pt circles, 8pt inset from the edges).
pub const chip_diameter: f32 = 32;
pub const chip_pad: f32 = 8;
// Equalizer wave: ~10 thick rounded bars rippling between the chips.
pub const wave_bars: usize = 10;
pub const wave_bar_width: f32 = 5;
pub const wave_min_h: f32 = 6; // idle nub height
pub const wave_max_h: f32 = 28; // full-level height
pub const wave_inner_pad: f32 = 7; // gap between a chip and the wave block

test "hex decode" {
    const std = @import("std");
    const c = Rgba.hex(0xFAF9F6);
    try std.testing.expect(@abs(c.r - 250.0 / 255.0) < 0.001);
    try std.testing.expect(@abs(c.a - 1.0) < 0.001);
    try std.testing.expect(@abs(hud_bg.a - 0.92) < 0.001);
}
