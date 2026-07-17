//! Platform module facade + Bridge (P1).
//! Owns: CGEventTap hotkeys, AudioUnit mic, AX focus/inject, permissions, HUD
//! panel host, and the cross-thread Bridge ring (contracts.Bridge). Everything
//! the app issues goes through `Platform.cmd`; everything the platform reports
//! goes out through the Bridge as `contracts.PlatformEvent`s and is read by the
//! loop thread via `Platform.drain`.
//!
//! ## Bridge delivery — BOTH paths ship (contracts.zig header)
//! - Fast path: a worker `post()` schedules a coalesced `dispatch_async` onto
//!   the macOS main queue (the AppKit loop thread) that calls the registered
//!   deliver fn, which drains + dispatches. Enabled once P3 calls
//!   `registerDeliver`.
//! - Fallback: the app's repeating `poll_tick` timer arm calls `drain` every
//!   contracts.poll_interval_ms. Always works, even with no deliver registered.
//! Overflow drops the OLDEST audio_level first, then audio_chunk, and NEVER a
//! hotkey/terminal event; every drop is counted (`bridge.drops`).

const std = @import("std");
const contracts = @import("../contracts.zig");
const bus = @import("bus.zig");

pub const hotkeys = @import("hotkeys.zig");
pub const focus = @import("focus.zig");
pub const inject = @import("inject.zig");
pub const mic = @import("mic.zig");
pub const permissions = @import("permissions.zig");
pub const panel = @import("panel.zig");
pub const keychain = @import("keychain.zig");
pub const sound = @import("sound.zig");
/// Dev-only debug harness (exercises every PlatformCmd); see harness.zig.
pub const harness = @import("harness.zig");

extern fn shriflow_shim_version() c_int;
extern fn shriflow_dispatch_async_main(f: *const fn (ctx: ?*anyopaque) callconv(.c) void, ctx: ?*anyopaque) void;
extern fn shriflow_set_activation_policy_accessory() void;
extern fn shriflow_set_activation_policy_regular() void;
extern fn shriflow_quit() void;

/// Compile/link probe for the Obj-C shim (headless-safe).
pub fn shimVersion() i32 {
    return @intCast(shriflow_shim_version());
}

// ------------------------------------------------------------------- Bridge

/// Event priority for overflow eviction: audio_level is the most disposable,
/// audio_chunk next; everything else (hotkey, inject, permission, panel,
/// focus, binding, mic_error) is critical and never evicted to make room.
fn priority(ev: contracts.PlatformEvent) u2 {
    return switch (ev) {
        .audio_level => 0,
        .audio_chunk => 1,
        else => 2,
    };
}

/// Thread-safe cross-thread event ring (contracts.Bridge). `post` is called by
/// worker threads; `drain` runs on the loop thread. Kept in oldest-first order
/// (index 0 = oldest) so eviction and FIFO drain are straightforward.
pub const Bridge = struct {
    const cap = contracts.Bridge.capacity; // 256

    mutex: bus.SpinLock = .{},
    items: [cap]contracts.PlatformEvent = undefined,
    count: usize = 0,
    drops: usize = 0,

    // Fast-path delivery (registered by P3). Coalesced via `scheduled`.
    deliver_fn: ?contracts.Bridge.DeliverFn = null,
    deliver_ctx: ?*anyopaque = null,
    scheduled: std.atomic.Value(bool) = .init(false),

    pub fn setDeliver(self: *Bridge, ctx: *anyopaque, deliver: contracts.Bridge.DeliverFn) void {
        self.mutex.lock();
        self.deliver_ctx = ctx;
        self.deliver_fn = deliver;
        self.mutex.unlock();
    }

    /// Thread-safe enqueue. Never blocks beyond the mutex. On overflow, evicts
    /// per `priority`; if the incoming event cannot displace anything, it is
    /// dropped. Every drop increments `drops`.
    pub fn post(self: *Bridge, ev: contracts.PlatformEvent) void {
        self.mutex.lock();
        if (self.count == cap) {
            if (!self.makeRoomLocked(priority(ev))) {
                self.drops += 1;
                self.mutex.unlock();
                return;
            }
        }
        self.items[self.count] = ev;
        self.count += 1;
        self.mutex.unlock();
        self.wake();
    }

    /// Loop-thread drain: copy up to `out.len` oldest events, shift the rest
    /// down, return the count copied.
    pub fn drain(self: *Bridge, out: []contracts.PlatformEvent) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(self.count, out.len);
        @memcpy(out[0..n], self.items[0..n]);
        if (n < self.count) {
            std.mem.copyForwards(contracts.PlatformEvent, self.items[0 .. self.count - n], self.items[n..self.count]);
        }
        self.count -= n;
        return n;
    }

    /// Free one slot for an incoming event of `incoming_pri`. Prefers evicting
    /// the oldest audio_level, then the oldest audio_chunk; if the ring holds
    /// only critical events, evicts the oldest ONLY when the incoming event is
    /// itself critical (so a hotkey is never lost to an audio flood, and an
    /// audio event never displaces a pending hotkey). Caller holds the mutex.
    fn makeRoomLocked(self: *Bridge, incoming_pri: u2) bool {
        if (self.evictOldestOfPriorityLocked(0)) return true;
        if (self.evictOldestOfPriorityLocked(1)) return true;
        if (incoming_pri >= 2) {
            self.removeAtLocked(0); // all-critical ring, critical incoming
            self.drops += 1;
            return true;
        }
        return false;
    }

    fn evictOldestOfPriorityLocked(self: *Bridge, pri: u2) bool {
        for (self.items[0..self.count], 0..) |ev, i| {
            if (priority(ev) == pri) {
                self.removeAtLocked(i);
                self.drops += 1;
                return true;
            }
        }
        return false;
    }

    fn removeAtLocked(self: *Bridge, i: usize) void {
        std.mem.copyForwards(contracts.PlatformEvent, self.items[i .. self.count - 1], self.items[i + 1 .. self.count]);
        self.count -= 1;
    }

    /// Bridge post erased to a `bus.Poster` for subsystems.
    fn postErased(ctx: *anyopaque, ev: contracts.PlatformEvent) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx));
        self.post(ev);
    }

    fn wake(self: *Bridge) void {
        if (self.deliver_fn == null) return; // fallback poll timer will drain
        if (self.scheduled.swap(true, .acq_rel)) return; // one hop in flight
        shriflow_dispatch_async_main(trampoline, self);
    }

    /// Runs on the main queue (loop thread) — clears the coalescing flag then
    /// calls the deliver fn, which drains and dispatches into `update`.
    fn trampoline(ctx: ?*anyopaque) callconv(.c) void {
        const self: *Bridge = @ptrCast(@alignCast(ctx.?));
        self.scheduled.store(false, .release);
        if (self.deliver_fn) |f| f(self.deliver_ctx.?);
    }
};

