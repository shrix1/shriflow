//! History store + derived stats (P2c). One dictation = one JSONL line at
//! ~/Library/Application Support/Shriflow/history.jsonl. Append-only; the app
//! reads/writes the file via the SDK effects channel (fx.readFile/writeFile)
//! and this module owns the pure serialize / parse / aggregate logic.
//!
//! Stats shown on the main window (PLAN.md §0): total words, average WPM
//! (words ÷ speech-minutes), and current day streak.

const std = @import("std");
const contracts = @import("../contracts.zig");

const HistoryRecord = contracts.HistoryRecord;
const Stats = contracts.Stats;

pub const history_file = "history.jsonl";

pub fn wordsIn(text: []const u8) u32 {
    var it = std.mem.tokenizeAny(u8, text, " \t\n\r");
    var n: u32 = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// Local day index for a wall-clock ms timestamp (UTC-based; the UI groups by
/// this and the streak counts consecutive values).
pub fn epochDay(ts_ms: i64) i64 {
    return @divFloor(ts_ms, std.time.ms_per_day);
}

// ------------------------------------------------------------- serialize

const SpanDto = struct { stage: []const u8, ms: u64 };

const RecordDto = struct {
    ts_ms: i64,
    duration_ms: u32,
    words: u32,
    engine: []const u8,
    outcome: []const u8,
    app_bundle_id: []const u8,
    text: []const u8,
    raw_text: []const u8,
    spans: [6]SpanDto,
};

fn toDto(r: *const HistoryRecord) RecordDto {
    var spans: [6]SpanDto = undefined;
    for (r.spans.spans, 0..) |sp, i| spans[i] = .{ .stage = @tagName(sp.stage), .ms = sp.dur() };
    return .{
        .ts_ms = r.ts_ms,
        .duration_ms = r.duration_ms,
        .words = r.words,
        .engine = @tagName(r.engine),
        .outcome = @tagName(r.outcome),
        .app_bundle_id = r.app_bundle_id.slice(),
        .text = r.text,
        .raw_text = r.raw_text,
        .spans = spans,
    };
}

/// One JSONL line (no trailing newline). Caller owns the slice and appends \n.
pub fn recordToJson(alloc: std.mem.Allocator, r: *const HistoryRecord) ![]u8 {
    return std.json.Stringify.valueAlloc(alloc, toDto(r), .{});
}

// ------------------------------------------------------------- parse

/// Numeric-only view of a record — all stats need. Cheap, no allocation.
pub const Row = struct { ts_ms: i64, duration_ms: u32, words: u32 };

fn getObj(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn intField(o: std.json.ObjectMap, name: []const u8) ?i64 {
    return switch (o.get(name) orelse return null) {
        .integer => |i| i,
        else => null,
    };
}

/// Parse one JSONL line's numeric fields; null on malformed lines (skip them).
pub fn parseRow(alloc: std.mem.Allocator, line: []const u8) ?Row {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch return null;
    defer parsed.deinit();
    const o = getObj(parsed.value) orelse return null;
    const ts = intField(o, "ts_ms") orelse return null;
    return .{
        .ts_ms = ts,
        .duration_ms = std.math.cast(u32, intField(o, "duration_ms") orelse 0) orelse 0,
        .words = std.math.cast(u32, intField(o, "words") orelse 0) orelse 0,
    };
}

/// Absolute history path under the app support dir. Caller owns the memory.
pub fn historyPath(alloc: std.mem.Allocator, app_support_dir: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ app_support_dir, contracts.app_dir_name, history_file });
}

