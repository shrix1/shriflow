//! STT engine registry — dispatch is FROZEN here so P2a (cloud) and P2b
//! (local) own strictly disjoint files: each engine module implements its own
//! `pub fn engine(gpa) ?contracts.SttEngine` (stub returns null); this file
//! routes an EngineId to the right module and NEITHER phase edits it.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const openai_compat = @import("stt_openai_compat.zig");
pub const deepgram = @import("stt_deepgram.zig");
pub const elevenlabs = @import("stt_elevenlabs.zig");
pub const whispercpp = @import("stt_whispercpp.zig");
pub const models = @import("models.zig");

/// Returns the live engine for `id`, or null if unsupported/not yet built.
/// `gpa` is a long-lived allocator the engine keeps (worker state, contexts).
pub fn engineFor(gpa: std.mem.Allocator, id: contracts.EngineId) ?contracts.SttEngine {
    return switch (id) {
        .groq, .openai, .mistral, .custom_compat => openai_compat.engine(gpa, id),
        .deepgram => deepgram.engine(gpa),
        .elevenlabs => elevenlabs.engine(gpa),
        .whispercpp => whispercpp.engine(gpa),
        .cerebras, .gemini => null, // formatter-only providers
    };
}

test {
    _ = openai_compat;
    _ = deepgram;
    _ = elevenlabs;
    _ = whispercpp;
    _ = models;
}

test "registry dispatches without crashing (stubs return null)" {
    try std.testing.expectEqual(@as(?contracts.SttEngine, null), engineFor(std.testing.allocator, .groq));
    try std.testing.expectEqual(@as(?contracts.SttEngine, null), engineFor(std.testing.allocator, .whispercpp));
    try std.testing.expectEqual(@as(?contracts.SttEngine, null), engineFor(std.testing.allocator, .cerebras));
}