// ----------------------------------------------------------------- Platform

pub const Platform = struct {
    bridge: Bridge = .{},
    tap: hotkeys.Tap = .{},
    microphone: mic.Mic = .{},
    hud: panel.Panel = .{},
    injector: inject.Injector = .{},
    perms: permissions.Requester = .{},
    started: bool = false,

    /// Bind subsystems to the Bridge and bring up the event tap + pre-warmed
    /// mic. Idempotent. Runs on the loop thread.
    pub fn start(self: *Platform) void {
        if (self.started) return;
        const p = self.makePoster();
        self.tap.bind(p);
        self.microphone.bind(p);
        self.hud.bind(p);
        self.perms.bind(p);
        self.microphone.prewarm();
        self.tap.start();
        self.started = true;
    }

    pub fn stop(self: *Platform) void {
        self.tap.stop();
        self.microphone.teardown();
        self.hud.apply(.hidden);
        self.started = false;
    }

    /// Enable the Bridge fast path: `deliver(ctx)` is invoked on the main queue
    /// after any worker post (P3 wires it to drain + dispatch). Optional — the
    /// poll-timer fallback works without it.
    pub fn registerDeliver(self: *Platform, ctx: *anyopaque, deliver: contracts.Bridge.DeliverFn) void {
        self.bridge.setDeliver(ctx, deliver);
    }

    fn makePoster(self: *Platform) bus.Poster {
        return .{ .ctx = &self.bridge, .post_fn = Bridge.postErased };
    }

    /// Execute a command from the app/session (loop thread).
    pub fn cmd(self: *Platform, command: contracts.PlatformCmd) void {
        switch (command) {
            .start_mic => self.microphone.start(),
            .stop_mic => self.microphone.stop(),
            .probe_focus => self.bridge.post(.{ .focus = focus.probe() }),
            .inject => |a| self.bridge.post(.{ .inject_done = self.injector.inject(a.text, a.method) }),
            .set_dictation_binding => |b| self.tap.setDictation(b),
            .set_paste_last_binding => |b| self.tap.setPasteLast(b),
            .set_hud_placement => |p| self.hud.setPlacement(p),
            .play_sound => |id| sound.play(id),
            .capture_next_binding => self.tap.captureNext(),
            .capture_cancel => self.tap.captureCancel(),
            .hud => |state| {
                self.hud.apply(state);
                self.tap.setEscArmed(hudVisible(state));
            },
            .check_permissions => self.perms.checkAll(),
            .request_permission => |k| self.perms.request(k),
            .open_settings_pane => |k| permissions.openPane(k),
            .set_accessory_mode => |on| if (on) shriflow_set_activation_policy_accessory() else shriflow_set_activation_policy_regular(),
            .quit_app => shriflow_quit(),
        }
    }

    /// Feed the HUD waveform (called by the session/UI on `.audio_level`).
    pub fn hudLevel(self: *Platform, rms: f32) void {
        self.hud.level(rms);
    }

    /// Loop-thread drain: append pending events into `out`, return count.
    pub fn drain(self: *Platform, out: []contracts.PlatformEvent) usize {
        return self.bridge.drain(out);
    }
};