fn strField(o: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch (o.get(name) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

/// Display-ready view of one JSONL line: the numeric Row plus the text fields
/// the visible history list needs, copied into fixed bufs (returned by value,
/// no lifetime ties to the parser). Full text stays in the line; the display
/// copy is capped at 1024 bytes.
pub const Entry = struct {
    row: Row,
    engine: contracts.EngineId = .groq,
    outcome: contracts.InjectOutcome = .injected,
    app_bundle_id: contracts.Buf(128) = .{},
    text: contracts.Buf(2048) = .{},
};

/// Parse one JSONL line into a display Entry; null on malformed/blank lines
/// (a torn final line after a crash is skipped, not fatal).
pub fn parseEntry(alloc: std.mem.Allocator, line: []const u8) ?Entry {
    const trimmed = std.mem.trim(u8, line, " \t\r\n");
    if (trimmed.len == 0) return null;
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, trimmed, .{}) catch return null;
    defer parsed.deinit();
    const o = getObj(parsed.value) orelse return null;
    const ts = intField(o, "ts_ms") orelse return null;
    var e = Entry{ .row = .{
        .ts_ms = ts,
        .duration_ms = std.math.cast(u32, intField(o, "duration_ms") orelse 0) orelse 0,
        .words = std.math.cast(u32, intField(o, "words") orelse 0) orelse 0,
    } };
    if (strField(o, "engine")) |s| {
        if (std.meta.stringToEnum(contracts.EngineId, s)) |eng| e.engine = eng;
    }
    if (strField(o, "outcome")) |s| {
        if (std.meta.stringToEnum(contracts.InjectOutcome, s)) |oc| e.outcome = oc;
    }
    if (strField(o, "app_bundle_id")) |s| e.app_bundle_id = contracts.Buf(128).init(s);
    if (strField(o, "text")) |s| e.text = contracts.Buf(2048).init(s);
    return e;
}

// ------------------------------------------------------------- stats

/// Streaming accumulator over rows — fold the whole JSONL file through it in
/// one pass, then `finalize`. Distinct days are tracked in a bounded ring so
/// memory stays flat over unbounded history (a streak beyond the window is
/// clamped, which no real user hits).
pub const StatsBuilder = struct {
    total_words: u64 = 0,
    total_ms: u64 = 0,
    max_day: i64 = std.math.minInt(i64),
    day_present: [max_tracked_days]bool = @splat(false),
    have_any: bool = false,

    // ~5 years; a streak longer than this clamps (and is celebrated elsewhere).
    const max_tracked_days = 2048;

    pub fn add(self: *StatsBuilder, row: Row) void {
        self.total_words += row.words;
        self.total_ms += row.duration_ms;
        const day = epochDay(row.ts_ms);
        self.have_any = true;
        if (day > self.max_day) self.max_day = day;
    }

    /// Second-pass day marking (called after max_day is known) — or use
    /// `addWithDays` when you can afford one pass with a known upper bound.
    pub fn markDay(self: *StatsBuilder, day: i64) void {
        const back = self.max_day - day;
        if (back >= 0 and back < max_tracked_days) self.day_present[@intCast(back)] = true;
    }

    pub fn finalize(self: *const StatsBuilder) Stats {
        var wpm: u32 = 0;
        if (self.total_ms > 0) {
            const minutes = @as(f64, @floatFromInt(self.total_ms)) / 60_000.0;
            wpm = @intFromFloat(@round(@as(f64, @floatFromInt(self.total_words)) / minutes));
        }
        var streak: u32 = 0;
        if (self.have_any) {
            while (streak < max_tracked_days and self.day_present[streak]) : (streak += 1) {}
        }
        return .{ .total_words = self.total_words, .avg_wpm = wpm, .day_streak = streak };
    }
};

/// Convenience: compute stats from rows already in memory (two passes over the
/// slice — fine for the loaded-history case; huge files use StatsBuilder while
/// streaming). `max_day` is derived from the rows themselves.
pub fn computeStats(rows: []const Row) Stats {
    var b = StatsBuilder{};
    for (rows) |r| b.add(r);
    for (rows) |r| b.markDay(epochDay(r.ts_ms));
    return b.finalize();
}

// -------------------------------------------------------------------- tests

fn mkRow(ts_ms: i64, dur: u32, words: u32) Row {
    return .{ .ts_ms = ts_ms, .duration_ms = dur, .words = words };
}

test "word count" {
    try std.testing.expectEqual(@as(u32, 3), wordsIn("fix the bug"));
    try std.testing.expectEqual(@as(u32, 0), wordsIn("   \n "));
}

test "record json roundtrips through parseRow" {
    const a = std.testing.allocator;
    var r = HistoryRecord{ .ts_ms = 1_700_000_000_000, .duration_ms = 4200, .words = 12, .engine = .groq, .text = "hello world" };
    r.app_bundle_id = contracts.Buf(128).init("com.google.Chrome");
    r.spans.get(.stt).start_ms = 100;
    r.spans.get(.stt).end_ms = 550;

    const line = try recordToJson(a, &r);
    defer a.free(line);
    try std.testing.expect(std.mem.indexOf(u8, line, "\"words\":12") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "com.google.Chrome") != null);

    const parsed = parseRow(a, line).?;
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), parsed.ts_ms);
    try std.testing.expectEqual(@as(u32, 12), parsed.words);
    try std.testing.expectEqual(@as(u32, 4200), parsed.duration_ms);
}

