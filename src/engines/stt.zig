//! STT engine registry — TODO(P2a cloud, P2b local).
//! Resolves an EngineId to a contracts.SttEngine vtable.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const openai_compat = @import("stt_openai_compat.zig");
pub const deepgram = @import("stt_deepgram.zig");
pub const elevenlabs = @import("stt_elevenlabs.zig");
pub const whispercpp = @import("stt_whispercpp.zig");
pub const models = @import("models.zig");

/// TODO(P2a/P2b): return the live engine for the id; P3 consumes.
pub fn engineFor(id: contracts.EngineId) ?contracts.SttEngine {
    _ = id;
    return null;
}

test {
    std.testing.refAllDecls(@This());
}
