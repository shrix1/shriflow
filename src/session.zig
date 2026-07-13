//! Dictation session orchestrator (P3). Wires hotkey → mic → STT → format →
//! inject → history per PLAN.md §0. This file holds the TESTABLE core — the
//! cross-thread engine bus, the sinks engines post to, the per-session runtime
//! state, and the pure decision helpers — with NO dependency on the SDK
//! `Effects` type (which is tied to main.zig's App and would be circular). The
//! fx-coupled wiring (boot, the poll_tick drive loop, issuing PlatformCmds and
//! effects) lives in main.zig and calls into the pure pieces here.

const std = @import("std");
const contracts = @import("contracts.zig");

pub const platform = @import("platform/module.zig");
pub const stt = @import("engines/stt.zig");
pub const format = @import("engines/format.zig");
pub const settings_store = @import("store/settings.zig");
pub const history = @import("store/history.zig");
pub const keys = @import("store/keys.zig");
pub const telemetry = @import("telemetry.zig");

const SttEvent = contracts.SttEvent;
const FormatEvent = contracts.FormatEvent;
const DownloadEvent = contracts.DownloadEvent;

// ------------------------------------------------------------- cross-thread

/// Minimal test-and-set spinlock. Zig 0.16 moved blocking `std.Thread.Mutex`
/// behind `std.Io`, which the engine sinks (called from worker threads) don't
/// have — the critical sections here are a few memcpys, so a spinlock is the
/// right primitive (same choice P1's `bus.SpinLock` makes).
pub const SpinLock = struct {
    flag: std.atomic.Value(bool) = .init(false),
    pub fn lock(self: *SpinLock) void {
        while (self.flag.swap(true, .acquire)) std.atomic.spinLoopHint();
    }
    pub fn unlock(self: *SpinLock) void {
        self.flag.store(false, .release);
    }
};

/// Worker-thread results (STT / formatter / model download) arrive here and
/// are drained on the loop thread by the same `poll_tick` timer that drains
/// the platform Bridge — so the app's `update` sees them as ordinary Msgs.
pub const EngineEvent = union(enum) {
    stt: SttEvent,
    fmt: FormatEvent,
    download: DownloadEvent,
};

/// Free any `event_alloc`-owned payload an event carries. The consumer
/// (main.zig) normally frees these after copying; when the bus DROPS an event
/// on overflow, or the app discards a STALE-seq event, we must free it here so
/// the owned transcript/clean-text doesn't leak.
pub fn freeOwned(ev: EngineEvent) void {
    switch (ev) {
        .stt => |s| switch (s) {
            .done => |t| contracts.event_alloc.free(t.text),
            .err => {},
        },
        .fmt => |f| switch (f) {
            .ok => |t| contracts.event_alloc.free(t),
            .fallback_raw, .err => {}, // not event_alloc-owned
        },
        .download => {},
    }
}

/// A bus event tagged with the session `seq` it belongs to, so a stale worker's
/// terminal (from a cancelled or older utterance) is dropped instead of being
/// misattributed to the current session. See `Session.seq`.
pub const Stamped = struct { seq: u64, ev: EngineEvent };

