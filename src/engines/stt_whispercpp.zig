//! Local STT via vendored whisper.cpp (P2b).
//!
//! Gated by `-Dlocal-stt` (shriflow_build.local_stt). This file is ALWAYS
//! compiled; the whisper.h `@cImport` and the C-calling engine live in
//! `local_whisper.zig`, imported ONLY when the flag is on — so cloud-only
//! builds link with no whisper/ggml/Metal and no C headers.
//!
//! The pure progressive-transcription machinery (VAD chunk boundaries +
//! chunk-concatenation, `local_vad.zig`) is compiled and unit-tested in BOTH
//! flag states. `engine()`:
//!   - returns null when the flag is off (cloud-only build);
//!   - when on, loads the model context once (kept warm), and exposes batch
//!     (`transcribe`) + progressive streaming (`openStream`) that emit
//!     `contracts.SttEvent`s off-thread through the sink/Bridge.

const std = @import("std");
const contracts = @import("../contracts.zig");
const build_opts = @import("shriflow_build");

/// Pure VAD + progressive segmentation (no whisper dependency) — always built.
pub const vad = @import("local_vad.zig");

pub const enabled = build_opts.local_stt;

/// The whisper-backed implementation, present only when the flag is on. When
/// off, a tiny stand-in whose `engine` returns null keeps this file (and the
/// registry in stt.zig) linking with zero whisper footprint.
const impl = if (enabled)
    @import("local_whisper.zig")
else
    struct {
        pub fn engine(_: std.mem.Allocator) ?contracts.SttEngine {
            return null;
        }
    };

/// Registry entry point (stt.zig routes `.whispercpp` here). Returns null on a
/// cloud-only build so the app links without whisper; otherwise a live engine
/// whose transcription runs off-thread and posts results via the sink.
pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    return impl.engine(gpa);
}

test {
    // Pull the pure VAD/progressive tests into `zig build test` (both flag
    // states), and — under -Dlocal-stt=true — the whisper link + binding tests.
    _ = vad;
    _ = impl;
}

test "local stt gating matches the build flag" {
    try std.testing.expect(@TypeOf(enabled) == bool);
    if (!enabled) {
        try std.testing.expectEqual(@as(?contracts.SttEngine, null), engine(std.testing.allocator));
    }
    _ = contracts;
}
