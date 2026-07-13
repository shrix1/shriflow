//! Local Parakeet TDT transcription via sherpa-onnx's stable C API.
//!
//! Like whisper.cpp, this is entirely optional at compile time. The wrapper
//! keeps cloud-only builds free of the sherpa-onnx/ONNX Runtime object graph;
//! release builds enable it with `-Dparakeet-stt=true` after running
//! `scripts/fetch-sherpa-onnx.sh`.

const std = @import("std");
const contracts = @import("../contracts.zig");
const build_opts = @import("shriflow_build");

pub const enabled = build_opts.parakeet_stt;

const impl = if (enabled)
    @import("local_parakeet.zig")
else
    struct {
        pub fn engine(_: std.mem.Allocator) ?contracts.SttEngine {
            return null;
        }
        pub fn evictIfLoaded(_: []const u8) void {}
    };

pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    return impl.engine(gpa);
}

/// Called off the UI thread after an uninstall so a deleted model cannot stay
/// resident and continue to transcribe from memory.
pub fn evictIfLoaded(model_id: []const u8) void {
    impl.evictIfLoaded(model_id);
}

test "parakeet local stt gating matches the build flag" {
    if (!enabled) {
        try std.testing.expectEqual(@as(?contracts.SttEngine, null), engine(std.testing.allocator));
    }
}
