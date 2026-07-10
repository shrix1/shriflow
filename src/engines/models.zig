//! Local model registry + downloader — TODO(P2b).
//! HF resumable downloads (Range) + SHA256 verify + progress DownloadEvents;
//! storage ~/Library/Application Support/Shriflow/models/.

const std = @import("std");
const contracts = @import("../contracts.zig");

pub const ModelInfo = struct {
    id: []const u8,
    label: []const u8,
    bytes: u64,
    sha256: []const u8, // P2b fills real digests
    url: []const u8,
};

/// Registry per PLAN.md §1 (P2b verifies sizes/hashes against HF).
pub const registry = [_]ModelInfo{
    .{ .id = "large-v3-turbo-q5_0", .label = "Quality", .bytes = 574 * 1024 * 1024, .sha256 = "", .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin" },
    .{ .id = "small-q5_1", .label = "Balanced", .bytes = 190 * 1024 * 1024, .sha256 = "", .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin" },
    .{ .id = "base.en-q5_1", .label = "Light", .bytes = 60 * 1024 * 1024, .sha256 = "", .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en-q5_1.bin" },
};

pub fn byId(id: []const u8) ?*const ModelInfo {
    for (&registry) |*m| {
        if (std.mem.eql(u8, m.id, id)) return m;
    }
    return null;
}

test "registry lookup" {
    try std.testing.expect(byId("small-q5_1") != null);
    try std.testing.expect(byId("nope") == null);
    _ = contracts;
}
