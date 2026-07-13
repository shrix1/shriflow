//! Formatter front — TODO(P2a).
//! Skip heuristic + deadline live here (contract: exactly one FormatEvent;
//! ≤ contracts.format_skip_max_words words → .fallback_raw immediately;
//! deadline contracts.format_timeout_ms → .fallback_raw).

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const openai_compat = @import("format_openai_compat.zig");

/// Returns the formatter for `id` (all providers are OpenAI-compatible chat).
/// null only for ids that can't format (STT-only engines). P2a implements.
pub fn formatterFor(gpa: std.mem.Allocator, id: contracts.EngineId) ?contracts.Formatter {
    return switch (id) {
        .vercel_gateway, .groq, .cerebras, .gemini, .openai, .mistral, .custom_compat => openai_compat.formatter(gpa, id),
        .whispercpp, .parakeet => null,
    };
}

pub fn wordCount(text: []const u8) usize {
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

pub fn shouldSkip(raw: []const u8) bool {
    return wordCount(raw) <= contracts.format_skip_max_words;
}

test {
    _ = openai_compat;
    _ = @import("net_fixture.zig"); // dev latency harness + test-key dispatcher
}

test "skip heuristic" {
    try std.testing.expect(shouldSkip("ok"));
    try std.testing.expect(shouldSkip("send  it now"));
    try std.testing.expect(!shouldSkip("please send it right now"));
}
