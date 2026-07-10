//! Dictation session state machine — TODO(P3).
//! Wires hotkey → mic → STT → format → inject → history per PLAN.md §0 flow;
//! batch + realtime pipelines; cancellation at every stage; offline fallback;
//! paste-last. Pure transitions here are unit-tested without the runtime.

const std = @import("std");
const contracts = @import("contracts.zig");

pub const platform = @import("platform/module.zig");
pub const stt = @import("engines/stt.zig");
pub const format = @import("engines/format.zig");
pub const settings_store = @import("store/settings.zig");
pub const history = @import("store/history.zig");
pub const keys = @import("store/keys.zig");
pub const telemetry = @import("telemetry.zig");

/// Pure transition table (P3 completes). Illegal transitions return null —
/// callers treat null as "ignore the event", never a crash.
pub fn transition(state: contracts.SessionState, event: enum {
    key_down,
    key_up_or_confirm,
    stt_ok,
    format_done,
    injected,
    no_target,
    cancel,
    fail,
    dismiss,
}) ?contracts.SessionState {
    return switch (state) {
        .idle => switch (event) {
            .key_down => .recording,
            else => null,
        },
        .recording => switch (event) {
            .key_up_or_confirm => .transcribing,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .transcribing => switch (event) {
            .stt_ok => .formatting,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .formatting => switch (event) {
            .format_done => .injecting,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .injecting => switch (event) {
            .injected => .idle,
            .no_target => .card,
            .fail => .err,
            else => null,
        },
        .card => switch (event) {
            .dismiss => .idle,
            .key_down => .recording, // dictating again from the card is legal
            else => null,
        },
        .err => switch (event) {
            .dismiss => .idle,
            .key_down => .recording,
            else => null,
        },
    };
}

// Test aggregator: pull every subsystem's tests into the graph (Zig only
// runs tests in files reached via `_ = @import`). Each phase's tests run
// whenever the session module is tested.
test {
    _ = platform;
    _ = @import("platform/module.zig");
    _ = @import("engines/stt.zig");
    _ = @import("engines/format.zig");
    _ = @import("store/settings.zig");
    _ = @import("store/history.zig");
    _ = @import("store/keys.zig");
    _ = @import("telemetry.zig");
}

test "happy path walks the plan's flow" {
    var s: contracts.SessionState = .idle;
    inline for (.{ .key_down, .key_up_or_confirm, .stt_ok, .format_done, .injected }) |e| {
        s = transition(s, e).?;
    }
    try std.testing.expectEqual(contracts.SessionState.idle, s);
}

test "no target ends in card; card can restart" {
    var s: contracts.SessionState = .injecting;
    s = transition(s, .no_target).?;
    try std.testing.expectEqual(contracts.SessionState.card, s);
    try std.testing.expectEqual(contracts.SessionState.recording, transition(s, .key_down).?);
}

test "cancel is legal at every active stage" {
    inline for (.{ .recording, .transcribing, .formatting }) |st| {
        try std.testing.expectEqual(contracts.SessionState.idle, transition(st, .cancel).?);
    }
}
