//! Deepgram client — TODO(P2a).
//! Streaming: wss://api.deepgram.com/v1/listen (nova-3; flux flag), raw PCM16
//! frames in; interim → Partial{final=false}, speech_final/UtteranceEnd →
//! Partial{final=true}; terminal SttEvent on close. WS client: minimal
//! RFC6455 (client-side, TLS via std.crypto.tls) — document the choice here.
//! Batch: REST POST /v1/listen with audio body.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const streaming_url = "wss://api.deepgram.com/v1/listen";

/// Registry entry point (P2a implements) — batch + streaming (caps.streaming = true).
pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    _ = gpa; // TODO(P2a)
    return null;
}

test {
    std.testing.refAllDecls(@This());
    _ = contracts;
}
