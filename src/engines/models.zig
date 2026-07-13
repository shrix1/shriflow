//! Local model registry + resumable downloader (P2b).
//!
//! Models are ggml quantized whisper weights from Hugging Face
//! (`ggerganov/whisper.cpp`), stored at
//! ~/Library/Application Support/Shriflow/models/ggml-<id>.bin.
//!
//! Download: HTTP GET with a `Range` header so a killed download resumes from
//! the partial `.part` file; the finished file is SHA-256 verified against the
//! registry digest before being atomically renamed into place. Progress and
//! terminal state reach the app as `contracts.DownloadEvent`s posted through a
//! `DownloadSink` (the session forwards them into the Bridge, exactly like
//! `SttEvent`s) — downloads run on a worker thread and never touch the Model.
//!
//! The registry digests + sizes below are the REAL values from the Hugging Face
//! LFS metadata (verified 2026-07 via the HF API); a completed download whose
//! SHA-256 does not match is deleted and reported as an error.

const std = @import("std");
const contracts = @import("../contracts.zig");

const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const ModelInfo = struct {
    /// Registry id == whisper model tag (also `SttOpts.model` for local).
    id: []const u8,
    /// Human tier name shown in Settings.
    label: []const u8,
    /// Exact file size in bytes (HF LFS size).
    bytes: u64,
    /// Lowercase hex SHA-256 (HF LFS oid).
    sha256: []const u8,
    url: []const u8,
    /// Rough resident memory while loaded (weights + Metal/compute buffers),
    /// shown in Settings and used as the per-tier "memory cap" guidance.
    mem_mb: u32,
    /// The downloaded artifact name. Whisper models are one .bin file;
    /// Parakeet is a verified archive which expands to a model directory.
    artifact_name: []const u8,
    install_kind: InstallKind = .file,
};

pub const InstallKind = enum { file, parakeet_archive };

pub const parakeet_id = "parakeet-tdt-0.6b-v2-int8";
pub const parakeet_dir_name = "sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8";

/// Registry per PLAN.md §1. Sizes + digests are the real HF LFS values.
pub const registry = [_]ModelInfo{
    .{
        .id = "large-v3-turbo-q5_0",
        .label = "Quality",
        .bytes = 574_041_195,
        .sha256 = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2",
        .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin",
        .mem_mb = 900,
        .artifact_name = "ggml-large-v3-turbo-q5_0.bin",
    },
    .{
        .id = "small-q5_1",
        .label = "Balanced",
        .bytes = 190_085_487,
        .sha256 = "ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb",
        .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin",
        .mem_mb = 340,
        .artifact_name = "ggml-small-q5_1.bin",
    },
    .{
        .id = "base.en-q5_1",
        .label = "Light",
        .bytes = 59_721_011,
        .sha256 = "4baf70dd0d7c4247ba2b81fafd9c01005ac77c2f9ef064e00dcf195d0e2fdd2f",
        .url = "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-base.en-q5_1.bin",
        .mem_mb = 140,
        .artifact_name = "ggml-base.en-q5_1.bin",
    },
    .{
        .id = parakeet_id,
        .label = "Parakeet · Fast",
        .bytes = 482_468_385,
        .sha256 = "157c157bc51155e03e37d2466522a3a737dd9c72bb25f36eb18912964161e1ad",
        .url = "https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-nemo-parakeet-tdt-0.6b-v2-int8.tar.bz2",
        .mem_mb = 800,
        .artifact_name = "parakeet-tdt-0.6b-v2-int8.tar.bz2",
        .install_kind = .parakeet_archive,
    },
};

pub fn byId(id: []const u8) ?*const ModelInfo {
    for (&registry) |*m| {
        if (std.mem.eql(u8, m.id, id)) return m;
    }
    return null;
}

// -------------------------------------------------------------------- paths

pub const models_subdir = "models";

/// ~/Library/Application Support (macOS). Caller owns the memory.
pub fn defaultAppSupportDir(a: std.mem.Allocator) ![]u8 {
    const home_z = std.c.getenv("HOME") orelse return error.NoHome;
    return std.fs.path.join(a, &.{ std.mem.span(home_z), "Library", "Application Support" });
}

/// <app_support>/Shriflow/models. Caller owns the memory.
pub fn modelsDir(a: std.mem.Allocator, app_support_dir: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ app_support_dir, contracts.app_dir_name, models_subdir });
}