fn hudVisible(state: contracts.HudState) bool {
    return switch (state) {
        .hidden => false,
        else => true,
    };
}

// Keep the whole platform subtree alive in the exe even before P3 instantiates
// Platform — this makes panel.zig's C-ABI exports (theme + geometry) that the
// Obj-C shim links against emit into the binary.
comptime {
    _ = Platform;
    _ = panel;
    _ = hotkeys;
    _ = mic;
    _ = focus;
    _ = inject;
    _ = permissions;
}

// -------------------------------------------------------------------- tests

test {
    _ = hotkeys;
    _ = focus;
    _ = inject;
    _ = mic;
    _ = permissions;
    _ = panel;
    _ = bus;
    _ = harness;
    _ = @import("mac.zig");
}

test "bridge fifo roundtrip" {
    var b: *Bridge = try std.testing.allocator.create(Bridge);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    b.post(.{ .audio_level = 0.1 });
    b.post(.{ .inject_done = .injected });
    var out: [8]contracts.PlatformEvent = undefined;
    try std.testing.expectEqual(@as(usize, 2), b.drain(&out));
    try std.testing.expectEqual(contracts.PlatformEvent.audio_level, std.meta.activeTag(out[0]));
    try std.testing.expectEqual(contracts.PlatformEvent.inject_done, std.meta.activeTag(out[1]));
    try std.testing.expectEqual(@as(usize, 0), b.drain(&out)); // empty now
}

test "bridge partial drain preserves order" {
    var b: *Bridge = try std.testing.allocator.create(Bridge);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    for (0..5) |i| b.post(.{ .audio_level = @floatFromInt(i) });
    var out: [2]contracts.PlatformEvent = undefined;
    try std.testing.expectEqual(@as(usize, 2), b.drain(&out));
    try std.testing.expectEqual(@as(f32, 0), out[0].audio_level);
    try std.testing.expectEqual(@as(f32, 1), out[1].audio_level);
    try std.testing.expectEqual(@as(usize, 2), b.drain(&out));
    try std.testing.expectEqual(@as(f32, 2), out[0].audio_level);
}

test "bridge overflow drops oldest audio_level, never the hotkey" {
    var b: *Bridge = try std.testing.allocator.create(Bridge);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    // A critical hotkey enqueued first, then fill the ring with audio_level.
    b.post(.{ .hotkey = .{ .action = .down, .at_ms = 1 } });
    for (0..Bridge.cap) |i| b.post(.{ .audio_level = @floatFromInt(i) });
    try std.testing.expect(b.drops > 0);
    // The hotkey must still be present after all the flooding.
    var out: [Bridge.cap]contracts.PlatformEvent = undefined;
    const n = b.drain(&out);
    var saw_hotkey = false;
    for (out[0..n]) |ev| {
        if (std.meta.activeTag(ev) == .hotkey) saw_hotkey = true;
    }
    try std.testing.expect(saw_hotkey);
}

test "bridge: audio_level cannot displace a full ring of critical events" {
    var b: *Bridge = try std.testing.allocator.create(Bridge);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    for (0..Bridge.cap) |_| b.post(.{ .inject_done = .injected });
    b.post(.{ .audio_level = 0.5 }); // must be dropped, ring untouched
    try std.testing.expect(b.drops >= 1);
    var out: [Bridge.cap]contracts.PlatformEvent = undefined;
    const n = b.drain(&out);
    try std.testing.expectEqual(Bridge.cap, n);
    for (out[0..n]) |ev| try std.testing.expectEqual(contracts.PlatformEvent.inject_done, std.meta.activeTag(ev));
}

test "bridge concurrent post/drain stays consistent" {
    var b: *Bridge = try std.testing.allocator.create(Bridge);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    const Poster = struct {
        fn run(bridge: *Bridge) void {
            for (0..2000) |i| bridge.post(.{ .audio_level = @floatFromInt(i % 7) });
        }
    };
    var drained: usize = 0;
    const t1 = try std.Thread.spawn(.{}, Poster.run, .{b});
    const t2 = try std.Thread.spawn(.{}, Poster.run, .{b});
    var out: [64]contracts.PlatformEvent = undefined;
    // Drain concurrently with the producers.
    for (0..3000) |_| drained += b.drain(&out);
    t1.join();
    t2.join();
    while (true) {
        const n = b.drain(&out);
        if (n == 0) break;
        drained += n;
    }
    // Every produced event is either delivered or counted as a drop; nothing
    // is silently lost and the ring never corrupts (count stays in range).
    try std.testing.expectEqual(@as(usize, 4000), drained + b.drops);
    try std.testing.expect(b.count == 0);
}

test "hudVisible: only .hidden is invisible" {
    try std.testing.expect(!hudVisible(.hidden));
    try std.testing.expect(hudVisible(.recording));
    try std.testing.expect(hudVisible(.processing));
    try std.testing.expect(hudVisible(.{ .card = .{ .hint_no_target = true } }));
    try std.testing.expect(hudVisible(.{ .err = contracts.Buf(160).init("x") }));
}
