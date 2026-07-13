//! Mic capture via AudioUnit HAL (P1).
//! The shim (panel_shim.m) owns the CoreAudio realtime unit and pre-warms it;
//! it delivers 16 kHz mono float32 batches on a background queue to `onFrames`,
//! which converts to i16, fills the STT ring, streams `.audio_chunk`, and
//! emits `.audio_level` at contracts.level_update_hz — all via the Bridge, off
//! the loop thread. The input device is the user's pick (settings.mic_device, a
//! stable CoreAudio UID) when it is still plugged in, else the system default.

const std = @import("std");
const contracts = @import("../contracts.zig");
const native_sdk = @import("native_sdk");
const bus = @import("bus.zig");

const FramesCb = *const fn (ctx: ?*anyopaque, samples: [*]const f32, n: usize, at_ms: u64) callconv(.c) void;

extern fn shriflow_mic_prewarm() c_int;
extern fn shriflow_mic_start(cb: FramesCb, ctx: ?*anyopaque) c_int;
extern fn shriflow_mic_stop() void;
extern fn shriflow_mic_teardown() void;
extern fn shriflow_mic_device_count() c_int;
extern fn shriflow_mic_set_device(uid: [*]const u8, len: usize) c_int;
extern fn shriflow_mic_device_at(idx: c_int, uid: [*]u8, uid_cap: usize, name: [*]u8, name_cap: usize) c_int;
extern fn shriflow_mic_reconcile_device() c_int;

/// One selectable audio input, as CoreAudio reports it. `uid` is what gets
/// persisted — device IDs are reassigned across reboots and re-plugs, UIDs are not.
pub const InputDevice = struct {
    uid: contracts.Buf(128), // must match Settings.mic_device — see the note there
    name: contracts.Buf(128),
};

/// Most inputs we will ever offer. A Mac with more than this many mics is not a
/// case worth growing the Model for.
pub const max_input_devices: usize = 8;

/// Enumerate the input devices currently attached. Cheap CoreAudio property
/// reads on the calling (loop) thread — called when settings open, not per frame.
pub fn listDevices(out: *[max_input_devices]InputDevice) usize {
    if (@import("builtin").is_test) return 0; // no CoreAudio in unit tests
    const total: usize = @intCast(@max(0, shriflow_mic_device_count()));
    var n: usize = 0;
    var i: usize = 0;
    while (i < total and n < out.len) : (i += 1) {
        var uid: [128]u8 = undefined;
        var name: [128]u8 = undefined;
        if (shriflow_mic_device_at(@intCast(i), &uid, uid.len, &name, name.len) != 0) continue;
        out[n] = .{
            .uid = contracts.Buf(128).init(std.mem.sliceTo(&uid, 0)),
            .name = contracts.Buf(128).init(std.mem.sliceTo(&name, 0)),
        };
        n += 1;
    }
    return n;
}

/// Point capture at `uid`; empty follows the system default. Rebuilds the audio
/// unit, so it must not run mid-recording (callers gate on an idle session).
pub fn setDevice(uid: []const u8) void {
    if (@import("builtin").is_test) return;
    _ = shriflow_mic_set_device(uid.ptr, uid.len);
}

/// Pick up a mic that was plugged in (or a system-default change) since the unit was
/// built. Call from the loop thread while IDLE — it can rebuild the audio unit, and
/// that must never land on the key-down path (a HAL re-open is ~16 ms of a 50 ms
/// record-start budget). A no-op — one atomic load — unless CoreAudio told us the
/// device world actually changed.
pub fn reconcileDevice() void {
    if (@import("builtin").is_test) return;
    _ = shriflow_mic_reconcile_device();
}

/// Samples per RMS level update (16000 / 30 ≈ 533).
pub const samples_per_level: usize = contracts.sample_rate_hz / contracts.level_update_hz;
/// Samples per streamed audio chunk (~100 ms at 16 kHz).
pub const chunk_samples: usize = contracts.sample_rate_hz / 10;
/// Rotating chunk buffers so an emitted slice stays valid until the loop drains
/// it (contract: "ring-backed; copy in the update arm"). 8 × 100 ms = 800 ms.
const chunk_pool_len: usize = 8;

// ---------------------------------------------------------- pure DSP (tested)

/// Convert a normalized f32 sample to i16 with clamping (no wrap on overshoot).
pub fn f32ToI16(x: f32) i16 {
    const scaled = x * 32767.0;
    if (scaled >= 32767.0) return 32767;
    if (scaled <= -32768.0) return -32768;
    return @intFromFloat(scaled);
}

/// Sliding RMS meter: push samples; returns a 0..1 level once each
/// `samples_per_level` window fills, else null.
pub const LevelMeter = struct {
    acc: f64 = 0,
    n: usize = 0,

    pub fn push(self: *LevelMeter, s: i16) ?f32 {
        const f: f64 = @as(f64, @floatFromInt(s)) / 32768.0;
        self.acc += f * f;
        self.n += 1;
        if (self.n >= samples_per_level) {
            const level: f32 = @floatCast(@sqrt(self.acc / @as(f64, @floatFromInt(self.n))));
            self.acc = 0;
            self.n = 0;
            return level;
        }
        return null;
    }
};

