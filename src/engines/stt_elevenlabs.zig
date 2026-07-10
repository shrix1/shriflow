//! ElevenLabs client — TODO(P2a).
//! Batch: POST https://api.elevenlabs.io/v1/speech-to-text (scribe_v1).
//! Realtime: Scribe v2 Realtime WS. Header: xi-api-key.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const batch_url = "https://api.elevenlabs.io/v1/speech-to-text";

test {
    std.testing.refAllDecls(@This());
    _ = contracts;
}