/// The on-disk basename for a model id: ggml-<id>.bin (matches the HF file).
pub fn fileName(a: std.mem.Allocator, id: []const u8) ![]u8 {
    if (byId(id)) |info| return a.dupe(u8, info.artifact_name);
    return std.fmt.allocPrint(a, "ggml-{s}.bin", .{id});
}

pub fn modelPath(a: std.mem.Allocator, models_dir: []const u8, id: []const u8) ![]u8 {
    const name = try fileName(a, id);
    defer a.free(name);
    return std.fs.path.join(a, &.{ models_dir, name });
}

/// The in-progress download path (final path + ".part").
pub fn partPath(a: std.mem.Allocator, models_dir: []const u8, id: []const u8) ![]u8 {
    const name = try fileName(a, id);
    defer a.free(name);
    return std.fmt.allocPrint(a, "{s}/{s}.part", .{ models_dir, name });
}

/// Directory holding Parakeet's encoder, decoder, joiner and tokens files.
/// Caller owns the returned path.
pub fn parakeetDirPath(a: std.mem.Allocator, models_dir: []const u8) ![]u8 {
    return std.fs.path.join(a, &.{ models_dir, parakeet_dir_name });
}

pub fn localEngineForModel(id: []const u8) contracts.EngineId {
    const info = byId(id) orelse return .whispercpp;
    return switch (info.install_kind) {
        .file => .whispercpp,
        .parakeet_archive => .parakeet,
    };
}

// ------------------------------------------------------- pure download math

/// Progress percent, clamped to 0..100 (total==0 → 0).
pub fn progressPct(done: u64, total: u64) u8 {
    if (total == 0) return 0;
    const clamped = @min(done, total);
    return @intCast((clamped * 100) / total);
}

/// Byte offset a resumed download starts from, given the existing `.part` size.
/// A partial equal-or-larger than the target is treated as corrupt → restart 0.
pub fn resumeStart(part_size: u64, total: u64) u64 {
    if (part_size >= total) return 0;
    return part_size;
}

/// HTTP Range header value for a resume from `start`. Caller owns the memory.
pub fn rangeValue(a: std.mem.Allocator, start: u64) ![]u8 {
    return std.fmt.allocPrint(a, "bytes={d}-", .{start});
}

// ------------------------------------------------------------------- sha256

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Case-insensitive hex-digest compare (registry stores lowercase).
pub fn digestMatches(a_hex: []const u8, b_hex: []const u8) bool {
    if (a_hex.len != b_hex.len) return false;
    for (a_hex, b_hex) |x, y| {
        if (std.ascii.toLower(x) != std.ascii.toLower(y)) return false;
    }
    return true;
}

// --------------------------------------------------------------- fs queries

/// True when the final file exists AND its size equals the registry size.
/// (A cheap integrity gate; full SHA verification happens post-download.)
pub fn isInstalled(io: Io, a: std.mem.Allocator, models_dir: []const u8, info: *const ModelInfo) bool {
    if (info.install_kind == .parakeet_archive) return parakeetInstalled(io, a, models_dir);
    const path = modelPath(a, models_dir, info.id) catch return false;
    defer a.free(path);
    const dir = Io.Dir.cwd();
    const st = dir.statFile(io, path, .{}) catch return false;
    return st.size == info.bytes;
}

fn parakeetInstalled(io: Io, a: std.mem.Allocator, models_dir: []const u8) bool {
    const root = parakeetDirPath(a, models_dir) catch return false;
    defer a.free(root);
    const dir = Io.Dir.cwd();
    const required = [_][]const u8{ "encoder.int8.onnx", "decoder.int8.onnx", "joiner.int8.onnx", "tokens.txt" };
    for (required) |name| {
        const path = std.fs.path.join(a, &.{ root, name }) catch return false;
        defer a.free(path);
        const stat = dir.statFile(io, path, .{}) catch return false;
        if (stat.size == 0) return false;
    }
    return true;
}

