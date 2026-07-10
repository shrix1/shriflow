//! WAV encoder — canonical 16 kHz mono PCM16 (RIFF/WAVE). P2a helper.
//!
//! Cloud batch STT providers (Groq/OpenAI/Mistral/ElevenLabs) accept `wav`, so
//! we wrap the mic ring's `i16` samples in a minimal little-endian PCM WAV. The
//! size is exact and known up front (`byteSize`), so the multipart builder sizes
//! its sink once and streams the header + samples straight in — no second copy.
//!
//! Pure + allocation-light: `writeTo` streams into any `std.Io.Writer`; `encode`
//! allocates one exact buffer. No disk I/O — audio never touches the filesystem.

const std = @import("std");
const contracts = @import("../contracts.zig");

/// Canonical 44-byte PCM WAV header (RIFF + fmt + data chunk headers).
pub const header_bytes: usize = 44;

/// Bytes a mono PCM16 WAV occupies for `sample_count` samples.
pub fn byteSize(sample_count: usize) usize {
    return header_bytes + sample_count * 2;
}

/// Stream a canonical mono PCM16 WAV for `samples` at `sample_rate` into `w`.
/// The caller sizes the sink to `byteSize(samples.len)`.
pub fn writeTo(w: *std.Io.Writer, samples: []const i16, sample_rate: u32) std.Io.Writer.Error!void {
    const data_size: u32 = @intCast(samples.len * 2);
    const byte_rate: u32 = sample_rate * 2; // mono * 16-bit = 2 bytes/frame

    // RIFF chunk descriptor
    try w.writeAll("RIFF");
    try w.writeInt(u32, 36 + data_size, .little); // file size minus the 8-byte RIFF header
    try w.writeAll("WAVE");

    // fmt sub-chunk (PCM)
    try w.writeAll("fmt ");
    try w.writeInt(u32, 16, .little); // PCM fmt chunk body size
    try w.writeInt(u16, 1, .little); // audio format = PCM (uncompressed)
    try w.writeInt(u16, 1, .little); // channels = mono
    try w.writeInt(u32, sample_rate, .little);
    try w.writeInt(u32, byte_rate, .little);
    try w.writeInt(u16, 2, .little); // block align (bytes per frame)
    try w.writeInt(u16, 16, .little); // bits per sample

    // data sub-chunk
    try w.writeAll("data");
    try w.writeInt(u32, data_size, .little);
    for (samples) |s| try w.writeInt(i16, s, .little);
}

/// Allocate an exact WAV buffer for `samples`. Caller frees.
pub fn encode(alloc: std.mem.Allocator, samples: []const i16, sample_rate: u32) ![]u8 {
    const buf = try alloc.alloc(u8, byteSize(samples.len));
    errdefer alloc.free(buf);
    var w = std.Io.Writer.fixed(buf);
    // The buffer is sized exactly, so writes can never overflow.
    writeTo(&w, samples, sample_rate) catch unreachable;
    return buf;
}

// -------------------------------------------------------------------- tests

test "byteSize matches header + PCM payload" {
    try std.testing.expectEqual(@as(usize, 44), byteSize(0));
    try std.testing.expectEqual(@as(usize, 44 + 32000), byteSize(contracts.sample_rate_hz));
}

test "encode writes a canonical little-endian PCM16 header" {
    const samples = [_]i16{ 0, 1, -1, 32767, -32768 };
    const buf = try encode(std.testing.allocator, &samples, contracts.sample_rate_hz);
    defer std.testing.allocator.free(buf);

    try std.testing.expectEqual(byteSize(samples.len), buf.len);
    try std.testing.expectEqualStrings("RIFF", buf[0..4]);
    try std.testing.expectEqualStrings("WAVE", buf[8..12]);
    try std.testing.expectEqualStrings("fmt ", buf[12..16]);
    try std.testing.expectEqualStrings("data", buf[36..40]);

    // fmt fields
    try std.testing.expectEqual(@as(u32, 16), std.mem.readInt(u32, buf[16..20], .little));
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, buf[20..22], .little)); // PCM
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, buf[22..24], .little)); // mono
    try std.testing.expectEqual(@as(u32, 16_000), std.mem.readInt(u32, buf[24..28], .little));
    try std.testing.expectEqual(@as(u32, 32_000), std.mem.readInt(u32, buf[28..32], .little)); // byte rate
    try std.testing.expectEqual(@as(u16, 2), std.mem.readInt(u16, buf[32..34], .little)); // block align
    try std.testing.expectEqual(@as(u16, 16), std.mem.readInt(u16, buf[34..36], .little)); // bits

    // chunk sizes
    try std.testing.expectEqual(@as(u32, 36 + samples.len * 2), std.mem.readInt(u32, buf[4..8], .little));
    try std.testing.expectEqual(@as(u32, samples.len * 2), std.mem.readInt(u32, buf[40..44], .little));

    // samples, little-endian
    try std.testing.expectEqual(@as(i16, 0), std.mem.readInt(i16, buf[44..46], .little));
    try std.testing.expectEqual(@as(i16, 1), std.mem.readInt(i16, buf[46..48], .little));
    try std.testing.expectEqual(@as(i16, -1), std.mem.readInt(i16, buf[48..50], .little));
    try std.testing.expectEqual(@as(i16, 32767), std.mem.readInt(i16, buf[50..52], .little));
    try std.testing.expectEqual(@as(i16, -32768), std.mem.readInt(i16, buf[52..54], .little));
}

test "encode empty clip is a bare header" {
    const buf = try encode(std.testing.allocator, &.{}, contracts.sample_rate_hz);
    defer std.testing.allocator.free(buf);
    try std.testing.expectEqual(@as(usize, 44), buf.len);
    try std.testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, buf[40..44], .little));
}