/// Thread-safe FIFO for seq-stamped `EngineEvent`s. Bounded; on overflow it
/// drops (and frees) the OLDEST — a dropped event under a flood is harmless,
/// and freeing prevents an owned-payload leak.
pub const EngineBus = struct {
    pub const cap = 128;
    /// Round-robin stamp contexts (a worker holds a pointer to one until it
    /// posts its terminal). 64 slots reuse only after 64 utterances — far more
    /// than any worker outlives (HTTP budget ≤ 30 s), so no stale worker ever
    /// reads a slot the loop has re-stamped for a newer session.
    pub const stamp_slots = 64;

    mutex: SpinLock = .{},
    items: [cap]Stamped = undefined,
    count: usize = 0,
    drops: usize = 0,
    stamps: [stamp_slots]StampCtx = @splat(.{}),
    /// A DEDICATED stamp context for model downloads — never a round-robin slot.
    /// A download worker holds its sink's `*StampCtx` for MINUTES (a 574 MB
    /// transfer), far longer than an STT/format worker, so it must not live in
    /// `stamps[]` where `sttSink`/`fmtSink` for a seq ≡ 0 (mod 64) would overwrite
    /// it (dropping that dictation's result + racing the download's reads).
    /// Always stamped seq 0; `.download` is handled above the stale-seq guard.
    dl_stamp: StampCtx = .{},

    const StampCtx = struct { bus: *EngineBus = undefined, seq: u64 = 0 };

    pub fn post(self: *EngineBus, seq: u64, ev: EngineEvent) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        if (self.count == cap) {
            freeOwned(self.items[0].ev); // don't leak the evicted payload
            std.mem.copyForwards(Stamped, self.items[0 .. cap - 1], self.items[1..cap]);
            self.count -= 1;
            self.drops += 1;
        }
        self.items[self.count] = .{ .seq = seq, .ev = ev };
        self.count += 1;
    }

    pub fn drain(self: *EngineBus, out: []Stamped) usize {
        self.mutex.lock();
        defer self.mutex.unlock();
        const n = @min(self.count, out.len);
        @memcpy(out[0..n], self.items[0..n]);
        if (n < self.count) {
            std.mem.copyForwards(Stamped, self.items[0 .. self.count - n], self.items[n..self.count]);
        }
        self.count -= n;
        return n;
    }

    // Erased posters: the stamp ctx carries the bus + the session seq. Engines
    // call these from worker threads; ctx is a *StampCtx from `stamps`.
    fn postStt(ctx: *anyopaque, ev: SttEvent) void {
        const s: *StampCtx = @ptrCast(@alignCast(ctx));
        s.bus.post(s.seq, .{ .stt = ev });
    }
    fn postFmt(ctx: *anyopaque, ev: FormatEvent) void {
        const s: *StampCtx = @ptrCast(@alignCast(ctx));
        s.bus.post(s.seq, .{ .fmt = ev });
    }
    fn postDl(ctx: *anyopaque, ev: DownloadEvent) void {
        const s: *StampCtx = @ptrCast(@alignCast(ctx));
        s.bus.post(s.seq, .{ .download = ev });
    }

    /// A `contracts.SttSink` stamping every post with `seq`.
    pub fn sttSink(self: *EngineBus, seq: u64) contracts.SttSink {
        const slot = &self.stamps[seq % stamp_slots];
        slot.* = .{ .bus = self, .seq = seq };
        return .{ .ctx = slot, .post_fn = postStt };
    }
    /// A `contracts.FormatSink` stamping every post with `seq`.
    pub fn fmtSink(self: *EngineBus, seq: u64) contracts.FormatSink {
        const slot = &self.stamps[seq % stamp_slots];
        slot.* = .{ .bus = self, .seq = seq };
        return .{ .ctx = slot, .post_fn = postFmt };
    }
    /// A model-download sink (`models.DownloadSink`). Downloads are
    /// session-independent, so they post seq 0 through the DEDICATED `dl_stamp`
    /// (never a round-robin slot — see `dl_stamp`), and `handleEngine` handles
    /// `.download` ABOVE the stale-seq guard so a dictation bumping the session
    /// seq never drops download progress. Concurrent downloads share `dl_stamp`
    /// with identical `{bus, 0}` content — benign.
    pub fn dlSink(self: *EngineBus) stt.models.DownloadSink {
        self.dl_stamp = .{ .bus = self, .seq = 0 };
        return .{ .ctx = &self.dl_stamp, .post_fn = postDl };
    }
};

// ------------------------------------------------------------- session state

/// Max PTT audio held in RAM for a single batch utterance (90 s @ 16 kHz mono
/// i16 ≈ 2.9 MB). Nobody holds push-to-talk this long; past it we stop
/// accepting samples (the utterance finalizes with what we have).
pub const max_batch_samples: usize = 90 * contracts.sample_rate_hz;
const max_text = 16 * 1024;