pub fn deleteModel(io: Io, a: std.mem.Allocator, models_dir: []const u8, id: []const u8) !void {
    const dir = Io.Dir.cwd();
    const info = byId(id);
    if (info != null and info.?.install_kind == .parakeet_archive) {
        const root = try parakeetDirPath(a, models_dir);
        defer a.free(root);
        // deleteTree already reports a missing directory as success — a
        // never-installed Parakeet is not an error to uninstall.
        try dir.deleteTree(io, root);
    }
    const path = try modelPath(a, models_dir, id);
    defer a.free(path);
    dir.deleteFile(io, path) catch |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    };
    // best-effort cleanup of any stale partial.
    const part = try partPath(a, models_dir, id);
    defer a.free(part);
    dir.deleteFile(io, part) catch {};
}

fn extractParakeetArchive(io: Io, a: std.mem.Allocator, archive: []const u8, models_dir: []const u8) !void {
    const result = try std.process.run(a, io, .{
        .argv = &.{ "/usr/bin/tar", "-xjf", archive, "-C", models_dir },
        .stdout_limit = .limited(4096),
        .stderr_limit = .limited(4096),
    });
    defer a.free(result.stdout);
    defer a.free(result.stderr);
    switch (result.term) {
        .exited => |code| if (code == 0) {},
        else => return error.ExtractFailed,
    }
    const info = byId(parakeet_id).?;
    if (!isInstalled(io, a, models_dir, info)) return error.ExtractFailed;
}

/// Stream-hash a file and compare to `expected_hex`. Reads in fixed chunks so
/// even the 574 MB model never lands wholly in memory.
pub fn verifyFile(io: Io, a: std.mem.Allocator, path: []const u8, expected_hex: []const u8) !bool {
    const dir = Io.Dir.cwd();
    var f = try dir.openFile(io, path, .{ .mode = .read_only });
    defer f.close(io);
    const total = (try f.stat(io)).size;
    var h = Sha256.init(.{});
    var buf: [256 * 1024]u8 = undefined;
    var off: u64 = 0;
    while (off < total) {
        const want: usize = @intCast(@min(@as(u64, buf.len), total - off));
        const n = try f.readPositionalAll(io, buf[0..want], off);
        if (n == 0) break;
        h.update(buf[0..n]);
        off += n;
    }
    var digest: [32]u8 = undefined;
    h.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    _ = a;
    return digestMatches(&hex, expected_hex);
}

// ------------------------------------------------------------------ download

/// Sink for `contracts.DownloadEvent`s, mirroring `contracts.SttSink`. The
/// session wires a sink that forwards each event into the Bridge as a
/// `download:` Msg. (contracts.zig defines the event but not a sink type;
/// this is the P2b analogue.)
pub const DownloadSink = struct {
    ctx: *anyopaque,
    post_fn: *const fn (ctx: *anyopaque, ev: contracts.DownloadEvent) void,
    pub fn post(self: DownloadSink, ev: contracts.DownloadEvent) void {
        self.post_fn(self.ctx, ev);
    }
};

/// Cooperative cancellation shared with the download worker.
pub const CancelToken = struct {
    flag: std.atomic.Value(bool) = .init(false),
    pub fn cancel(self: *CancelToken) void {
        self.flag.store(true, .seq_cst);
    }
    pub fn cancelled(self: *const CancelToken) bool {
        return self.flag.load(.seq_cst);
    }
};

fn dlErr(id: []const u8, kind: contracts.EngineErrorKind, detail: []const u8) contracts.DownloadEvent {
    return .{
        .model = contracts.Buf(64).init(id),
        .done = true,
        .err = .{ .kind = kind, .engine = localEngineForModel(id), .detail = contracts.Buf(160).init(detail) },
    };
}

fn dlProgress(id: []const u8, pct: u8) contracts.DownloadEvent {
    return .{ .model = contracts.Buf(64).init(id), .pct = pct, .done = false };
}

/// Download `id` into `models_dir`, resuming any `.part`, verifying SHA-256, and
/// posting progress/terminal `DownloadEvent`s. Blocking — run on a worker
/// thread. Constructs its own blocking IO so callers just spawn a thread.
/// Never panics; every failure path posts a terminal event.
pub fn download(
    a: std.mem.Allocator,
    models_dir: []const u8,
    id: []const u8,
    sink: DownloadSink,
    cancel: *const CancelToken,
) void {
    downloadInner(a, models_dir, id, sink, cancel) catch |e| {
        sink.post(dlErr(id, .internal, @errorName(e)));
    };
}

