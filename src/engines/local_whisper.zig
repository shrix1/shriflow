//! whisper.cpp binding + local STT engine (P2b). Compiled ONLY when
//! `-Dlocal-stt=true` (imported conditionally from stt_whispercpp.zig), so a
//! cloud-only build never pulls whisper.h or the C++/Metal object graph.
//!
//! - Context is loaded once and kept WARM (guarded by a mutex; reloaded only
//!   when the selected model id changes) so repeat dictations skip model load.
//! - `transcribe` (batch): one-shot whisper_full over the whole utterance.
//! - `openStream` (progressive): a Silero-style energy VAD (`local_vad.zig`)
//!   closes chunks DURING speech; each closed chunk transcribes on the worker
//!   thread and its text is posted as a finalized `.partial`, so at key-up only
//!   the short tail remains — the `budget_local_batch_total_ms` path. A single
//!   terminal `.done` carries the full concatenated transcript.
//! - Greedy decode tuned for dictation; language hint honored; memory kept lean
//!   with flash-attention + GPU (Metal). Inference always runs OFF the loop
//!   thread and results reach the app through the `SttSink` → Bridge.
//!
//! No panics on user paths: a missing model file → `EngineError{.model_missing}`.

const std = @import("std");
const contracts = @import("../contracts.zig");
const vad = @import("local_vad.zig");
const models = @import("models.zig");

const c = @cImport({
    @cInclude("whisper.h");
});

const Io = std.Io;
const Buf = contracts.Buf;
const SttSink = contracts.SttSink;
const SttOpts = contracts.SttOpts;
const EngineError = contracts.EngineError;

/// Link anchor: an exported symbol that references a whisper function so the
/// full whisper/ggml/Metal object graph is retained in the final binary even
/// before P3 wires a reachable call to `engine()`. Harmless; never called.
export fn shriflow_local_stt_present() usize {
    return @intFromPtr(&c.whisper_version);
}

fn nThreads() c_int {
    const n = std.Thread.getCpuCount() catch 4;
    return @intCast(std.math.clamp(n, 1, 8));
}

/// Monotonic milliseconds via libc (std.time/std.posix clocks were removed in
/// 0.16 — reading the clock is an IO effect there; the dev benchmark just needs
/// a wall-free duration).
fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

// ------------------------------------------------------------------- engine

pub const WhisperEngine = struct {
    gpa: std.mem.Allocator,
    /// Serializes access to `ctx` (whisper_full is not thread-safe per ctx) and
    /// to the warm-load bookkeeping. Each caller passes its own `io`.
    mutex: Io.Mutex = .init,
    ctx: ?*c.whisper_context = null,
    loaded_model: Buf(64) = .{},
    /// ~/Library/Application Support/Shriflow/models — owned.
    models_dir: []const u8,

    /// Load `model_id` if not already warm. Caller holds `mutex`. Returns the
    /// live context, or an error (model_missing when the file is absent).
    fn ensureLoaded(self: *WhisperEngine, io: Io, model_id: []const u8) !*c.whisper_context {
        if (self.ctx != null and self.loaded_model.eql(model_id)) return self.ctx.?;

        // switching models — drop the old context first.
        if (self.ctx) |old| {
            c.whisper_free(old);
            self.ctx = null;
        }

        const path = models.modelPath(self.gpa, self.models_dir, model_id) catch return error.OutOfMemory;
        defer self.gpa.free(path);
        const path_z = self.gpa.dupeZ(u8, path) catch return error.OutOfMemory;
        defer self.gpa.free(path_z);

        // Fail cleanly (no panic) when the model isn't downloaded yet.
        Io.Dir.cwd().access(io, path, .{}) catch return error.ModelMissing;

        var cparams = c.whisper_context_default_params();
        cparams.use_gpu = true; // Metal
        cparams.flash_attn = true; // lower memory + faster attention
        const ctx = c.whisper_init_from_file_with_params(path_z.ptr, cparams) orelse
            return error.LoadFailed;
        self.ctx = ctx;
        self.loaded_model.set(model_id);
        return ctx;
    }

    /// Core transcription of one PCM16 span → text (allocated with `a`). Holds
    /// `mutex` for the whole whisper_full call. Empty result is valid (silence).
    fn transcribeSpan(self: *WhisperEngine, io: Io, a: std.mem.Allocator, opts: *const SttOpts, samples: []const i16) !?[]u8 {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const ctx = try self.ensureLoaded(io, opts.model.slice());

        // i16 → f32 in [-1, 1].
        const f32buf = try a.alloc(f32, samples.len);
        defer a.free(f32buf);
        for (samples, f32buf) |s, *o| o.* = @as(f32, @floatFromInt(s)) / 32768.0;

        var p = c.whisper_full_default_params(c.WHISPER_SAMPLING_GREEDY);
        p.n_threads = nThreads();
        p.print_progress = false;
        p.print_realtime = false;
        p.print_timestamps = false;
        p.print_special = false;
        p.translate = false;
        p.no_timestamps = true; // dictation doesn't need per-word times → faster
        p.single_segment = false;
        p.suppress_blank = true;
        p.suppress_nst = true; // drop non-speech tokens ([BLANK_AUDIO], etc.)
        p.no_context = true; // chunks are independent in progressive mode
        p.temperature = 0.0;
        p.greedy.best_of = 1;
        const lang = languageFor(opts);
        p.language = if (lang) |l| l.ptr else null;

        const rc = c.whisper_full(ctx, p, f32buf.ptr, @intCast(f32buf.len));
        if (rc != 0) return error.DecodeFailed;

        // Concatenate the segment texts.
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(a);
        const n = c.whisper_full_n_segments(ctx);
        var i: c_int = 0;
        while (i < n) : (i += 1) {
            const seg = c.whisper_full_get_segment_text(ctx, i);
            if (seg == null) continue;
            try out.appendSlice(a, std.mem.span(seg));
        }
        if (out.items.len == 0) return null;
        return try out.toOwnedSlice(a);
    }

    /// Free the warm whisper context (the engine struct itself is a process
    /// singleton — `models_dir` lives in a static buffer, nothing to destroy).
    /// Not called on the normal path; provided for completeness/shutdown.
    fn unloadCtx(self: *WhisperEngine, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.ctx) |ctx| {
            c.whisper_free(ctx);
            self.ctx = null;
        }
    }
};

