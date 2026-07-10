//! History store + stats — TODO(P2c).
//! Append-only JSONL at ~/Library/Application Support/Shriflow/history.jsonl;
//! records are contracts.HistoryRecord; derived contracts.Stats (total words,
//! avg WPM = words / speech minutes, day streak); retention toggle +
//! clear-all; feeds paste-last and the main-window list.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn wordsIn(text: []const u8) u32 {
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

test "word count" {
    try std.testing.expectEqual(@as(u32, 3), wordsIn("fix the bug"));
    _ = contracts;
}