fn downloadInner(
    a: std.mem.Allocator,
    models_dir: []const u8,
    id: []const u8,
    sink: DownloadSink,
    cancel: *const CancelToken,
) !void {
    const info = byId(id) orelse {
        sink.post(dlErr(id, .bad_request, "unknown model id"));
        return;
    };

    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = Io.Dir.cwd();

    // Already installed and the right size → done immediately.
    if (isInstalled(io, a, models_dir, info)) {
        sink.post(.{ .model = contracts.Buf(64).init(id), .pct = 100, .done = true });
        return;
    }

    try dir.createDirPath(io, models_dir);

    const final_path = try modelPath(a, models_dir, id);
    defer a.free(final_path);
    const part = try partPath(a, models_dir, id);
    defer a.free(part);

    // Resume offset from any existing partial.
    const existing: u64 = blk: {
        const st = dir.statFile(io, part, .{}) catch break :blk 0;
        break :blk st.size;
    };
    const start = resumeStart(existing, info.bytes);

    // HTTP GET with Range; follow HF's redirect to the CDN (Range is preserved
    // across the redirect by std.http's extra_headers).
    var client: std.http.Client = .{ .allocator = a, .io = io };
    defer client.deinit();
    const uri = try std.Uri.parse(info.url);
    const range = try rangeValue(a, start);
    defer a.free(range);

    var req = try client.request(.GET, uri, .{
        .redirect_behavior = @enumFromInt(8),
        .keep_alive = false,
        .extra_headers = &.{.{ .name = "range", .value = range }},
    });
    defer req.deinit();
    try req.sendBodiless();

    var redirect_buf: [16 * 1024]u8 = undefined;
    var response = try req.receiveHead(&redirect_buf);
    const status = @intFromEnum(response.head.status);

    // 206 = partial (Range honored → append at `start`); 200 = full body (Range
    // ignored → restart from 0, truncating the partial). Choose the write offset
    // BEFORE opening the file so we open truncating vs appending correctly.
    const offset: u64 = switch (status) {
        206 => start,
        200 => 0,
        else => {
            const kind: contracts.EngineErrorKind = switch (status) {
                401, 403 => .auth,
                429 => .rate_limited,
                else => if (status >= 500) .server else .bad_request,
            };
            sink.post(dlErr(id, kind, "download HTTP error"));
            return;
        },
    };

    // Write phase — scoped so the file is closed (flushed) before we hash it.
    var written: u64 = offset;
    {
        var out = if (offset == 0)
            try dir.createFile(io, part, .{ .truncate = true })
        else
            try dir.openFile(io, part, .{ .mode = .write_only });
        defer out.close(io);

        var tbuf: [256 * 1024]u8 = undefined;
        const reader = response.reader(&tbuf);
        var buf: [256 * 1024]u8 = undefined;
        var last_pct: u8 = progressPct(written, info.bytes);
        sink.post(dlProgress(id, last_pct));

        while (true) {
            if (cancel.cancelled()) {
                sink.post(dlErr(id, .cancelled, "cancelled")); // .part kept for resume
                return;
            }
            const n = reader.readSliceShort(&buf) catch |e| {
                sink.post(dlErr(id, .network, @errorName(e)));
                return;
            };
            if (n == 0) break;
            try out.writePositionalAll(io, buf[0..n], written);
            written += n;
            const pct = progressPct(written, info.bytes);
            if (pct != last_pct) {
                last_pct = pct;
                sink.post(dlProgress(id, pct));
            }
        }
    }

    // Size gate before the (expensive) hash.
    if (written != info.bytes) {
        sink.post(dlErr(id, .bad_request, "size mismatch after download"));
        return;
    }
    if (!try verifyFile(io, a, part, info.sha256)) {
        dir.deleteFile(io, part) catch {};
        sink.post(dlErr(id, .bad_request, "sha256 mismatch"));
        return;
    }

    try dir.rename(part, dir, final_path, io);
    if (info.install_kind == .parakeet_archive) {
        extractParakeetArchive(io, a, final_path, models_dir) catch |e| {
            sink.post(dlErr(id, .internal, @errorName(e)));
            return;
        };
        dir.deleteFile(io, final_path) catch {};
    }
    sink.post(.{ .model = contracts.Buf(64).init(id), .pct = 100, .done = true });
}

// ---------------------------------------------------------------------- tests

