//! The one-way channel every platform subsystem uses to reach the Bridge (P1).
//! A `Poster` is a type-erased `contracts.Bridge.post` handle: worker threads
//! (event tap, audio queue, permission completion, panel actions) call
//! `poster.post(ev)` and never touch the Model. `module.zig` binds each
//! subsystem's Poster to its `Bridge.post` at `Platform.start`.

const std = @import("std");
const contracts = @import("../contracts.zig");

/// Zig 0.16 has no blocking thread Mutex outside `Io` (the SDK notes the same),
/// so guard the platform's tiny critical sections — one event copy, a bounded
/// ring drain, a binding snapshot — with a spin lock over `std.atomic.Mutex`.
/// Worst case is microseconds; it never blocks on I/O.
pub const SpinLock = struct {
    inner: std.atomic.Mutex = .unlocked,

    pub fn lock(self: *SpinLock) void {
        while (!self.inner.tryLock()) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.inner.unlock();
    }
};

pub const Poster = struct {
    ctx: *anyopaque = undefined,
    post_fn: *const fn (ctx: *anyopaque, ev: contracts.PlatformEvent) void = noopPost,

    pub fn post(self: Poster, ev: contracts.PlatformEvent) void {
        self.post_fn(self.ctx, ev);
    }
};

/// Default sink: drops events. Subsystems start with this so a Poster that is
/// never bound (e.g. a unit test) is safe to call.
fn noopPost(_: *anyopaque, _: contracts.PlatformEvent) void {}
