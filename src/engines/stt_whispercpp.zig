//! Local STT via vendored whisper.cpp — TODO(P2b).
//! Gated by `-Dlocal-stt` (shriflow_build.local_stt). Context loaded once and
//! kept warm; Silero VAD chunker; PROGRESSIVE mode: transcribe VAD-closed
//! chunks during speech, only the tail at finish; greedy decode tuned for
//! dictation; memory cap by model tier.

const std = @import("std");
const contracts = @import("../contracts.zig");
const build_opts = @import("shriflow_build");

pub const enabled = build_opts.local_stt;

test "local stt build flag is wired" {
    // P0 builds with -Dlocal-stt=false; P2b flips the default and links C.
    try std.testing.expect(@TypeOf(enabled) == bool);
    _ = contracts;
}