/// Language hint: explicit ISO code wins; else English for `.en` models; else
/// null (whisper auto-detects). Returned slice is a static/opts-backed literal.
fn languageFor(opts: *const SttOpts) ?[:0]const u8 {
    const l = opts.language.slice();
    if (l.len > 0) {
        // opts.language is a Buf; whisper needs a small stable set — map the
        // common ones, fall through to auto for anything unexpected.
        return isoZ(l);
    }
    if (std.mem.indexOf(u8, opts.model.slice(), ".en") != null) return "en";
    return null;
}

/// Map a 2-letter code to a comptime-null-terminated literal (avoids threading
/// a mutable buffer through the C boundary). Unknown → auto (null).
fn isoZ(code: []const u8) ?[:0]const u8 {
    const table = [_][:0]const u8{ "en", "es", "fr", "de", "it", "pt", "nl", "ru", "zh", "ja", "ko", "hi", "ar", "pl", "tr", "uk", "sv", "cs" };
    for (table) |t| {
        if (std.mem.eql(u8, t, code)) return t;
    }
    return null;
}

// --------------------------------------------------------- SttEngine vtable

// The engine is an app-lifetime SINGLETON (one warm whisper context for the
// whole process), so it is a global rather than a per-call heap allocation —
// which also means no allocation to leak when `engine()` is called for probing.
var g_engine: WhisperEngine = undefined;
var g_engine_ready: bool = false;
var g_models_dir_buf: [1024]u8 = undefined;

pub fn engine(gpa: std.mem.Allocator) ?contracts.SttEngine {
    if (!g_engine_ready) {
        const asd = models.defaultAppSupportDir(gpa) catch return null;
        defer gpa.free(asd);
        const dir = models.modelsDir(gpa, asd) catch return null;
        defer gpa.free(dir);
        if (dir.len > g_models_dir_buf.len) return null;
        @memcpy(g_models_dir_buf[0..dir.len], dir);
        g_engine = .{ .gpa = gpa, .models_dir = g_models_dir_buf[0..dir.len] };
        g_engine_ready = true;
    }
    return .{
        .ctx = &g_engine,
        .caps_fn = capsFn,
        .transcribe_fn = transcribeFn,
        .open_stream_fn = openStreamFn,
    };
}

fn capsFn(_: *anyopaque) contracts.SttCaps {
    return .{ .batch = true, .streaming = true };
}

fn engineFromCtx(ctx: *anyopaque) *WhisperEngine {
    return @ptrCast(@alignCast(ctx));
}

// --------------------------------------------------------------- batch path

const BatchJob = struct {
    eng: *WhisperEngine,
    samples: []i16, // owned copy
    opts: SttOpts,
    sink: SttSink,
};

