//! Energy-based voice-activity chunker for PROGRESSIVE local transcription
//! (P2b). It watches a 16 kHz i16 mono stream and reports where a chunk can be
//! CLOSED — an endpoint: enough speech followed by enough trailing silence —
//! so whisper.cpp can transcribe the closed span WHILE the user keeps talking.
//! At key-up only the short tail since the last cut remains, which is what
//! keeps local batch under `contracts.budget_local_batch_total_ms`.
//!
//! Why energy and not whisper's built-in Silero VAD here: Silero (`whisper_vad_*`)
//! needs a separate downloaded ggml model and answers "is THIS window speech",
//! whereas the progressive loop needs a cheap, allocation-free, streaming
//! ENDPOINT detector to decide *when to cut*. This chunker is that detector:
//! deterministic, model-free, and fully unit-testable. (Silero as a smarter
//! endpoint model is a documented future upgrade — see stt_whispercpp.zig.)
//!
//! All timing is frame-quantized: the stream is consumed in fixed frames
//! (`frame_ms`), and every reported cut index is a whole number of frames from
//! the stream start. Leftover samples that do not fill a frame stay uncut and
//! land in the tail — so slicing `[prev_cut, cut)` over the caller's sample
//! buffer never drops or duplicates a sample.

const std = @import("std");

pub const Config = struct {
    sample_rate: u32 = 16_000,
    /// Analysis frame length. 20 ms @ 16 kHz = 320 samples.
    frame_ms: u32 = 20,
    /// Absolute RMS floor (i16 scale, 0..32767): a frame quieter than this is
    /// silence regardless of the adaptive floor. Tuned for typical mic input.
    abs_speech_rms: f32 = 350.0,
    /// A frame counts as speech if its RMS also exceeds noise_floor × this.
    noise_mult: f32 = 2.5,
    /// Speech accumulated in a chunk before it is eligible to close — debounces
    /// coughs/clicks so a stray loud frame never emits a chunk.
    min_speech_ms: u32 = 200,
    /// Trailing silence that closes a chunk (the endpoint gap).
    hang_silence_ms: u32 = 480,
    /// A chunk shorter than this never closes on silence — avoids a spray of
    /// tiny transcribe calls between words.
    min_chunk_ms: u32 = 1_200,
    /// Hard cap: force a cut once a chunk reaches this length even mid-speech,
    /// bounding both memory and the worst-case tail at finish. whisper's window
    /// is 30 s; stay well under so a forced cut is still a clean encode.
    max_chunk_ms: u32 = 15_000,

    pub fn frameLen(self: Config) usize {
        return (self.sample_rate * self.frame_ms) / 1000;
    }
    pub fn msToSamples(self: Config, ms: u32) usize {
        return (self.sample_rate * ms) / 1000;
    }
};