/// Per-utterance runtime, held as a singleton in main.zig (never on the stack —
/// the audio buffer is multi-MB; tests heap-allocate it). Owns the accumulated
/// PCM, the telemetry spans, a snapshot of settings taken at record-start (so
/// mid-utterance settings changes don't corrupt an in-flight session), and the
/// owned raw/clean text. `seq` guards against stale async results: each begin()
/// bumps it, and a late STT/format callback for an older seq is discarded.
pub const Session = struct {
    seq: u64 = 0,
    active: contracts.Settings = .{},
    spans: contracts.SessionSpans = .{},
    started_ms: i64 = 0,

    audio: [max_batch_samples]i16 = undefined,
    audio_len: usize = 0,
    dropped_audio: bool = false,

    raw_buf: [max_text]u8 = undefined,
    raw_len: usize = 0,
    clean_buf: [max_text]u8 = undefined,
    clean_len: usize = 0,

    app_bundle: contracts.Buf(128) = .{},
    outcome: contracts.InjectOutcome = .injected,

    /// Start a fresh utterance. Returns the new seq (callers stamp async work
    /// with it and check it on the way back).
    pub fn begin(self: *Session, settings: contracts.Settings, now_ms: i64, now_mono: u64) u64 {
        self.seq +%= 1;
        self.active = settings;
        self.spans = .{};
        self.started_ms = now_ms;
        self.audio_len = 0;
        self.dropped_audio = false;
        self.raw_len = 0;
        self.clean_len = 0;
        self.outcome = .injected;
        self.spans.get(.record).start_ms = now_mono;
        self.spans.get(.total).start_ms = now_mono;
        return self.seq;
    }

    /// Append mic samples during recording. Bounded; excess is dropped (flagged).
    pub fn pushAudio(self: *Session, frame: []const i16) void {
        const room = max_batch_samples - self.audio_len;
        const n = @min(room, frame.len);
        if (n < frame.len) self.dropped_audio = true;
        @memcpy(self.audio[self.audio_len .. self.audio_len + n], frame[0..n]);
        self.audio_len += n;
    }

    pub fn samples(self: *const Session) []const i16 {
        return self.audio[0..self.audio_len];
    }

    /// Mutable view for in-place preprocessing (peak normalization) between
    /// record-end and transcription kickoff.
    pub fn samplesMut(self: *Session) []i16 {
        return self.audio[0..self.audio_len];
    }

    pub fn setRaw(self: *Session, text: []const u8) void {
        const n = @min(text.len, max_text);
        @memcpy(self.raw_buf[0..n], text[0..n]);
        self.raw_len = n;
    }
    pub fn raw(self: *const Session) []const u8 {
        return self.raw_buf[0..self.raw_len];
    }
    pub fn setClean(self: *Session, text: []const u8) void {
        const n = @min(text.len, max_text);
        @memcpy(self.clean_buf[0..n], text[0..n]);
        self.clean_len = n;
    }
    /// The text to inject: the cleaned version if the formatter produced one,
    /// else the raw transcript.
    pub fn finalText(self: *const Session) []const u8 {
        return if (self.clean_len > 0) self.clean_buf[0..self.clean_len] else self.raw_buf[0..self.raw_len];
    }

    pub fn durationMs(self: *const Session) u32 {
        return @intCast(self.audio_len * 1000 / contracts.sample_rate_hz);
    }
};

// ------------------------------------------------------------- pure decisions

