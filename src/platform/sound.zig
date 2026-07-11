//! Subtle sound feedback (P1). Plays short macOS system sounds (the
//! /System/Library/Sounds set) at low volume for dictation start/stop —
//! zero shipped assets, instantly familiar. The SoundId → sound-name table
//! lives in the shim (`shriflow_play_sound`); the theme → (start, stop)
//! pairing lives in ui.zig with the other option tables.

const contracts = @import("../contracts.zig");

extern fn shriflow_play_sound(id: c_int, volume: f64) void;

/// How loud feedback plays (0..1). Deliberately quiet — the user asked for
/// subtle; system sounds at full volume read as alerts, not feedback.
pub const feedback_volume: f64 = 0.3;

/// Fire-and-forget; must run on the main thread (Platform.cmd's home).
pub fn play(id: contracts.SoundId) void {
    shriflow_play_sound(@intFromEnum(id), feedback_volume);
}