/// Streaming endpoint detector. Feed samples with `push`; it appends absolute
/// sample indices where a chunk should close to `out_cuts`. Indices are
/// strictly increasing and frame-aligned. `flush`/`tailStart` handle the end.
pub const Chunker = struct {
    cfg: Config,
    frame_len: usize,
    hang_frames: u32,
    min_speech_frames: u32,
    min_chunk_frames: u32,
    max_chunk_frames: u32,

    // completed-frame sample counter — the unit of all reported indices.
    frames_done: usize = 0,
    last_cut: usize = 0,

    // partial-frame accumulation across pushes.
    part_sumsq: u64 = 0,
    part_fill: usize = 0,

    // per-chunk running state (frames since last_cut).
    chunk_frames: u32 = 0,
    speech_frames: u32 = 0,
    trailing_silence: u32 = 0,
    had_speech: bool = false,

    // adaptive noise floor (RMS), tracked fast-down / slow-up.
    noise_floor: f32 = 1_000.0,

    pub fn init(cfg: Config) Chunker {
        return .{
            .cfg = cfg,
            .frame_len = cfg.frameLen(),
            .hang_frames = @max(1, cfg.hang_silence_ms / cfg.frame_ms),
            .min_speech_frames = @max(1, cfg.min_speech_ms / cfg.frame_ms),
            .min_chunk_frames = @max(1, cfg.min_chunk_ms / cfg.frame_ms),
            .max_chunk_frames = @max(1, cfg.max_chunk_ms / cfg.frame_ms),
        };
    }

    /// Absolute sample index (frame-aligned) where the current open chunk began.
    pub fn tailStart(self: *const Chunker) usize {
        return self.last_cut;
    }

    /// Feed samples; append any chunk-close indices discovered. The allocator
    /// only grows `out_cuts` (typically 0–1 entries per call).
    pub fn push(
        self: *Chunker,
        samples: []const i16,
        out_cuts: *std.ArrayList(usize),
        a: std.mem.Allocator,
    ) !void {
        for (samples) |s| {
            const v: i64 = s;
            self.part_sumsq += @intCast(v * v);
            self.part_fill += 1;
            if (self.part_fill == self.frame_len) {
                const mean = @as(f64, @floatFromInt(self.part_sumsq)) /
                    @as(f64, @floatFromInt(self.frame_len));
                const rms: f32 = @floatCast(@sqrt(mean));
                self.part_sumsq = 0;
                self.part_fill = 0;
                self.frames_done += self.frame_len;
                if (self.stepFrame(rms)) |cut_at| try out_cuts.append(a, cut_at);
            }
        }
    }

    /// Advance the state machine by one classified frame; return an absolute
    /// cut index if this frame closes a chunk.
    fn stepFrame(self: *Chunker, rms: f32) ?usize {
        // Classify against the CURRENT gate before adapting, so a burst of
        // speech can never drag the floor up into itself.
        const gate = @max(self.cfg.abs_speech_rms, self.noise_floor * self.cfg.noise_mult);
        const is_speech = rms > gate;

        // Adapt the noise floor: track a quieter ambient immediately (fast down),
        // but only raise it on NON-speech frames (frozen during speech) — this
        // keeps sustained speech from crossing its own gate.
        if (rms < self.noise_floor) {
            self.noise_floor = rms;
        } else if (!is_speech) {
            self.noise_floor = self.noise_floor * 0.95 + rms * 0.05;
        }

        self.chunk_frames += 1;
        if (is_speech) {
            self.speech_frames += 1;
            self.trailing_silence = 0;
            if (self.speech_frames >= self.min_speech_frames) self.had_speech = true;
        } else {
            self.trailing_silence += 1;
        }

        // Endpoint: a real utterance followed by a silence gap, past the floor.
        const endpoint = self.had_speech and
            self.trailing_silence >= self.hang_frames and
            self.chunk_frames >= self.min_chunk_frames;
        // Safety valve: never let a chunk grow unbounded (long monologue).
        const forced = self.chunk_frames >= self.max_chunk_frames and self.had_speech;

        if (endpoint or forced) return self.cut();
        return null;
    }

    fn cut(self: *Chunker) usize {
        self.last_cut = self.frames_done;
        self.chunk_frames = 0;
        self.speech_frames = 0;
        self.trailing_silence = 0;
        self.had_speech = false;
        return self.frames_done;
    }
};

// ---------------------------------------------------- progressive segmentation

/// One chunk transcription. `text` is allocated with the allocator passed to
/// the transcriber and becomes owned by `Progressive` (freed after appending).
pub const TranscribeResult = struct {
    text: []const u8,
    ok: bool = true,
};

/// The transcriber seam: real code plugs in whisper.cpp; tests plug in a fake.
/// Keeps `Progressive` (chunk boundaries + concatenation) pure and testable
/// with no whisper/model/thread dependency.
pub const Transcriber = struct {
    ctx: *anyopaque,
    func: *const fn (ctx: *anyopaque, a: std.mem.Allocator, samples: []const i16) TranscribeResult,
};

/// Progressive transcription: accumulate audio, and each time the VAD closes a
/// chunk, transcribe ONLY that closed span and append it to the running text —
/// so at `finish` only the tail since the last cut remains. Concatenation of
/// the closed-chunk texts plus the tail equals a one-shot transcription of the
/// whole buffer (± inter-segment whitespace), because the cuts partition the
/// buffer with no gaps or overlaps. Pure: no threads, no whisper here.
pub const Progressive = struct {
    a: std.mem.Allocator,
    chunker: Chunker,
    audio: std.ArrayList(i16) = .empty,
    text: std.ArrayList(u8) = .empty,
    cuts: std.ArrayList(usize) = .empty,
    transcribed_upto: usize = 0,
    tr: Transcriber,
    /// Optional per-finalized-segment hook (realtime injection of finals).
    on_segment: ?*const fn (ctx: *anyopaque, seg: []const u8) void = null,
    on_segment_ctx: ?*anyopaque = null,

    pub fn init(a: std.mem.Allocator, cfg: Config, tr: Transcriber) Progressive {
        return .{ .a = a, .chunker = Chunker.init(cfg), .tr = tr };
    }

    pub fn deinit(self: *Progressive) void {
        self.audio.deinit(self.a);
        self.text.deinit(self.a);
        self.cuts.deinit(self.a);
    }

    /// Feed a slice of new samples (copied in). Transcribes any chunks the VAD
    /// closes as a result, appending each to the running text.
    pub fn feed(self: *Progressive, samples: []const i16) !void {
        try self.audio.appendSlice(self.a, samples);
        self.cuts.clearRetainingCapacity();
        try self.chunker.push(samples, &self.cuts, self.a);
        for (self.cuts.items) |cut| {
            try self.transcribeRange(self.transcribed_upto, cut);
            self.transcribed_upto = cut;
        }
    }

    /// Transcribe the remaining tail and return the full accumulated text
    /// (owned by `self.text`, valid until `deinit`).
    pub fn finish(self: *Progressive) ![]const u8 {
        try self.transcribeRange(self.transcribed_upto, self.audio.items.len);
        self.transcribed_upto = self.audio.items.len;
        return self.text.items;
    }

    fn transcribeRange(self: *Progressive, lo: usize, hi: usize) !void {
        if (hi <= lo) return;
        const res = self.tr.func(self.tr.ctx, self.a, self.audio.items[lo..hi]);
        if (!res.ok) {
            if (res.text.len > 0) self.a.free(res.text);
            return;
        }
        defer if (res.text.len > 0) self.a.free(res.text);
        const seg = std.mem.trim(u8, res.text, " \t\r\n");
        if (seg.len == 0) return;
        if (self.text.items.len > 0) try self.text.append(self.a, ' ');
        try self.text.appendSlice(self.a, seg);
        if (self.on_segment) |cb| cb(self.on_segment_ctx.?, seg);
    }
};