/// STT options for the active engine, with the resolved API key. Pure — the
/// key is looked up by the caller (main.zig, from the key cache/Keychain).
/// `prev_tail` is the tail of the previous final transcript (or empty) —
/// appended after the vocabulary-bias prompt for continuity. Whisper keeps
/// the LAST 224 tokens of a long prompt, so recency wins naturally.
pub fn sttOptsFor(s: *const Session, api_key: []const u8, prev_tail: []const u8) contracts.SttOpts {
    const cloud = s.active.stt_mode == .cloud;
    var opts = contracts.SttOpts{
        .engine = if (cloud) s.active.cloud_engine else stt.models.localEngineForModel(s.active.local_model.slice()),
        .model = if (cloud) s.active.cloud_model else s.active.local_model,
        // Auto-detect on 1-3 s command clips is prime substitution territory;
        // empty pins English (Groq: an explicit language improves accuracy
        // AND latency). A Settings language picker is the non-English follow-on.
        .language = if (s.active.language.len > 0) s.active.language else contracts.Buf(8).init("en"),
        .temperature = 0,
        .api_key = contracts.Buf(256).init(api_key),
    };
    var buf: [512]u8 = undefined;
    const tail = prev_tail[prev_tail.len -| 200..];
    const p = std.fmt.bufPrint(&buf, "{s}{s}", .{ contracts.stt_bias_prompt, tail }) catch contracts.stt_bias_prompt;
    opts.prompt = contracts.Buf(512).init(p);
    return opts;
}

/// Peak-normalize a quiet clip in place: quiet speech measurably hurts ASR,
/// and dictation mics often run at low gain. Scales toward ~90% full-scale
/// when the peak is under ~40% FS, gain capped at 8x so a pure noise-floor
/// clip is never blasted into fake speech. Loud and silent clips are left
/// untouched. Returns the applied gain (1.0 = untouched).
pub fn normalizePeak(samples: []i16) f32 {
    var peak: i32 = 0;
    for (samples) |s| {
        const a: i32 = @intCast(@abs(@as(i32, s)));
        if (a > peak) peak = a;
    }
    const full: f32 = 32767.0;
    const p: f32 = @floatFromInt(peak);
    if (peak == 0 or p >= 0.4 * full) return 1.0;
    const gain = @min(0.9 * full / p, 8.0);
    for (samples) |*s| {
        const scaled = @as(f32, @floatFromInt(s.*)) * gain;
        s.* = if (scaled >= 32767.0) 32767 else if (scaled <= -32768.0) -32768 else @intFromFloat(scaled);
    }
    return gain;
}

/// Near-silence gate: a push-to-talk trigger with no real speech must never
/// reach the API — Whisper hallucinates stock phrases ("Thanks for
/// watching!") on silent clips. Peak under ~1% of full-scale = nobody spoke.
pub fn isNearSilent(samples: []const i16) bool {
    var peak: i32 = 0;
    for (samples) |s| {
        const a: i32 = @intCast(@abs(@as(i32, s)));
        if (a > peak) peak = a;
    }
    return peak < 330;
}

/// Which engine id the active session transcribes with.
pub fn sttEngineId(s: *const Session) contracts.EngineId {
    return if (s.active.stt_mode == .cloud) s.active.cloud_engine else stt.models.localEngineForModel(s.active.local_model.slice());
}

/// Whether to run the formatter on this transcript (off in settings, or too
/// short → skip and inject raw).
pub fn shouldFormat(s: *const Session, transcript: []const u8) bool {
    if (!s.active.formatter_enabled) return false;
    if (format.shouldSkip(transcript)) return false;
    return true;
}

/// Map an injection outcome to the next session state.
pub fn afterInject(outcome: contracts.InjectOutcome) contracts.SessionState {
    return switch (outcome) {
        .injected => .idle,
        .no_target, .secure_field => .card,
        .failed => .err,
    };
}

/// The HUD state to show for an injection outcome.
pub fn hudAfterInject(outcome: contracts.InjectOutcome) contracts.HudState {
    return switch (outcome) {
        .injected => .success,
        .no_target => .{ .card = .{ .hint_no_target = true } },
        .secure_field => .{ .card = .{ .hint_no_target = false } },
        .failed => .{ .err = contracts.Buf(160).init("Couldn't insert text") },
    };
}