test "registry lookup + real metadata" {
    try std.testing.expect(byId("small-q5_1") != null);
    try std.testing.expect(byId("nope") == null);
    const q = byId("large-v3-turbo-q5_0").?;
    try std.testing.expectEqual(@as(u64, 574_041_195), q.bytes);
    try std.testing.expectEqual(@as(usize, 64), q.sha256.len); // full sha256 hex
    _ = contracts;
}

test "progress pct math" {
    try std.testing.expectEqual(@as(u8, 0), progressPct(0, 100));
    try std.testing.expectEqual(@as(u8, 50), progressPct(50, 100));
    try std.testing.expectEqual(@as(u8, 100), progressPct(100, 100));
    try std.testing.expectEqual(@as(u8, 100), progressPct(200, 100)); // clamp
    try std.testing.expectEqual(@as(u8, 0), progressPct(10, 0)); // no div by zero
    try std.testing.expectEqual(@as(u8, 33), progressPct(1_000, 3_000));
}

test "resume offset math" {
    try std.testing.expectEqual(@as(u64, 0), resumeStart(0, 1000));
    try std.testing.expectEqual(@as(u64, 512), resumeStart(512, 1000));
    try std.testing.expectEqual(@as(u64, 0), resumeStart(1000, 1000)); // full → restart
    try std.testing.expectEqual(@as(u64, 0), resumeStart(2000, 1000)); // oversize → restart
}

test "range header value" {
    const a = std.testing.allocator;
    const r0 = try rangeValue(a, 0);
    defer a.free(r0);
    try std.testing.expectEqualStrings("bytes=0-", r0);
    const r = try rangeValue(a, 4096);
    defer a.free(r);
    try std.testing.expectEqualStrings("bytes=4096-", r);
}

test "sha256 of a known vector + verify helpers" {
    // sha256("abc")
    const hex = sha256Hex("abc");
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &hex,
    );
    try std.testing.expect(digestMatches(&hex, "BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD"));
    try std.testing.expect(!digestMatches(&hex, "deadbeef"));
}

test "path derivation" {
    const a = std.testing.allocator;
    const name = try fileName(a, "small-q5_1");
    defer a.free(name);
    try std.testing.expectEqualStrings("ggml-small-q5_1.bin", name);

    const mp = try modelPath(a, "/models", "base.en-q5_1");
    defer a.free(mp);
    try std.testing.expectEqualStrings("/models/ggml-base.en-q5_1.bin", mp);

    const pp = try partPath(a, "/models", "base.en-q5_1");
    defer a.free(pp);
    try std.testing.expectEqualStrings("/models/ggml-base.en-q5_1.bin.part", pp);
}

test "isInstalled + deleteModel round-trip on a temp dir" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = Io.Dir.cwd();

    const base = "zig-cache-models-test";
    dir.deleteTree(io, base) catch {};
    try dir.createDirPath(io, base);
    defer dir.deleteTree(io, base) catch {};

    const info = ModelInfo{ .id = "tiny-test", .label = "T", .bytes = 5, .sha256 = "", .url = "", .mem_mb = 1, .artifact_name = "tiny-test.bin" };
    try std.testing.expect(!isInstalled(io, a, base, &info));

    // write a right-sized fake file at the expected path.
    const p = try modelPath(a, base, "tiny-test");
    defer a.free(p);
    var f = try dir.createFile(io, p, .{ .truncate = true });
    try f.writeStreamingAll(io, "hello"); // 5 bytes == info.bytes
    f.close(io);

    try std.testing.expect(isInstalled(io, a, base, &info));
    try deleteModel(io, a, base, "tiny-test");
    try std.testing.expect(!isInstalled(io, a, base, &info));
}

test "verifyFile matches SHA over a written file" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = Io.Dir.cwd();

    const base = "zig-cache-verify-test";
    dir.deleteTree(io, base) catch {};
    try dir.createDirPath(io, base);
    defer dir.deleteTree(io, base) catch {};

    const p = try std.fmt.allocPrint(a, "{s}/blob.bin", .{base});
    defer a.free(p);
    var f = try dir.createFile(io, p, .{ .truncate = true });
    try f.writeStreamingAll(io, "abc");
    f.close(io);

    const good = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";
    try std.testing.expect(try verifyFile(io, a, p, good));
    try std.testing.expect(!try verifyFile(io, a, p, "00" ** 32));
}