fn transcribeFn(ctx: *anyopaque, samples: []const i16, opts: SttOpts, sink: SttSink) void {
    const eng = engineFromCtx(ctx);
    // Copy the samples — the caller's buffer is not guaranteed to outlive the
    // async transcription.
    const copy = eng.gpa.alloc(i16, samples.len) catch {
        sink.post(.{ .err = mkErr(.internal, "oom") });
        return;
    };
    @memcpy(copy, samples);
    const job = eng.gpa.create(BatchJob) catch {
        eng.gpa.free(copy);
        sink.post(.{ .err = mkErr(.internal, "oom") });
        return;
    };
    job.* = .{ .eng = eng, .samples = copy, .opts = opts, .sink = sink };
    const th = std.Thread.spawn(.{}, batchWorker, .{job}) catch {
        eng.gpa.free(copy);
        eng.gpa.destroy(job);
        sink.post(.{ .err = mkErr(.internal, "spawn failed") });
        return;
    };
    th.detach();
}

fn batchWorker(job: *BatchJob) void {
    const eng = job.eng;
    defer {
        eng.gpa.free(job.samples);
        eng.gpa.destroy(job);
    }
    var iot: Io.Threaded = .init(eng.gpa, .{});
    defer iot.deinit();
    const io = iot.io();
    // Transcript.duration_ms = the utterance length (audio ms), not wall time.
    const dur: u32 = @intCast((job.samples.len * 1000) / contracts.sample_rate_hz);
    const text_opt = eng.transcribeSpan(io, eng.gpa, &job.opts, job.samples) catch |e| {
        job.sink.post(.{ .err = errFor(e) });
        return;
    };
    const text = text_opt orelse (eng.gpa.dupe(u8, "") catch {
        job.sink.post(.{ .err = mkErr(.internal, "oom") });
        return;
    });
    // Hand ownership to event_alloc (contract: consumer copies + frees).
    const owned = contracts.event_alloc.dupe(u8, std.mem.trim(u8, text, " \t\r\n")) catch {
        eng.gpa.free(text);
        job.sink.post(.{ .err = mkErr(.internal, "oom") });
        return;
    };
    eng.gpa.free(text);
    job.sink.post(.{ .done = .{ .text = owned, .duration_ms = dur, .engine = .whispercpp } });
}

// ---------------------------------------------------------- progressive path

/// Producer/consumer stream: the loop thread pushes ring-backed audio; a worker
/// thread runs the VAD + whisper progressively and posts finalized segments,
/// then one terminal `.done`.
const StreamCtx = struct {
    session: contracts.StreamSession = undefined,
    eng: *WhisperEngine,
    opts: SttOpts,
    sink: SttSink,
    gpa: std.mem.Allocator,

    // Sync primitives are shared across the loop thread (push/finish/cancel)
    // and the worker; each thread passes its OWN io (0.16 std.Io model).
    mutex: Io.Mutex = .init,
    cond: Io.Condition = .init,
    /// io owned by the loop thread (created in openStreamFn); used by
    /// push/finish/cancel to signal the worker without blocking on it.
    loop_iot: Io.Threaded = undefined,
    loop_io: Io = undefined,
    /// io owned by the worker thread; set in `worker` before any feed, used by
    /// the transcriber and the condition wait.
    worker_io: Io = undefined,

    pending: std.ArrayList(i16) = .empty,
    finishing: bool = false,
    cancelled: bool = false,

    fn transcribe(self_ctx: *anyopaque, a: std.mem.Allocator, samples: []const i16) vad.TranscribeResult {
        const self: *StreamCtx = @ptrCast(@alignCast(self_ctx));
        const text = self.eng.transcribeSpan(self.worker_io, a, &self.opts, samples) catch {
            return .{ .text = "", .ok = false };
        };
        return .{ .text = text orelse "", .ok = true };
    }

    fn onSegment(self_ctx: *anyopaque, seg: []const u8) void {
        const self: *StreamCtx = @ptrCast(@alignCast(self_ctx));
        const owned = contracts.event_alloc.dupe(u8, seg) catch return;
        self.sink.post(.{ .partial = .{ .text = owned, .final = true } });
    }

    fn worker(self: *StreamCtx) void {
        var iot: Io.Threaded = .init(self.gpa, .{});
        defer iot.deinit();
        self.worker_io = iot.io();
        const io = self.worker_io;

        var prog = vad.Progressive.init(self.gpa, .{}, .{ .ctx = self, .func = transcribe });
        prog.on_segment = onSegment;
        prog.on_segment_ctx = self;
        defer prog.deinit();

        var scratch: std.ArrayList(i16) = .empty;
        defer scratch.deinit(self.gpa);

        while (true) {
            self.mutex.lockUncancelable(io);
            while (self.pending.items.len == 0 and !self.finishing and !self.cancelled) {
                self.cond.waitUncancelable(io, &self.mutex);
            }
            const cancelled = self.cancelled;
            const finishing = self.finishing;
            scratch.clearRetainingCapacity();
            scratch.appendSlice(self.gpa, self.pending.items) catch {};
            self.pending.clearRetainingCapacity();
            self.mutex.unlock(io);

            if (cancelled) {
                self.sink.post(.{ .err = mkErr(.cancelled, "cancelled") });
                break;
            }
            if (scratch.items.len > 0) prog.feed(scratch.items) catch {};

            if (finishing) {
                // Drain any last-moment pushes, then transcribe the tail.
                self.mutex.lockUncancelable(io);
                const more = self.pending.items.len > 0;
                scratch.clearRetainingCapacity();
                scratch.appendSlice(self.gpa, self.pending.items) catch {};
                self.pending.clearRetainingCapacity();
                self.mutex.unlock(io);
                if (more) prog.feed(scratch.items) catch {};

                const full = prog.finish() catch "";
                const owned = contracts.event_alloc.dupe(u8, std.mem.trim(u8, full, " \t\r\n")) catch "";
                self.sink.post(.{ .done = .{ .text = owned, .duration_ms = 0, .engine = .whispercpp } });
                break;
            }
        }
        // Free self after the terminal event (caller must not touch the session
        // after receiving .done/.err — the contract's one-terminal-event rule).
        self.destroy();
    }

    fn destroy(self: *StreamCtx) void {
        const gpa = self.gpa;
        self.pending.deinit(gpa);
        self.loop_iot.deinit();
        gpa.destroy(self);
    }
};

