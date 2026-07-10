//! ElevenLabs client — TODO(P2a).
//! Batch: POST https://api.elevenlabs.io/v1/speech-to-text (scribe_v1).
//! Realtime: Scribe v2 Realtime WS. Header: xi-api-key.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const batch_url = "https://api.elevenlabs.io/v1/speech-to-text";

/// Registry entry point (P2a implements) — batch + Scribe v2 realtime WS.
pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    _ = gpa; // TODO(P2a)
    return null;
}

test {
    std.testing.refAllDecls(@This());
    _ = contracts;
}