// ---------------------------------------------------------------- test helpers

fn genTone(buf: []i16, amp: i16) void {
    // a simple alternating waveform at `amp` — constant RMS ≈ amp.
    for (buf, 0..) |*s, i| s.* = if (i % 2 == 0) amp else -amp;
}

test "frame + ms math" {
    const cfg = Config{};
    try std.testing.expectEqual(@as(usize, 320), cfg.frameLen());
    try std.testing.expectEqual(@as(usize, 16_000), cfg.msToSamples(1000));
    try std.testing.expectEqual(@as(usize, 4_800), cfg.msToSamples(300));
}

test "closes a chunk after speech then a silence gap" {
    const a = std.testing.allocator;
    var ch = Chunker.init(.{});
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);

    // 2 s of speech, then 0.7 s of silence (> hang 0.48 s) → exactly one cut.
    var speech: [16_000 * 2]i16 = undefined;
    genTone(&speech, 6000);
    var silence: [@divTrunc(16_000 * 7, 10)]i16 = @splat(0);

    try ch.push(&speech, &cuts, a);
    try std.testing.expectEqual(@as(usize, 0), cuts.items.len); // no cut mid-speech
    try ch.push(&silence, &cuts, a);
    try std.testing.expectEqual(@as(usize, 1), cuts.items.len);

    // Cut lands after speech + ~hang silence, well before all silence consumed.
    const cut = cuts.items[0];
    try std.testing.expect(cut >= 16_000 * 2); // after the speech
    try std.testing.expect(cut <= 16_000 * 2 + ch.cfg.msToSamples(700));
}

test "pure silence never closes a chunk" {
    const a = std.testing.allocator;
    var ch = Chunker.init(.{});
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);
    var silence: [16_000 * 5]i16 = @splat(0);
    try ch.push(&silence, &cuts, a);
    try std.testing.expectEqual(@as(usize, 0), cuts.items.len);
    try std.testing.expectEqual(@as(usize, 0), ch.tailStart());
}

test "a brief click below min_speech does not emit a chunk" {
    const a = std.testing.allocator;
    var ch = Chunker.init(.{});
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);
    // 60 ms blip (< 200 ms min_speech), then long silence.
    var blip: [@divTrunc(16_000 * 6, 100)]i16 = undefined;
    genTone(&blip, 8000);
    var silence: [16_000]i16 = @splat(0);
    try ch.push(&blip, &cuts, a);
    try ch.push(&silence, &cuts, a);
    try std.testing.expectEqual(@as(usize, 0), cuts.items.len);
}

test "forced cut bounds a long monologue with no pauses" {
    const a = std.testing.allocator;
    // small max_chunk to keep the test fast: force a cut every ~1 s.
    var ch = Chunker.init(.{ .max_chunk_ms = 1_000, .min_chunk_ms = 400 });
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);
    var speech: [16_000 * 5]i16 = undefined; // 5 s unbroken speech
    genTone(&speech, 7000);
    try ch.push(&speech, &cuts, a);
    // ~5 forced cuts (one per second); at least 4, each frame-aligned & rising.
    try std.testing.expect(cuts.items.len >= 4);
    var prev: usize = 0;
    for (cuts.items) |c| {
        try std.testing.expect(c > prev);
        try std.testing.expectEqual(@as(usize, 0), c % ch.frame_len);
        prev = c;
    }
}