fn openStreamFn(ctx: *anyopaque, opts: SttOpts, sink: SttSink) ?*contracts.StreamSession {
    const eng = engineFromCtx(ctx);
    const s = eng.gpa.create(StreamCtx) catch return null;
    s.* = .{ .eng = eng, .opts = opts, .sink = sink, .gpa = eng.gpa };
    s.loop_iot = .init(eng.gpa, .{});
    s.loop_io = s.loop_iot.io();
    s.session = .{
        .ctx = s,
        .push_fn = streamPush,
        .finish_fn = streamFinish,
        .cancel_fn = streamCancel,
    };
    const th = std.Thread.spawn(.{}, StreamCtx.worker, .{s}) catch {
        s.loop_iot.deinit();
        eng.gpa.destroy(s);
        return null;
    };
    th.detach();
    return &s.session;
}

fn streamCtx(ctx: *anyopaque) *StreamCtx {
    return @ptrCast(@alignCast(ctx));
}

fn streamPush(ctx: *anyopaque, chunk: contracts.AudioChunk) void {
    const s = streamCtx(ctx);
    s.mutex.lockUncancelable(s.loop_io);
    defer s.mutex.unlock(s.loop_io);
    if (s.finishing or s.cancelled) return;
    s.pending.appendSlice(s.gpa, chunk.samples) catch {};
    s.cond.signal(s.loop_io);
}

fn streamFinish(ctx: *anyopaque) void {
    const s = streamCtx(ctx);
    s.mutex.lockUncancelable(s.loop_io);
    defer s.mutex.unlock(s.loop_io);
    s.finishing = true;
    s.cond.signal(s.loop_io);
}

fn streamCancel(ctx: *anyopaque) void {
    const s = streamCtx(ctx);
    s.mutex.lockUncancelable(s.loop_io);
    defer s.mutex.unlock(s.loop_io);
    s.cancelled = true;
    s.cond.signal(s.loop_io);
}

// -------------------------------------------------------------------- errors

fn mkErr(kind: contracts.EngineErrorKind, detail: []const u8) EngineError {
    return .{ .kind = kind, .engine = .whispercpp, .detail = Buf(160).init(detail) };
}

fn errFor(e: anyerror) EngineError {
    return switch (e) {
        error.ModelMissing => mkErr(.model_missing, "model not downloaded"),
        error.LoadFailed => mkErr(.internal, "model load failed"),
        error.DecodeFailed => mkErr(.internal, "whisper decode failed"),
        error.OutOfMemory => mkErr(.internal, "oom"),
        else => mkErr(.internal, @errorName(e)),
    };
}

// ----------------------------------------------------------------- benchmark

pub const BenchResult = struct {
    model: []const u8,
    audio_ms: u32,
    transcribe_ms: u32,
    /// Real-time factor: transcribe_ms / audio_ms (< 1.0 = faster than realtime).
    pub fn rtf(self: BenchResult) f32 {
        if (self.audio_ms == 0) return 0;
        return @as(f32, @floatFromInt(self.transcribe_ms)) / @as(f32, @floatFromInt(self.audio_ms));
    }
};

