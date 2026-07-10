//! Text injection router (P1).
//! Re-probes focus immediately before injecting, then routes to one of three
//! methods:
//!   ① paste_restore (default): save pasteboard → write text + ConcealedType →
//!      synthetic ⌘V → restore old contents after ~300 ms.
//!   ② type_unicode: CGEventKeyboardSetUnicodeString in ~20-char chunks
//!      (terminals / paste-hostile apps; per-app override map in focus.zig).
//!   ③ ax_insert: AXSelectedText set on the focused element.
//! Guards: secure field → .secure_field, nothing editable / AX failure →
//! .no_target (caller shows the fallback card; the text is already on the
//! clipboard). `paste_last` replays the last successfully injected text.

const std = @import("std");
const contracts = @import("../contracts.zig");
const focus = @import("focus.zig");

const restore_delay_ms: f64 = 300;

extern fn shriflow_pb_save() void;
extern fn shriflow_pb_write_text_concealed(text: [*]const u8, len: usize) void;
extern fn shriflow_send_cmd_v() void;
extern fn shriflow_pb_restore_after_ms(ms: f64) void;
extern fn shriflow_type_unicode(text: [*]const u8, len: usize) void;

// ---------------------------------------------------- pure routing (tested)

/// If focus makes injection impossible, the terminal outcome to report;
/// otherwise null (proceed to inject).
pub fn guard(info: contracts.FocusInfo) ?contracts.InjectOutcome {
    if (!info.ax_ok) return .no_target;
    if (info.secure) return .secure_field;
    if (!info.editable) return .no_target;
    return null;
}

/// Method precedence: an explicit request wins, else the per-app preference
/// (e.g. terminals → type_unicode), else paste-restore.
pub fn chooseMethod(requested: ?contracts.InjectMethod, app_pref: ?contracts.InjectMethod) contracts.InjectMethod {
    return requested orelse app_pref orelse .paste_restore;
}

// ----------------------------------------------------------------- injector

pub const Injector = struct {
    last: [4096]u8 = undefined,
    last_len: usize = 0,

    /// Re-probe, guard, route, remember. Runs on the loop thread.
    pub fn inject(self: *Injector, text: []const u8, method: ?contracts.InjectMethod) contracts.InjectOutcome {
        const info = focus.probe();
        if (guard(info)) |outcome| return outcome;

        const app_pref = focus.preferredMethod(info.app_bundle_id.slice());
        const chosen = chooseMethod(method, app_pref);
        perform(text, chosen);
        self.remember(text);
        return .injected;
    }

    /// `paste_last` command: replay the last injected transcript.
    pub fn pasteLast(self: *Injector) contracts.InjectOutcome {
        if (self.last_len == 0) return .no_target;
        return self.inject(self.last[0..self.last_len], null);
    }

    fn remember(self: *Injector, text: []const u8) void {
        const n = @min(text.len, self.last.len);
        @memcpy(self.last[0..n], text[0..n]);
        self.last_len = n;
    }
};

fn perform(text: []const u8, method: contracts.InjectMethod) void {
    switch (method) {
        .paste_restore => {
            shriflow_pb_save();
            shriflow_pb_write_text_concealed(text.ptr, text.len);
            shriflow_send_cmd_v();
            shriflow_pb_restore_after_ms(restore_delay_ms);
        },
        .type_unicode => shriflow_type_unicode(text.ptr, text.len),
        .ax_insert => {
            // Fall back to typing if the AX view rejects the set.
            if (!focus.insertViaAX(text)) shriflow_type_unicode(text.ptr, text.len);
        },
    }
}

// -------------------------------------------------------------------- tests

test "guard: secure field is refused before any injection" {
    try std.testing.expectEqual(contracts.InjectOutcome.secure_field, guard(.{ .ax_ok = true, .editable = true, .secure = true }).?);
}

test "guard: no focus / not editable → no_target" {
    try std.testing.expectEqual(contracts.InjectOutcome.no_target, guard(.{ .ax_ok = false }).?);
    try std.testing.expectEqual(contracts.InjectOutcome.no_target, guard(.{ .ax_ok = true, .editable = false }).?);
}

test "guard: editable non-secure field proceeds" {
    try std.testing.expectEqual(@as(?contracts.InjectOutcome, null), guard(.{ .ax_ok = true, .editable = true, .secure = false }));
}

test "chooseMethod precedence" {
    // explicit request wins over app preference
    try std.testing.expectEqual(contracts.InjectMethod.ax_insert, chooseMethod(.ax_insert, .type_unicode));
    // app preference used when no explicit request
    try std.testing.expectEqual(contracts.InjectMethod.type_unicode, chooseMethod(null, .type_unicode));
    // default is paste-restore
    try std.testing.expectEqual(contracts.InjectMethod.paste_restore, chooseMethod(null, null));
}

test "pasteLast with nothing remembered → no_target" {
    var inj = Injector{};
    try std.testing.expectEqual(contracts.InjectOutcome.no_target, inj.pasteLast());
}

test "remember stores the last injected text (bounded)" {
    var inj = Injector{};
    inj.remember("hello world");
    try std.testing.expectEqualStrings("hello world", inj.last[0..inj.last_len]);
}
