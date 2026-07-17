//! Dev-only platform debug harness (P1 task 7b).
//! Drives every `contracts.PlatformCmd` through a live `Platform`, draining and
//! logging the resulting Bridge events after each — the manual smoke path for
//! the parts that need a real Mac (event tap, mic, HUD, TCC). Call `run()` from
//! a dev trigger (P3 wires one, or invoke from a debug build). The command list
//! is pure data and comptime-verified to cover the whole PlatformCmd surface,
//! so a new command can never silently escape the harness.
//!
//! Not headless-safe: `hud`/`start_mic` touch AppKit/CoreAudio, so `run()` only
//! makes sense in the running app. The coverage test below runs headlessly.

const std = @import("std");
const contracts = @import("../contracts.zig");
const module = @import("module.zig");

pub const Step = struct {
    name: []const u8,
    cmd: contracts.PlatformCmd,
    /// quit_app terminates the app — exercised for coverage, skipped by run().
    skip_run: bool = false,
};

pub const steps = [_]Step{
    .{ .name = "check_permissions", .cmd = .check_permissions },
    .{ .name = "request_permission microphone", .cmd = .{ .request_permission = .microphone } },
    .{ .name = "open_settings_pane accessibility", .cmd = .{ .open_settings_pane = .accessibility } },
    .{ .name = "set_accessory_mode(true)", .cmd = .{ .set_accessory_mode = true } },
    .{ .name = "set_dictation_binding Fn", .cmd = .{ .set_dictation_binding = .{ .kind = .fn_key } } },
    .{ .name = "set_paste_last_binding ⌥⇧V", .cmd = .{ .set_paste_last_binding = .{ .kind = .chord, .key_code = 9, .opt = true, .shift = true } } },
    .{ .name = "set_hud_placement auto", .cmd = .{ .set_hud_placement = .auto } },
    .{ .name = "play_sound pop", .cmd = .{ .play_sound = .pop } },
    .{ .name = "capture_next_binding", .cmd = .capture_next_binding },
    .{ .name = "capture_cancel", .cmd = .capture_cancel },
    .{ .name = "probe_focus", .cmd = .probe_focus },
    .{ .name = "hud recording", .cmd = .{ .hud = .recording } },
    .{ .name = "start_mic", .cmd = .start_mic },
    .{ .name = "stop_mic", .cmd = .stop_mic },
    .{ .name = "hud processing", .cmd = .{ .hud = .processing } },
    .{ .name = "hud success", .cmd = .{ .hud = .success } },
    .{ .name = "hud error", .cmd = .{ .hud = .{ .err = contracts.Buf(160).init("harness error") } } },
    .{ .name = "inject", .cmd = .{ .inject = .{ .text = "shriflow harness inject", .method = null } } },
    .{ .name = "hud card", .cmd = .{ .hud = .{ .card = .{ .hint_no_target = true } } } },
    .{ .name = "hud hidden", .cmd = .{ .hud = .hidden } },
    .{ .name = "quit_app (skipped)", .cmd = .quit_app, .skip_run = true },
};

/// Drive every command against a live Platform, logging drained events.
pub fn run(platform: *module.Platform) void {
    std.log.info("[platform-harness] exercising {d} commands", .{steps.len});
    var buf: [64]contracts.PlatformEvent = undefined;
    for (steps) |step| {
        if (step.skip_run) {
            std.log.info("[platform-harness] SKIP {s}", .{step.name});
            continue;
        }
        std.log.info("[platform-harness] cmd {s}", .{step.name});
        platform.cmd(step.cmd);
        const n = platform.drain(&buf);
        for (buf[0..n]) |ev| std.log.info("    -> {s}", .{@tagName(ev)});
    }
}

test "harness covers every PlatformCmd variant" {
    const fields = @typeInfo(contracts.PlatformCmd).@"union".fields;
    inline for (fields) |field| {
        var found = false;
        for (steps) |step| {
            if (std.mem.eql(u8, @tagName(std.meta.activeTag(step.cmd)), field.name)) found = true;
        }
        if (!found) {
            std.debug.print("PlatformCmd.{s} is not exercised by the harness\n", .{field.name});
            try std.testing.expect(false);
        }
    }
}
