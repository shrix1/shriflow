//! OpenAI-compatible batch STT client — TODO(P2a).
//! Covers Groq (https://api.groq.com/openai/v1), OpenAI, Mistral, custom
//! base URLs. multipart/form-data WAV upload via std.http.Client on a worker
//! thread (fx.fetch's 64 KiB request cap can't carry audio — see contracts).
//! Exactly one terminal SttEvent per transcribe call. Includes the WAV
//! encoder (16 kHz mono PCM16) and multipart builder as pub fns P2a tests.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const default_base_urls = std.StaticStringMap([]const u8).initComptime(.{
    .{ "groq", "https://api.groq.com/openai/v1" },
    .{ "openai", "https://api.openai.com/v1" },
    .{ "mistral", "https://api.mistral.ai/v1" },
});

/// Registry entry point (P2a implements). One instance serves groq/openai/
/// mistral/custom — the concrete provider comes from SttOpts each call.
pub fn engine(gpa: std.mem.Allocator, id: contracts.EngineId) ?contracts.SttEngine {
    _ = gpa;
    _ = id; // TODO(P2a)
    return null;
}

/// TODO(P2a): wav header writer + body assembly.
pub fn wavByteSize(sample_count: usize) usize {
    return 44 + sample_count * 2;
}

test "wav size math" {
    try std.testing.expectEqual(@as(usize, 44 + 32000), wavByteSize(contracts.sample_rate_hz));
}