/// Should we retry locally after a cloud STT error? Only for TRANSIENT
/// failures (network/timeout/server/rate-limit) — an auth or bad-request error
/// would fail locally too (or, in a cloud-only build, mask the real cause), so
/// those surface to the user instead.
pub fn shouldFallbackLocal(s: *const Session, kind: contracts.EngineErrorKind) bool {
    if (s.active.stt_mode != .cloud or !s.active.offline_fallback_to_local) return false;
    return switch (kind) {
        .network, .server, .rate_limited => true,
        else => false,
    };
}

/// Pure transition table (P3 completes). Illegal transitions return null —
/// callers treat null as "ignore the event", never a crash.
pub fn transition(state: contracts.SessionState, event: enum {
    key_down,
    key_up_or_confirm,
    stt_ok,
    format_done,
    injected,
    no_target,
    cancel,
    fail,
    dismiss,
}) ?contracts.SessionState {
    return switch (state) {
        .idle => switch (event) {
            .key_down => .recording,
            else => null,
        },
        .recording => switch (event) {
            .key_up_or_confirm => .transcribing,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .transcribing => switch (event) {
            .stt_ok => .formatting,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .formatting => switch (event) {
            .format_done => .injecting,
            .cancel => .idle,
            .fail => .err,
            else => null,
        },
        .injecting => switch (event) {
            .injected => .idle,
            .no_target => .card,
            .fail => .err,
            else => null,
        },
        .card => switch (event) {
            .dismiss => .idle,
            .key_down => .recording, // dictating again from the card is legal
            else => null,
        },
        .err => switch (event) {
            .dismiss => .idle,
            .key_down => .recording,
            else => null,
        },
    };
}

// Test aggregator: pull every subsystem's tests into the graph (Zig only
// runs tests in files reached via `_ = @import`). Each phase's tests run
// whenever the session module is tested.
test {
    _ = platform;
    _ = @import("platform/module.zig");
    _ = @import("engines/stt.zig");
    _ = @import("engines/format.zig");
    _ = @import("store/settings.zig");
    _ = @import("store/history.zig");
    _ = @import("store/keys.zig");
    _ = @import("telemetry.zig");
}

test "happy path walks the plan's flow" {
    var s: contracts.SessionState = .idle;
    inline for (.{ .key_down, .key_up_or_confirm, .stt_ok, .format_done, .injected }) |e| {
        s = transition(s, e).?;
    }
    try std.testing.expectEqual(contracts.SessionState.idle, s);
}

test "no target ends in card; card can restart" {
    var s: contracts.SessionState = .injecting;
    s = transition(s, .no_target).?;
    try std.testing.expectEqual(contracts.SessionState.card, s);
    try std.testing.expectEqual(contracts.SessionState.recording, transition(s, .key_down).?);
}

test "cancel is legal at every active stage" {
    inline for (.{ .recording, .transcribing, .formatting }) |st| {
        try std.testing.expectEqual(contracts.SessionState.idle, transition(st, .cancel).?);
    }
}

test "engine bus fifo + stamped sink forwarding" {
    var b = EngineBus{};
    b.sttSink(7).post(.{ .done = .{ .text = "hi", .duration_ms = 10, .engine = .groq } });
    b.fmtSink(7).post(.fallback_raw);
    var out: [8]Stamped = undefined;
    try std.testing.expectEqual(@as(usize, 2), b.drain(&out));
    try std.testing.expectEqual(@as(u64, 7), out[0].seq);
    try std.testing.expectEqual(EngineEvent.stt, std.meta.activeTag(out[0].ev));
    try std.testing.expectEqualStrings("hi", out[0].ev.stt.done.text);
    try std.testing.expectEqual(EngineEvent.fmt, std.meta.activeTag(out[1].ev));
    try std.testing.expectEqual(@as(usize, 0), b.drain(&out));
}

test "engine bus dlSink stamps download events with seq 0 via the dedicated slot" {
    var b = EngineBus{};
    // A dictation reuses round-robin slot 0 (seq 64 % 64 == 0); the download's
    // dedicated dl_stamp must be independent so neither clobbers the other.
    _ = b.sttSink(64);
    b.dlSink().post(.{ .model = contracts.Buf(64).init("small-q5_1"), .pct = 42, .done = false });
    var out: [4]Stamped = undefined;
    try std.testing.expectEqual(@as(usize, 1), b.drain(&out));
    try std.testing.expectEqual(@as(u64, 0), out[0].seq);
    try std.testing.expectEqual(EngineEvent.download, std.meta.activeTag(out[0].ev));
    try std.testing.expectEqual(@as(u8, 42), out[0].ev.download.pct);
    try std.testing.expect(!out[0].ev.download.done);
    // The download's stamp ctx is NOT the round-robin slot the dictation used.
    try std.testing.expect(&b.dl_stamp != &b.stamps[64 % EngineBus.stamp_slots]);
}

test "engine bus stamps distinguish sessions (stale-result guard)" {
    var b = EngineBus{};
    b.sttSink(5).post(.{ .err = .{ .kind = .network, .engine = .groq } });
    b.sttSink(6).post(.{ .err = .{ .kind = .network, .engine = .groq } });
    var out: [4]Stamped = undefined;
    try std.testing.expectEqual(@as(usize, 2), b.drain(&out));
    try std.testing.expectEqual(@as(u64, 5), out[0].seq);
    try std.testing.expectEqual(@as(u64, 6), out[1].seq);
}

test "engine bus overflow drops oldest, keeps accounting" {
    var b = EngineBus{};
    for (0..EngineBus.cap + 10) |_| b.post(1, .{ .fmt = .fallback_raw });
    try std.testing.expectEqual(@as(usize, 10), b.drops);
    var out: [EngineBus.cap]Stamped = undefined;
    try std.testing.expectEqual(EngineBus.cap, b.drain(&out));
}

test "engine bus concurrent post/drain never corrupts" {
    var b: *EngineBus = try std.testing.allocator.create(EngineBus);
    defer std.testing.allocator.destroy(b);
    b.* = .{};
    const Producer = struct {
        fn run(bus: *EngineBus) void {
            for (0..2000) |_| bus.post(1, .{ .fmt = .fallback_raw });
        }
    };
    var drained: usize = 0;
    const t1 = try std.Thread.spawn(.{}, Producer.run, .{b});
    const t2 = try std.Thread.spawn(.{}, Producer.run, .{b});
    var out: [64]Stamped = undefined;
    for (0..3000) |_| drained += b.drain(&out);
    t1.join();
    t2.join();
    while (true) {
        const n = b.drain(&out);
        if (n == 0) break;
        drained += n;
    }
    try std.testing.expectEqual(@as(usize, 4000), drained + b.drops);
    try std.testing.expectEqual(@as(usize, 0), b.count);
}

test "session accumulates audio, snapshots settings, guards seq" {
    var s: *Session = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(s);
    s.* = .{};

    var settings = contracts.Settings{};
    settings.cloud_engine = .groq;
    const seq1 = s.begin(settings, 1_700_000_000_000, 1000);
    try std.testing.expectEqual(@as(u64, 1), seq1);

    const frame = [_]i16{ 1, 2, 3, 4, 5 };
    s.pushAudio(&frame);
    s.pushAudio(&frame);
    try std.testing.expectEqual(@as(usize, 10), s.samples().len);

    // A new utterance bumps seq and resets — a stale seq1 result is ignorable.
    const seq2 = s.begin(settings, 1_700_000_000_100, 2000);
    try std.testing.expectEqual(@as(u64, 2), seq2);
    try std.testing.expectEqual(@as(usize, 0), s.samples().len);
}

test "session final text prefers clean over raw" {
    var s: *Session = try std.testing.allocator.create(Session);
    defer std.testing.allocator.destroy(s);
    s.* = .{};
    s.setRaw("helo wrld");
    try std.testing.expectEqualStrings("helo wrld", s.finalText());
    s.setClean("Hello world.");
    try std.testing.expectEqualStrings("Hello world.", s.finalText());
}

test "pure decisions" {
    var s: Session = undefined;
    s.active = .{};
    s.active.stt_mode = .cloud;
    s.active.cloud_engine = .groq;
    s.active.formatter_enabled = true;
    try std.testing.expectEqual(contracts.EngineId.groq, sttEngineId(&s));
    try std.testing.expect(shouldFormat(&s, "please clean up this sentence"));
    try std.testing.expect(!shouldFormat(&s, "hi there")); // ≤3 words → skip
    s.active.formatter_enabled = false;
    try std.testing.expect(!shouldFormat(&s, "please clean up this sentence"));

    try std.testing.expectEqual(contracts.SessionState.idle, afterInject(.injected));
    try std.testing.expectEqual(contracts.SessionState.card, afterInject(.no_target));
    try std.testing.expectEqual(contracts.SessionState.err, afterInject(.failed));
    try std.testing.expectEqual(contracts.HudState.success, std.meta.activeTag(hudAfterInject(.injected)));
}

test "stt opts pin the accuracy levers: en default, temperature 0, bias prompt + tail" {
    var s: Session = undefined;
    s.active = .{};
    s.active.stt_mode = .cloud;

    // Empty Settings.language pins English (never auto-detect on short clips).
    const opts = sttOptsFor(&s, "sk-key", "we shipped the notch overlay yesterday");
    try std.testing.expectEqualStrings("en", opts.language.slice());
    try std.testing.expectEqual(@as(f32, 0), opts.temperature);
    // Prompt = static vocabulary bias + the previous transcript's tail.
    try std.testing.expect(std.mem.startsWith(u8, opts.prompt.slice(), "The user dictates"));
    try std.testing.expect(std.mem.indexOf(u8, opts.prompt.slice(), "click copy") != null);
    try std.testing.expect(std.mem.endsWith(u8, opts.prompt.slice(), "notch overlay yesterday"));

    // An explicit language wins over the pin.
    s.active.language = contracts.Buf(8).init("de");
    try std.testing.expectEqualStrings("de", sttOptsFor(&s, "k", "").language.slice());
}

test "normalizePeak boosts quiet clips, caps gain, leaves loud/silent alone" {
    // Quiet clip (peak 5% FS) → scaled up, capped at 8x.
    var quiet = [_]i16{ 1638, -1638, 800, 0 }; // peak ≈ 5% of 32767
    const g = normalizePeak(&quiet);
    try std.testing.expectEqual(@as(f32, 8.0), g); // 0.9*FS/peak > 8 → cap
    try std.testing.expectEqual(@as(i16, 1638 * 8), quiet[0]);
    try std.testing.expectEqual(@as(i16, 0), quiet[3]); // zeros stay zero

    // Moderately quiet (peak 30% FS) → scaled toward 90% FS.
    var mid = [_]i16{ 9830, -9830 };
    const g2 = normalizePeak(&mid);
    try std.testing.expect(g2 > 2.9 and g2 < 3.1); // 0.9*32767/9830 ≈ 3.0
    try std.testing.expect(@abs(@as(i32, mid[0]) - 29490) < 40);

    // Loud clip untouched; all-zero clip untouched.
    var loud = [_]i16{ 20000, -20000 };
    try std.testing.expectEqual(@as(f32, 1.0), normalizePeak(&loud));
    try std.testing.expectEqual(@as(i16, 20000), loud[0]);
    var zero = [_]i16{ 0, 0 };
    try std.testing.expectEqual(@as(f32, 1.0), normalizePeak(&zero));
}

test "near-silence gate: silence blocked, real speech passes" {
    const silent = [_]i16{ 12, -30, 200, -180 }; // < 1% FS
    try std.testing.expect(isNearSilent(&silent));
    const speech = [_]i16{ 12, 4000, -3500, 200 };
    try std.testing.expect(!isNearSilent(&speech));
}