test "cut indices are frame-aligned and monotonic across two utterances" {
    const a = std.testing.allocator;
    var ch = Chunker.init(.{});
    var cuts: std.ArrayList(usize) = .empty;
    defer cuts.deinit(a);
    var speech: [16_000 * 2]i16 = undefined;
    genTone(&speech, 6000);
    var gap: [@divTrunc(16_000 * 7, 10)]i16 = @splat(0);
    // two utterances separated by a gap → two cuts.
    try ch.push(&speech, &cuts, a);
    try ch.push(&gap, &cuts, a);
    try ch.push(&speech, &cuts, a);
    try ch.push(&gap, &cuts, a);
    try std.testing.expectEqual(@as(usize, 2), cuts.items.len);
    try std.testing.expect(cuts.items[1] > cuts.items[0]);
    for (cuts.items) |c| try std.testing.expectEqual(@as(usize, 0), c % ch.frame_len);
    try std.testing.expectEqual(cuts.items[1], ch.tailStart());
}

// A LINEAR fake transcriber: emits one 's' per non-zero sample. Because the
// progressive cuts partition the buffer, the concatenation of per-chunk outputs
// equals the whole-buffer output — the exact property the progressive plumbing
// must preserve. Also records call ranges to prove partition + tail behavior.
const FakeTranscriber = struct {
    lengths: std.ArrayList(usize) = .empty, // length of each transcribed chunk
    a: std.mem.Allocator,

    fn nonzero(samples: []const i16) usize {
        var n: usize = 0;
        for (samples) |s| {
            if (s != 0) n += 1;
        }
        return n;
    }

    fn func(ctx: *anyopaque, a: std.mem.Allocator, samples: []const i16) TranscribeResult {
        const self: *FakeTranscriber = @ptrCast(@alignCast(ctx));
        self.lengths.append(self.a, samples.len) catch {};
        const n = nonzero(samples);
        const buf = a.alloc(u8, n) catch return .{ .text = "", .ok = false };
        @memset(buf, 's');
        return .{ .text = buf, .ok = true };
    }

    fn transcriber(self: *FakeTranscriber) Transcriber {
        return .{ .ctx = self, .func = func };
    }
};

fn normalizedLen(s: []const u8) usize {
    var n: usize = 0;
    for (s) |c| {
        if (c != ' ' and c != '\t' and c != '\n' and c != '\r') n += 1;
    }
    return n;
}

test "progressive: chunked concat equals one-shot (fake transcriber)" {
    const a = std.testing.allocator;

    // Build a multi-utterance signal: 3 × (0.8 s speech + 0.7 s gap) + tail.
    var signal: std.ArrayList(i16) = .empty;
    defer signal.deinit(a);
    var burst: [@divTrunc(16_000 * 8, 10)]i16 = undefined;
    genTone(&burst, 6000);
    var gap: [@divTrunc(16_000 * 7, 10)]i16 = @splat(0);
    var tail: [@divTrunc(16_000 * 5, 10)]i16 = undefined;
    genTone(&tail, 6000);
    for (0..3) |_| {
        try signal.appendSlice(a, &burst);
        try signal.appendSlice(a, &gap);
    }
    try signal.appendSlice(a, &tail);

    // total non-zero == expected one-shot length (each 's').
    const total_nonzero = FakeTranscriber.nonzero(signal.items);

    var fake = FakeTranscriber{ .a = a };
    defer fake.lengths.deinit(a);
    var prog = Progressive.init(a, .{}, fake.transcriber());
    defer prog.deinit();

    // Stream it in ~50 ms increments (like the mic worker).
    const step = 800;
    var i: usize = 0;
    while (i < signal.items.len) : (i += step) {
        const end = @min(i + step, signal.items.len);
        try prog.feed(signal.items[i..end]);
    }
    const pre_finish_calls = fake.lengths.items.len;
    const text = try prog.finish();

    // Text length (whitespace-stripped) equals the one-shot length.
    try std.testing.expectEqual(total_nonzero, normalizedLen(text));

    // At least a few chunks closed DURING speech (progressive, not one-shot).
    try std.testing.expect(pre_finish_calls >= 3);
    // Exactly one more transcribe (the tail) happened at finish.
    try std.testing.expectEqual(pre_finish_calls + 1, fake.lengths.items.len);
    // Everything got transcribed.
    try std.testing.expectEqual(signal.items.len, prog.transcribed_upto);

    // The transcribed chunk lengths partition the buffer: they sum to the total
    // (no gaps, no overlaps).
    var sum: usize = 0;
    for (fake.lengths.items) |len| sum += len;
    try std.testing.expectEqual(signal.items.len, sum);
}

test "progressive: silence-only yields empty text, no crash" {
    const a = std.testing.allocator;
    var fake = FakeTranscriber{ .a = a };
    defer fake.lengths.deinit(a);
    var prog = Progressive.init(a, .{}, fake.transcriber());
    defer prog.deinit();
    var silence: [16_000 * 2]i16 = @splat(0);
    try prog.feed(&silence);
    const text = try prog.finish();
    try std.testing.expectEqual(@as(usize, 0), normalizedLen(text));
}
