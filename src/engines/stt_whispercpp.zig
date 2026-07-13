//! Local STT via vendored whisper.cpp (P2b).
//!
//! Gated by `-Dlocal-stt` (shriflow_build.local_stt). This file is ALWAYS
//! compiled; the whisper.h `@cImport` and the C-calling engine live in
//! `local_whisper.zig`, imported ONLY when the flag is on — so cloud-only
//! builds link with no whisper/ggml/Metal and no C headers.
//!
//! `engine()`:
//!   - returns null when the flag is off (cloud-only build);
//!   - when on, loads the model context once (kept warm) and exposes batch
//!     transcription (`transcribe`) that emits `contracts.SttEvent`s off-thread
//!     through the sink/Bridge. Batch push-to-talk only — realtime/streaming
//!     (and its VAD) were removed.

const std = @import("std");
const contracts = @import("../contracts.zig");
const build_opts = @import("shriflow_build");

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
        pub fn evictIfLoaded(_: []const u8) void {}
    };

/// Registry entry point (stt.zig routes `.whispercpp` here). Returns null on a
/// cloud-only build so the app links without whisper; otherwise a live engine
/// whose transcription runs off-thread and posts results via the sink.
pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    return impl.engine(gpa);
}

/// Free the warm whisper context if it holds `model_id` — called when the user
/// uninstalls that model, so the RAM goes back too and a deleted model can't keep
/// transcribing. A no-op on a cloud-only build (nothing is ever resident).
/// Blocks on the engine mutex; never call from the UI loop thread.
pub fn evictIfLoaded(model_id: []const u8) void {
    impl.evictIfLoaded(model_id);
}

test {
    // Under -Dlocal-stt=true this pulls in the whisper link + binding tests;
    // with the flag off, `impl` is the null stub.
    _ = impl;
}

test "local stt gating matches the build flag" {
    try std.testing.expect(@TypeOf(enabled) == bool);
    if (!enabled) {
        try std.testing.expectEqual(@as(?contracts.SttEngine, null), engine(std.testing.allocator));
    }
    _ = contracts;
}