test "record json roundtrips through parseEntry with text and app" {
    const a = std.testing.allocator;
    var r = HistoryRecord{ .ts_ms = 1_700_000_000_000, .duration_ms = 4200, .words = 12, .engine = .whispercpp, .text = "ship the notch overlay" };
    r.app_bundle_id = contracts.Buf(128).init("com.apple.TextEdit");

    const line = try recordToJson(a, &r);
    defer a.free(line);

    const e = parseEntry(a, line).?;
    try std.testing.expectEqual(@as(i64, 1_700_000_000_000), e.row.ts_ms);
    try std.testing.expectEqual(@as(u32, 12), e.row.words);
    try std.testing.expectEqual(contracts.EngineId.whispercpp, e.engine);
    try std.testing.expectEqualStrings("ship the notch overlay", e.text.slice());
    try std.testing.expectEqualStrings("com.apple.TextEdit", e.app_bundle_id.slice());

    // Malformed / torn lines are skipped, never fatal.
    try std.testing.expect(parseEntry(a, "{\"ts_ms\":17000000,\"tex") == null);
    try std.testing.expect(parseEntry(a, "   \n") == null);
}

test "history path join under the app support dir" {
    const a = std.testing.allocator;
    const p = try historyPath(a, "/Users/x/Library/Application Support");
    defer a.free(p);
    try std.testing.expect(std.mem.endsWith(u8, p, "Shriflow/history.jsonl"));
}

test "parseRow skips malformed / blank lines" {
    const a = std.testing.allocator;
    try std.testing.expect(parseRow(a, "") == null);
    try std.testing.expect(parseRow(a, "   \n") == null);
    try std.testing.expect(parseRow(a, "{oops") == null);
    try std.testing.expect(parseRow(a, "{\"no_ts\":1}") == null);
}

test "wpm and total words" {
    const day = std.time.ms_per_day;
    // 300 words over 120_000 ms = 2 min => 150 wpm.
    const rows = [_]Row{ mkRow(day * 100, 60_000, 150), mkRow(day * 100 + 1000, 60_000, 150) };
    const s = computeStats(&rows);
    try std.testing.expectEqual(@as(u64, 300), s.total_words);
    try std.testing.expectEqual(@as(u32, 150), s.avg_wpm);
}

test "day streak counts consecutive days ending at the most recent" {
    const D = std.time.ms_per_day;
    // Activity on days 100, 99, 98, then a gap, then 95 — streak = 3.
    const rows = [_]Row{
        mkRow(D * 100, 1000, 5),
        mkRow(D * 99, 1000, 5),
        mkRow(D * 98, 1000, 5),
        mkRow(D * 95, 1000, 5),
        mkRow(D * 98 + 5, 1000, 5), // same day again — dedup, doesn't extend
    };
    try std.testing.expectEqual(@as(u32, 3), computeStats(&rows).day_streak);
}

test "empty history is all zeros" {
    const s = computeStats(&.{});
    try std.testing.expectEqual(@as(u64, 0), s.total_words);
    try std.testing.expectEqual(@as(u32, 0), s.avg_wpm);
    try std.testing.expectEqual(@as(u32, 0), s.day_streak);
}
