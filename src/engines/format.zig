//! Formatter front — TODO(P2a).
//! Skip heuristic + deadline live here (contract: exactly one FormatEvent;
//! ≤ contracts.format_skip_max_words words → .fallback_raw immediately;
//! deadline contracts.format_timeout_ms → .fallback_raw).

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const openai_compat = @import("format_openai_compat.zig");

pub fn wordCount(text: []const u8) usize {
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

pub fn shouldSkip(raw: []const u8) bool {
    return wordCount(raw) <= contracts.format_skip_max_words;
}

test "skip heuristic" {
    try std.testing.expect(shouldSkip("ok"));
    try std.testing.expect(shouldSkip("send  it now"));
    try std.testing.expect(!shouldSkip("please send it right now"));
}
