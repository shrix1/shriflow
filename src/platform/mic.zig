//! Mic capture via AudioUnit HAL — TODO(P1).
//! Pre-warmed engine (instant start on key-down); 16 kHz mono i16 ring;
//! RMS levels @ contracts.level_update_hz; device hot-swap on default-device
//! change; chunks → Bridge as .audio_chunk.

const std = @import("std");
const contracts = @import("../contracts.zig");

/// SPSC ring for PCM frames (audio thread writes, loop drains) —
/// pure logic, unit-testable now.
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
