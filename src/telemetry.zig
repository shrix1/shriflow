//! Latency telemetry (P2c). Thin span helpers over contracts.SessionSpans
//! using native_sdk.monotonicMs() as the clock, plus a per-session rollup and
//! a debug-overlay line. The session (P3) opens/closes spans as it moves
//! through record → stt_upload → stt → format → inject; the rollup lands on
//! the HistoryRecord and feeds the debug HUD.

const std = @import("std");
const contracts = @import("contracts.zig");

const Stage = contracts.Stage;
const SessionSpans = contracts.SessionSpans;

pub fn startSpan(spans: *SessionSpans, stage: Stage, now_mono_ms: u64) void {
    spans.get(stage).start_ms = now_mono_ms;
}

pub fn endSpan(spans: *SessionSpans, stage: Stage, now_mono_ms: u64) void {
    spans.get(stage).end_ms = now_mono_ms;
}

/// Whole-session wall time (the `.total` span), the number the budgets gate.
pub fn totalMs(spans: *SessionSpans) u64 {
    return spans.get(.total).dur();
}

pub fn withinBudget(spans: *SessionSpans, budget_ms: u32) bool {
    return totalMs(spans) <= budget_ms;
}

/// The budget for a path, so the debug overlay can flag regressions.
pub fn budgetFor(local: bool) u32 {
    return if (local) contracts.budget_local_batch_total_ms else contracts.budget_cloud_batch_total_ms;
}

/// One-line rollup for the debug overlay / logs, e.g.
/// "rec=120 up=180 stt=430 fmt=280 inj=60 total=1070/900 OVER".
/// Caller owns nothing — writes into `buf` and returns the slice.
pub fn overlayLine(buf: []u8, spans: *SessionSpans, local: bool) []const u8 {
    const budget = budgetFor(local);
    const total = totalMs(spans);
    return std.fmt.bufPrint(buf, "rec={d} up={d} stt={d} fmt={d} inj={d} total={d}/{d} {s}", .{
        spans.get(.record).dur(),
        spans.get(.stt_upload).dur(),
        spans.get(.stt).dur(),
        spans.get(.format).dur(),
        spans.get(.inject).dur(),
        total,
        budget,
        if (total <= budget) "ok" else "OVER",
    }) catch "telemetry: format error";
}

// -------------------------------------------------------------------- tests

test "span rollup and budget gate" {
    var s = SessionSpans{};
    startSpan(&s, .total, 1000);
    endSpan(&s, .total, 1850);
    try std.testing.expectEqual(@as(u64, 850), totalMs(&s));
    try std.testing.expect(withinBudget(&s, contracts.budget_cloud_batch_total_ms));
    try std.testing.expect(!withinBudget(&s, 800));
}

test "budget selection by engine locality" {
    try std.testing.expectEqual(contracts.budget_cloud_batch_total_ms, budgetFor(false));
    try std.testing.expectEqual(contracts.budget_local_batch_total_ms, budgetFor(true));
}

test "overlay line flags over-budget" {
    var s = SessionSpans{};
    startSpan(&s, .record, 0);
    endSpan(&s, .record, 120);
    startSpan(&s, .stt, 150);
    endSpan(&s, .stt, 580);
    startSpan(&s, .total, 0);
    endSpan(&s, .total, 1070);
    var buf: [128]u8 = undefined;
    const line = overlayLine(&buf, &s, false);
    try std.testing.expect(std.mem.indexOf(u8, line, "rec=120") != null);
    try std.testing.expect(std.mem.indexOf(u8, line, "stt=430") != null);
    try std.testing.expect(std.mem.endsWith(u8, line, "OVER"));
}
