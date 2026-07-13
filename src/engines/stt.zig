//! STT engine registry — dispatch is FROZEN here so P2a (cloud) and P2b
//! (local) own strictly disjoint files: each engine module implements its own
//! `pub fn engine(gpa) ?contracts.SttEngine` (stub returns null); this file
//! routes an EngineId to the right module and NEITHER phase edits it.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const openai_compat = @import("stt_openai_compat.zig");
pub const whispercpp = @import("stt_whispercpp.zig");
pub const parakeet = @import("stt_parakeet.zig");
pub const models = @import("models.zig");

/// Returns the live engine for `id`, or null if unsupported/not yet built.
/// `gpa` is a long-lived allocator the engine keeps (worker state, contexts).
pub fn engineFor(gpa: std.mem.Allocator, id: contracts.EngineId) ?contracts.SttEngine {
    return switch (id) {
        .groq, .openai, .mistral, .custom_compat => openai_compat.engine(gpa, id),
        .whispercpp => whispercpp.engine(gpa),
        .parakeet => parakeet.engine(gpa),
        .cerebras, .gemini, .vercel_gateway => null, // formatter-only providers
    };
}

test {
    _ = openai_compat;
    _ = whispercpp;
    _ = parakeet;
    _ = models;
}

// NOTE (orchestrator): the P0 stub test asserted every engine returned null.
// Landing the cloud engines (P2a) makes `engineFor(.groq)` non-null, and
// linking whisper.cpp (P2b) makes `engineFor(.whispercpp)` non-null *under
// `-Dlocal-stt`*. The DISPATCH above is untouched (the freeze that keeps
// P2a/P2b file ownership disjoint); only the assertions track reality, gated
// by the same build flag the local engine is.
test "registry dispatches to constructors" {
    // P2a cloud STT is live (allocation-free singleton — no leak here).
    try std.testing.expect(engineFor(std.testing.allocator, .groq) != null);
    // whispercpp (P2b, local) resolves only when compiled with -Dlocal-stt.
    const whisper = engineFor(std.testing.allocator, .whispercpp);
    if (whispercpp.enabled) {
        try std.testing.expect(whisper != null);
    } else {
        try std.testing.expectEqual(@as(?contracts.SttEngine, null), whisper);
    }
    const parakeet_engine = engineFor(std.testing.allocator, .parakeet);
    if (parakeet.enabled) {
        try std.testing.expect(parakeet_engine != null);
    } else {
        try std.testing.expectEqual(@as(?contracts.SttEngine, null), parakeet_engine);
    }
    // Formatter-only providers never resolve as STT engines.
    try std.testing.expectEqual(@as(?contracts.SttEngine, null), engineFor(std.testing.allocator, .cerebras));
}