/// SPSC ring for PCM frames (STT consumer pops; P3 wires it) — pure logic.
pub const Ring = struct {
    pub const cap = contracts.sample_rate_hz * 60; // 60 s of audio
    buf: [cap]i16 = @splat(0),
    write: usize = 0,
    read: usize = 0,

    pub fn push(self: *Ring, samples: []const i16) usize {
        var n: usize = 0;
        for (samples) |s| {
            const next = (self.write + 1) % cap;
            if (next == self.read) break; // full — drop tail, count it
            self.buf[self.write] = s;
            self.write = next;
            n += 1;
        }
        return n;
    }

    pub fn pop(self: *Ring, out: []i16) usize {
        var n: usize = 0;
        while (n < out.len and self.read != self.write) : (n += 1) {
            out[n] = self.buf[self.read];
            self.read = (self.read + 1) % cap;
        }
        return n;
    }
};

pub fn rms(samples: []const i16) f32 {
    if (samples.len == 0) return 0;
    var acc: f64 = 0;
    for (samples) |s| {
        const f: f64 = @as(f64, @floatFromInt(s)) / 32768.0;
        acc += f * f;
    }
    return @floatCast(@sqrt(acc / @as(f64, @floatFromInt(samples.len))));
}

// ------------------------------------------------------------- mic lifecycle

pub const Mic = struct {
    poster: bus.Poster = .{},
    ring: Ring = .{},
    meter: LevelMeter = .{},

    // Chunk staging: fill `staging`, flush to a pooled buffer, emit its slice.
    staging: [chunk_samples]i16 = undefined,
    staged: usize = 0,
    pool: [chunk_pool_len][chunk_samples]i16 = undefined,
    pool_idx: usize = 0,

    running: std.atomic.Value(bool) = .init(false),

    pub fn bind(self: *Mic, poster: bus.Poster) void {
        self.poster = poster;
    }

    /// Pre-warm at launch so `start` on key-down meets budget_record_start_ms.
    pub fn prewarm(_: *Mic) void {
        _ = shriflow_mic_prewarm();
    }

    pub fn start(self: *Mic) void {
        if (self.running.swap(true, .acq_rel)) return;
        self.meter = .{};
        self.staged = 0;
        if (shriflow_mic_start(onFrames, self) != 0) {
            // Never fail silently: without this the HUD shows "recording", the start
            // blip plays, and not one sample is captured — the dictation just ends
            // with nothing and no explanation.
            self.running.store(false, .release);
            self.poster.post(.{ .mic_error = contracts.Buf(160).init("Microphone unavailable — check the input device in Settings") });
        }
    }

    pub fn stop(self: *Mic) void {
        if (!self.running.swap(false, .acq_rel)) return;
        shriflow_mic_stop();
    }

    pub fn teardown(_: *Mic) void {
        shriflow_mic_teardown();
    }

    /// Called on the shim's mic drain queue (NOT the loop, NOT realtime).
    fn onFrames(ctx: ?*anyopaque, samples: [*]const f32, n: usize, at_ms: u64) callconv(.c) void {
        _ = at_ms; // shim passes 0; stamp locally
        const self: *Mic = @ptrCast(@alignCast(ctx.?));
        const now = native_sdk.monotonicMs();
        var i: usize = 0;
        while (i < n) : (i += 1) {
            const s = f32ToI16(samples[i]);
            _ = self.ring.push(&.{s});
            if (self.meter.push(s)) |level| {
                self.poster.post(.{ .audio_level = level });
            }
            self.staging[self.staged] = s;
            self.staged += 1;
            if (self.staged == chunk_samples) self.flushChunk(now);
        }
    }

    fn flushChunk(self: *Mic, now: u64) void {
        const dst = &self.pool[self.pool_idx];
        @memcpy(dst[0..self.staged], self.staging[0..self.staged]);
        self.poster.post(.{ .audio_chunk = .{ .samples = dst[0..self.staged], .at_ms = now } });
        self.pool_idx = (self.pool_idx + 1) % chunk_pool_len;
        self.staged = 0;
    }
};

// -------------------------------------------------------------------- tests

test "f32ToI16 clamps without wrapping" {
    try std.testing.expectEqual(@as(i16, 0), f32ToI16(0));
    try std.testing.expectEqual(@as(i16, 32767), f32ToI16(1.0));
    try std.testing.expectEqual(@as(i16, 32767), f32ToI16(2.0)); // overshoot clamps
    try std.testing.expectEqual(@as(i16, -32768), f32ToI16(-1.5));
    try std.testing.expect(f32ToI16(0.5) > 16000 and f32ToI16(0.5) < 16600);
}

test "LevelMeter emits once per window and resets" {
    var m = LevelMeter{};
    var emitted: ?f32 = null;
    var i: usize = 0;
    while (i < samples_per_level) : (i += 1) {
        if (m.push(32767)) |v| emitted = v;
    }
    try std.testing.expect(emitted != null);
    try std.testing.expect(emitted.? > 0.9); // full-scale ≈ 1.0
    try std.testing.expectEqual(@as(usize, 0), m.n); // reset for next window
    // No premature emit before the window fills again.
    try std.testing.expectEqual(@as(?f32, null), m.push(0));
}

test "ring roundtrip" {
    var ring: *Ring = try std.testing.allocator.create(Ring);
    defer std.testing.allocator.destroy(ring);
    ring.* = .{};
    const in = [_]i16{ 1, 2, 3, 4 };
    try std.testing.expectEqual(@as(usize, 4), ring.push(&in));
    var out: [8]i16 = undefined;
    try std.testing.expectEqual(@as(usize, 4), ring.pop(&out));
    try std.testing.expectEqualSlices(i16, &in, out[0..4]);
}

test "rms bounds" {
    const silent = [_]i16{ 0, 0, 0 };
    try std.testing.expectEqual(@as(f32, 0), rms(&silent));
    const loud = [_]i16{ 32767, -32768, 32767 };
    try std.testing.expect(rms(&loud) > 0.9);
}
