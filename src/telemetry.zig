//! Latency telemetry — TODO(P2c).
//! Span helpers over contracts.SessionSpans using native_sdk.monotonicMs();
//! per-session rollup lands on the HistoryRecord; debug overlay data feed.

const std = @import("std");
const contracts = @import("contracts.zig");

pub fn startSpan(spans: *contracts.SessionSpans, stage: contracts.Stage, now_mono_ms: u64) void {
    spans.get(stage).start_ms = now_mono_ms;
}

pub fn endSpan(spans: *contracts.SessionSpans, stage: contracts.Stage, now_mono_ms: u64) void {
    spans.get(stage).end_ms = now_mono_ms;
}

pub fn withinBudget(spans: *contracts.SessionSpans, budget_ms: u32) bool {
    return spans.get(.total).dur() <= budget_ms;
}

test "span rollup" {
    var s = contracts.SessionSpans{};
    startSpan(&s, .total, 1000);
    endSpan(&s, .total, 1850);
    try std.testing.expect(withinBudget(&s, contracts.budget_cloud_batch_total_ms));
    try std.testing.expect(!withinBudget(&s, 800));
}