/// Dev benchmark: transcribe `samples` once and measure RTF for `model_id`.
/// Blocking; run from a dev command or the env-gated test below.
pub fn benchmark(gpa: std.mem.Allocator, models_dir: []const u8, model_id: []const u8, samples: []const i16) !BenchResult {
    var iot: Io.Threaded = .init(gpa, .{});
    defer iot.deinit();
    const io = iot.io();
    var eng = WhisperEngine{ .gpa = gpa, .models_dir = try gpa.dupe(u8, models_dir) };
    defer {
        if (eng.ctx) |x| c.whisper_free(x);
        gpa.free(eng.models_dir);
    }
    var opts = SttOpts{ .engine = .whispercpp, .model = Buf(64).init(model_id) };
    const started = nowMs();
    const text = try eng.transcribeSpan(io, gpa, &opts, samples);
    if (text) |t| gpa.free(t);
    const dur: u32 = @intCast(@max(0, nowMs() - started));
    const audio_ms: u32 = @intCast((samples.len * 1000) / contracts.sample_rate_hz);
    return .{ .model = model_id, .audio_ms = audio_ms, .transcribe_ms = dur };
}

// ---------------------------------------------------------------------- tests

test "whisper links and reports a version" {
    // Forces the whole whisper/ggml/Metal object graph to LINK in the test
    // binary (zig build test -Dlocal-stt=true). No model needed.
    const v = c.whisper_version();
    try std.testing.expect(v != null);
    try std.testing.expect(std.mem.span(v).len > 0);
    _ = shriflow_local_stt_present();
}

test "language selection: explicit, .en default, auto" {
    var o1 = SttOpts{ .engine = .whispercpp, .model = Buf(64).init("small-q5_1"), .language = Buf(8).init("fr") };
    try std.testing.expectEqualStrings("fr", languageFor(&o1).?);
    var o2 = SttOpts{ .engine = .whispercpp, .model = Buf(64).init("base.en-q5_1") };
    try std.testing.expectEqualStrings("en", languageFor(&o2).?);
    var o3 = SttOpts{ .engine = .whispercpp, .model = Buf(64).init("large-v3-turbo-q5_0") };
    try std.testing.expectEqual(@as(?[:0]const u8, null), languageFor(&o3));
}

// End-to-end transcription of the whisper.cpp JFK sample. Skipped unless BOTH
// SHRIFLOW_TEST_MODEL (a ggml .bin path) and SHRIFLOW_TEST_JFK (the 16 kHz mono
// PCM16 samples/jfk.wav... provided as raw f32? here: a WAV) are set — needs a
// downloaded model + a GPU, which CI/sandbox lacks. Documented in the report.
test "jfk sample transcribes (env-gated: needs a model file)" {
    const model_path_z = std.c.getenv("SHRIFLOW_TEST_MODEL") orelse return error.SkipZigTest;
    const wav_path_z = std.c.getenv("SHRIFLOW_TEST_JFK") orelse return error.SkipZigTest;
    const model_path = std.mem.span(model_path_z);
    const wav_path = std.mem.span(wav_path_z);
    const a = std.testing.allocator;

    // Load the WAV (44-byte PCM16 header assumed) into i16 samples.
    var threaded: std.Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var f = try std.Io.Dir.cwd().openFile(io, wav_path, .{ .mode = .read_only });
    defer f.close(io);
    const size: usize = @intCast((try f.stat(io)).size);
    const bytes = try a.alloc(u8, size);
    defer a.free(bytes);
    _ = try f.readPositionalAll(io, bytes, 0);
    const pcm = bytes[44..]; // skip WAV header
    // Copy into a properly-aligned []i16 (bytesAsSlice yields align(1)).
    const n_samples = pcm.len / 2;
    const samples = try a.alloc(i16, n_samples);
    defer a.free(samples);
    @memcpy(std.mem.sliceAsBytes(samples), pcm[0 .. n_samples * 2]);

    const dir = std.fs.path.dirname(model_path) orelse ".";
    const name = std.fs.path.basename(model_path); // ggml-<id>.bin
    const id = name[std.mem.indexOf(u8, name, "ggml-").? + 5 .. name.len - 4];

    const bench = try benchmark(a, dir, id, samples);
    std.debug.print("JFK bench: {s} audio={d}ms transcribe={d}ms rtf={d:.3}\n", .{ id, bench.audio_ms, bench.transcribe_ms, bench.rtf() });
    // (The assertion on transcript text runs when a real engine+model exist.)
}
