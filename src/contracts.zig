//! Shriflow contracts — FROZEN by P0. Owned by the orchestrating session.
//! Phase agents MUST NOT edit this file; propose changes in your final
//! report instead. Everything here was verified against native-sdk 0.4.1
//! source + the installed skills (.claude/skills/native-*/SKILL.md).
//!
//! ## Runtime idioms every phase relies on (read before coding)
//!
//! - App loop: `native_sdk.UiApp(Model, Msg)` with `.update_fx`
//!   (`fn (model: *Model, msg: Msg, fx: *App.Effects) void`) and `.init_fx`
//!   for boot work. Effects: `fx.spawn` (subprocess, on_line/on_exit),
//!   `fx.fetch` (HTTP; `.response = .stream` frames SSE/NDJSON into on_line),
//!   `fx.startTimer`/`cancelTimer` (16-slot table, key-based, replace-on-start),
//!   `fx.writeClipboard`/`readClipboard`, `fx.readFile`/`writeFile`.
//!   Effect payload slices (line.line, response.body, result.bytes) are drain
//!   scratch — COPY in update before storing.
//! - `fx.fetch` capacities: 2 KiB URL, 64 KiB REQUEST body, 256 KiB response,
//!   30 s default timeout. Consequence: audio uploads DO NOT FIT — cloud STT
//!   engines run their own `std.http.Client` on a worker thread and deliver
//!   results through the Bridge below. The formatter's small JSON request DOES
//!   fit: formatters use `fx.fetch` (stream mode for SSE token streaming).
//! - Cross-thread delivery (Bridge): worker threads (event tap, audio unit,
//!   engine HTTP/WS, downloads) never touch the Model. They `Bridge.post()`
//!   an Event into a mutex ring; delivery to the loop is (a) fast path:
//!   `dispatch_async` onto the macOS main queue — the AppKit loop thread —
//!   which calls `app_state.dispatch(&runtime, window_id, msg)`, and
//!   (b) fallback: a repeating `fx` timer (`poll_interval_ms`) whose tick arm
//!   drains the ring. P1 proves (a); BOTH paths ship, selected at runtime.
//! - Tray: `App.Options.status_item` / `.status_item_fn` +
//!   `.on_command = fn (name: []const u8) ?Msg` (source `.tray`).
//! - HUD: P1 chose Path B — a real non-activating NSPanel created and drawn by
//!   the Obj-C shim (panel_shim.m), geometry/theme fed from panel.zig. It is
//!   NOT an SDK-declared window; session/UI code talks only to PlatformCmd.hud
//!   (states), and placement (notch overlay vs bottom pill, per the
//!   Settings.hud_placement preference) is resolved entirely inside the
//!   platform layer per show.
//! - Waveform: drawn by the shim from live RMS levels (shriflow_hud_set_level);
//!   the wave/bar math lives tested in panel.zig.
//! - Clock: `native_sdk.nowMs()` (wall) / `native_sdk.monotonicMs()`
//!   (durations). Model holds a `native_sdk.Clock` seam for tests. Never
//!   subtract wall timestamps for durations.
//! - Msg union lives in `main.zig` (markup needs flat variant tags). Required
//!   variants and payloads are specified at the bottom of this file.
//! - Zig style: no panics on user paths; errors become Event error variants
//!   the UI renders. Copy-then-own for strings crossing threads: small fixed
//!   buffers here, or `event_alloc` slices with documented ownership.

const std = @import("std");

// ---------------------------------------------------------------- constants

pub const sample_rate_hz: u32 = 16_000;
pub const level_update_hz: u32 = 30;
pub const hold_tap_threshold_ms: u32 = 300;
pub const format_timeout_ms: u32 = 1_200;
pub const format_skip_max_words: usize = 3;
pub const poll_interval_ms: u32 = 15; // Bridge fallback drain cadence
pub const max_utterance_ms: u32 = 5 * 60 * 1000;
pub const keychain_service = "com.shriflow.app";
pub const main_canvas_label = "main-canvas";
pub const app_dir_name = "Shriflow"; // ~/Library/Application Support/Shriflow

/// Latency budgets (p50 targets, PLAN.md §0) — telemetry asserts against these.
pub const budget_cloud_batch_total_ms: u32 = 900;
pub const budget_local_batch_total_ms: u32 = 1_200;
pub const budget_record_start_ms: u32 = 50; // key-down → first audio frame

/// Thread-safe allocator for event payloads that outlive a worker callback.
/// Ownership rule: whoever consumes the Event in `update` copies what the
/// model keeps and frees the slice via `event_alloc.free` in the same arm.
pub const event_alloc: std.mem.Allocator = std.heap.smp_allocator;

// ------------------------------------------------------------------- basics

pub const EngineId = enum {
    groq,
    openai,
    mistral,
    custom_compat,
    whispercpp,
    parakeet,
    // formatter-only providers
    cerebras,
    gemini,
    vercel_gateway,

    pub fn isLocal(self: EngineId) bool {
        return self == .whispercpp or self == .parakeet;
    }
};

pub const PermKind = enum { microphone, accessibility, input_monitoring };
pub const PermState = enum { unknown, denied, granted };
pub const PermChange = struct { kind: PermKind, state: PermState };

pub const InjectMethod = enum { paste_restore, type_unicode, ax_insert };
pub const InjectOutcome = enum { injected, no_target, secure_field, failed };

/// Small fixed-capacity string: safe to copy across threads, no lifetimes.
pub fn Buf(comptime cap: usize) type {
    return struct {
        bytes: [cap]u8 = @splat(0),
        len: u16 = 0,
        const Self = @This();
        pub fn init(s: []const u8) Self {
            var out: Self = .{};
            out.set(s);
            return out;
        }
        pub fn set(self: *Self, s: []const u8) void {
            const n = @min(s.len, cap);
            @memcpy(self.bytes[0..n], s[0..n]);
            self.len = @intCast(n);
        }
        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }
        pub fn eql(self: *const Self, s: []const u8) bool {
            return std.mem.eql(u8, self.slice(), s);
        }
    };
}

pub const FocusInfo = struct {
    editable: bool = false,
    secure: bool = false,
    /// AX probe failed entirely (treat as no_target for injection).
    ax_ok: bool = true,
    app_bundle_id: Buf(128) = .{},
    app_name: Buf(64) = .{},
    role: Buf(48) = .{},
};

// ------------------------------------------------------------------ hotkeys

pub const BindingKind = enum { fn_key, chord };

/// A dictation binding: the Fn/Globe key alone, or modifiers+key chord.
pub const Binding = struct {
    kind: BindingKind = .fn_key,
    /// Virtual key code (kVK_*) for .chord; ignored for .fn_key.
    key_code: u16 = 0,
    /// CGEventFlags-style modifier mask reduced to bools for stability.
    cmd: bool = false,
    opt: bool = false,
    ctrl: bool = false,
    shift: bool = false,
};

pub const HotkeyAction = enum {
    down, // binding pressed (start PTT recording)
    up, // binding released after hold ≥ threshold (finish PTT)
    tap, // pressed+released < threshold (toggle mode start/stop)
    cancel, // Esc while a session is active
    paste_last, // the paste-last binding fired
};

pub const HotkeyEvent = struct {
    action: HotkeyAction,
    /// monotonicMs at the OS event, for latency spans.
    at_ms: u64,
};

// -------------------------------------------------------------------- audio

/// PCM frames streamed from the mic worker. `samples` points into the
/// platform ring — valid ONLY inside the receiving update arm; consumers
/// (local STT feeder, batch accumulator) copy immediately.
pub const AudioChunk = struct {
    samples: []const i16,
    /// monotonicMs of the first sample.
    at_ms: u64,
};

// ------------------------------------------------------------------ engines

pub const EngineErrorKind = enum {
    auth, // 401/403 — bad or missing key
    rate_limited, // 429
    network, // DNS/TCP/TLS/timeout
    bad_request, // 4xx other / malformed audio
    server, // 5xx
    decode, // response parse failure
    model_missing, // local model file not present
    unsupported, // capability not available (e.g. streaming on Groq)
    cancelled,
    internal,
};

pub const EngineError = struct {
    kind: EngineErrorKind,
    http_status: u16 = 0,
    engine: EngineId,
    detail: Buf(160) = .{},
};

pub const Transcript = struct {
    /// Owned by `event_alloc` — consumer copies into model storage and frees.
    text: []const u8,
    duration_ms: u32,
    engine: EngineId,
};

pub const SttEvent = union(enum) {
    done: Transcript,
    err: EngineError,
};

pub const SttOpts = struct {
    engine: EngineId,
    /// Provider model id, e.g. "whisper-large-v3-turbo", "nova-3",
    /// or a local registry id, e.g. "large-v3-turbo-q5_0".
    model: Buf(64),
    /// ISO 639-1 hint; empty = auto.
    language: Buf(8) = .{},
    /// Decoding temperature — 0 for deterministic transcription (Groq's own
    /// recommendation; the local whisper path has always pinned 0).
    temperature: f32 = 0,
    /// Whisper context/bias prompt (≤224 tokens; the LAST 224 are kept).
    /// Natural example sentences bias recognition toward their vocabulary —
    /// the documented fix for same-length phonetic substitutions.
    prompt: Buf(512) = .{},
    /// API key (looked up by session from store.keys before the call).
    api_key: Buf(256) = .{},
    /// Custom base URL for .custom_compat (and overridable per engine).
    base_url: Buf(256) = .{},
};

/// Static vocabulary bias for the Whisper `prompt` field, phrased as natural
/// example text (word lists are followed less reliably — OpenAI cookbook).
/// The session appends the previous transcript's tail for continuity.
pub const stt_bias_prompt =
    "The user dictates notes and short commands on a Mac - things like: " ++
    "click copy, paste that, select all, open settings, fix the bug in " ++
    "`injectFinal`, then ship the app. ";

/// Posted by engines from worker threads; the session wires a sink that
/// forwards into the Bridge.
pub const SttSink = struct {
    ctx: *anyopaque,
    post_fn: *const fn (ctx: *anyopaque, event: SttEvent) void,
    pub fn post(self: SttSink, event: SttEvent) void {
        self.post_fn(self.ctx, event);
    }
};

/// STT engine vtable. Batch only: `transcribe` returns immediately and exactly
/// one terminal SttEvent (.done or .err) is posted to the sink from a worker
/// thread. (Realtime/streaming was removed — the app is batch push-to-talk.)
pub const SttEngine = struct {
    ctx: *anyopaque,
    transcribe_fn: *const fn (ctx: *anyopaque, samples: []const i16, opts: SttOpts, sink: SttSink) void,

    pub fn transcribe(self: *const SttEngine, samples: []const i16, opts: SttOpts, sink: SttSink) void {
        self.transcribe_fn(self.ctx, samples, opts, sink);
    }
};

// ---------------------------------------------------------------- formatter

pub const FormatEvent = union(enum) {
    /// Cleaned text, owned by `event_alloc`.
    ok: []const u8,
    /// Timeout or skip: inject the raw transcript (slice = the raw text the
    /// caller already owns; NOT event_alloc).
    fallback_raw,
    err: EngineError,
};

pub const FormatCtx = struct {
    engine: EngineId,
    model: Buf(64),
    api_key: Buf(256) = .{},
    base_url: Buf(256) = .{},
    /// Frontmost app for style context (e.g. terse in terminals).
    app_bundle_id: Buf(128) = .{},
    timeout_ms: u32 = format_timeout_ms,
};

pub const FormatSink = struct {
    ctx: *anyopaque,
    post_fn: *const fn (ctx: *anyopaque, event: FormatEvent) void,
    pub fn post(self: FormatSink, event: FormatEvent) void {
        self.post_fn(self.ctx, event);
    }
};

/// Formatter contract: exactly one FormatEvent per call. The implementation
/// owns the skip heuristic (≤ format_skip_max_words → .fallback_raw
/// immediately) and the deadline (.fallback_raw on timeout — never block the
/// paste on a slow LLM). Formatters MAY use fx.fetch (requests fit); the
/// vtable stays sink-based so the session doesn't care.
pub const Formatter = struct {
    ctx: *anyopaque,
    format_fn: *const fn (ctx: *anyopaque, raw: []const u8, fctx: FormatCtx, sink: FormatSink) void,
    pub fn format(self: *const Formatter, raw: []const u8, fctx: FormatCtx, sink: FormatSink) void {
        self.format_fn(self.ctx, raw, fctx, sink);
    }
};

/// The system prompt contract (P2a implements verbatim; P5 may tune):
/// fix grammar/punctuation/casing; remove fillers and self-corrections;
/// apply dictated structure ("new paragraph", lists); NEVER add content or
/// commentary; output ONLY the corrected text.
pub const format_system_prompt =
    \\You clean up dictated speech transcripts. Fix grammar, punctuation,
    \\capitalization, and obvious transcription artifacts. Remove filler words
    \\(um, uh, like) and self-corrections, keeping the speaker's final intent.
    \\The transcript may contain phonetic mis-hearings; when a phrase is
    \\clearly a mis-transcription of the obviously intended phrase in context,
    \\correct it.
    \\
    \\Then shape the text for readability, in plain markdown, guided by what
    \\the content is:
    \\- Code: wrap mentioned function, variable, file, command, or API names in
    \\  `backticks`. If the speaker dictates an actual snippet of code, emit it
    \\  as a fenced code block in the right language.
    \\- Enumerations: when the speaker lists several items, tasks, or steps
    \\  ("I have to do X, then Y, and also Z"), render them as a "- " bullet
    \\  list — one item per line; use "1." numbering when order matters.
    \\- Dictated commands ("new paragraph", "new line", "quote") are applied,
    \\  never transcribed.
    \\- Everything else stays flowing sentences. Never force structure onto a
    \\  short or simple utterance; when unsure, keep prose.
    \\
    \\Never add information, never answer questions found in the text, never
    \\comment. Output only the cleaned text.
;

// ----------------------------------------------------- model download (P2b)

pub const DownloadEvent = struct {
    /// Local model registry id.
    model: Buf(64),
    pct: u8 = 0,
    done: bool = false,
    err: ?EngineError = null,
};

// ----------------------------------------------------------------- platform

pub const PanelAction = enum { cancel_pressed, confirm_pressed, copy_pressed, card_dismissed };

/// Everything the platform layer can tell the app. Posted through the Bridge.
pub const PlatformEvent = union(enum) {
    hotkey: HotkeyEvent,
    audio_level: f32, // RMS 0..1 @ level_update_hz
    audio_chunk: AudioChunk, // ring-backed; copy in the update arm
    focus: FocusInfo, // reply to probe_focus
    inject_done: InjectOutcome,
    permission: PermChange,
    panel: PanelAction,
    binding_captured: Binding, // settings recorder result
    mic_error: Buf(160),
};

pub const HudState = union(enum) {
    hidden,
    recording, // pill: ✕ | waveform | ✓
    processing, // pill: ✕ | spinner
    success, // brief ✓ flash, platform auto-hides after ~600ms
    err: Buf(160), // pill shows ⚠ + message, auto-hides after ~2.5s
    /// Fallback card above the pill; transcript ALREADY on the clipboard.
    card: struct { hint_no_target: bool },
};

/// Commands the app/session issues to the platform module. Slices must stay
/// valid for the call only (the module copies what it keeps).
pub const PlatformCmd = union(enum) {
    start_mic,
    stop_mic,
    probe_focus, // replies with .focus event
    inject: struct { text: []const u8, method: ?InjectMethod = null },
    set_dictation_binding: Binding,
    set_paste_last_binding: Binding,
    set_hud_placement: HudPlacement, // Settings → Behavior; resolved per show
    play_sound: SoundId, // subtle dictation start/stop feedback
    capture_next_binding, // settings recorder: next chord → .binding_captured
    capture_cancel, // recorder dismissed — disarm, or the tap eats the next key
    hud: HudState,
    check_permissions, // replies with three .permission events
    request_permission: PermKind,
    open_settings_pane: PermKind,
    set_accessory_mode: bool, // Dock icon hide/show
    quit_app,
};

// ------------------------------------------------------------------- bridge

/// Cross-thread event ring. P1 owns the implementation (src/platform/module.zig):
/// `post` is thread-safe and never blocks the caller beyond a mutex;
/// `drain` runs on the loop thread. Fast path wakes the loop via a
/// dispatch_async-to-main-queue hop that calls the registered deliver fn;
/// fallback is the repeating poll timer. Capacity overflow drops OLDEST
/// audio_level events first, never hotkey/terminal events, and counts drops.
pub const Bridge = struct {
    pub const capacity = 256;
    pub const DeliverFn = *const fn (ctx: *anyopaque) void;
};

// ---------------------------------------------------------------- telemetry

pub const Stage = enum { record, stt_upload, stt, format, inject, total };

pub const Span = struct {
    stage: Stage,
    start_ms: u64 = 0, // monotonicMs
    end_ms: u64 = 0,
    pub fn dur(self: Span) u64 {
        return self.end_ms -| self.start_ms;
    }
};

pub const SessionSpans = struct {
    spans: [6]Span = .{
        .{ .stage = .record },
        .{ .stage = .stt_upload },
        .{ .stage = .stt },
        .{ .stage = .format },
        .{ .stage = .inject },
        .{ .stage = .total },
    },
    pub fn get(self: *SessionSpans, stage: Stage) *Span {
        return &self.spans[@intFromEnum(stage)];
    }
};

// ------------------------------------------------------------------ session

pub const SessionState = enum {
    idle,
    recording,
    transcribing,
    formatting,
    injecting,
    card, // fallback card showing
    err,
};

// ----------------------------------------------------------------- settings

/// Versioned settings mirror (P2c owns persistence + migrations; this struct
/// is the in-memory shape session/UI read).
pub const Settings = struct {
    pub const schema_version: u32 = 1;

    stt_mode: enum { local, cloud } = .cloud,
    cloud_engine: EngineId = .groq,
    // Accuracy-first default: Groq's own table has large-v3 at 10.3% WER vs
    // turbo's 12%, both far faster than real-time for our clip lengths and
    // the cost delta is fractions of a cent per utterance. Turbo stays in
    // the dropdown for anyone who wants it.
    cloud_model: Buf(64) = Buf(64).init("whisper-large-v3"),
    local_model: Buf(64) = Buf(64).init("small-q5_1"),

    formatter_enabled: bool = true,
    formatter_engine: EngineId = .vercel_gateway,
    formatter_model: Buf(64) = Buf(64).init("openai/gpt-oss-20b"),

    offline_fallback_to_local: bool = true,

    dictation_binding: Binding = .{ .kind = .fn_key },
    paste_last_binding: Binding = .{ .kind = .chord, .key_code = 9, .opt = true, .shift = true }, // ⌥⇧V

    language: Buf(8) = .{},
    /// CoreAudio UID of the chosen microphone. Empty = follow the system
    /// default. A UID and not an AudioDeviceID: ids are reassigned across
    /// reboots and re-plugs, UIDs survive both.
    ///
    /// 128, NOT 64: a USB mic's UID is
    /// `AppleUSBAudioEngine:<maker>:<product>:<serial>:<iface>` and routinely runs
    /// 70-80 bytes. Buf.set truncates SILENTLY, so a 64-byte cap stored a UID that
    /// could never strcmp-match the real device again — the picker would show your
    /// Yeti as selected while capture quietly used the built-in mic, forever.
    mic_device: Buf(128) = .{},
    launch_at_login: bool = false,
    hide_menu_bar_icon: bool = false,
    history_enabled: bool = true,
    onboarding_done: bool = false,
    hud_placement: HudPlacement = .auto,
    dictation_sound: SoundTheme = .pop,
};

/// Where the recording HUD lives. `.auto` = the notch overlay when dictating
/// into a screen with a real camera housing, else the bottom pill; `.notch`
/// forces the overlay onto the notched built-in whenever one exists; `.bottom`
/// always uses the bottom pill. Placement never leaks into HudState — the
/// platform layer resolves it per show.
pub const HudPlacement = enum { auto, notch, bottom };

/// Dictation sound feedback theme (Settings → Behavior). Each theme is a
/// curated (start, stop) pair of macOS system sounds played subtly (low
/// volume) when recording begins/ends; `.off` silences both. The theme →
/// concrete-sound mapping lives in ui.zig; the shim only knows SoundId.
pub const SoundTheme = enum { off, pop, tink, glass };

/// One concrete system sound the platform can play (maps to a name in
/// /System/Library/Sounds inside the shim).
pub const SoundId = enum { pop, bottle, tink, blow, glass, purr };

// ------------------------------------------------------------------ history

pub const HistoryRecord = struct {
    ts_ms: i64, // wall clock (nowMs)
    duration_ms: u32 = 0,
    words: u32 = 0,
    engine: EngineId = .groq,
    outcome: InjectOutcome = .injected,
    app_bundle_id: Buf(128) = .{},
    spans: SessionSpans = .{},
    /// Owned by the history store's arena.
    text: []const u8 = "",
    raw_text: []const u8 = "",
};

pub const Stats = struct {
    total_words: u64 = 0,
    avg_wpm: u32 = 0,
    day_streak: u32 = 0,
};

// ---------------------------------------------------- Msg contract (main.zig)
//
// main.zig owns `pub const Msg = union(enum)` (markup dispatch needs flat
// tags there). It MUST include these variants with EXACTLY these payloads —
// phases compile against them:
//
//   platform: contracts.PlatformEvent      // Bridge drain delivers these
//   stt: contracts.SttEvent
//   fmt: contracts.FormatEvent
//   download: contracts.DownloadEvent
//   poll_tick: native_sdk.EffectTimer      // Bridge fallback drain
//   fmt_fetch: native_sdk.EffectResponse   // formatter fx.fetch terminal
//   fmt_line: native_sdk.EffectLine        // formatter fx.fetch stream lines
//   clip: native_sdk.EffectClipboardResult // fx.writeClipboard results
//   file_io: native_sdk.EffectFileResult   // settings/history persistence
//
// plus UI tags (P4) and session-internal tags (P3). UI/state tags unused by
// markup views must be listed in `pub const view_unbound` on Model/Msg.

test "buf semantics" {
    var b = Buf(8).init("hello");
    try std.testing.expectEqualStrings("hello", b.slice());
    b.set("truncated!");
    try std.testing.expectEqual(@as(u16, 8), b.len);
    try std.testing.expect(!b.eql("hello"));
}

test "session spans index by stage" {
    var s = SessionSpans{};
    s.get(.stt).start_ms = 100;
    s.get(.stt).end_ms = 350;
    try std.testing.expectEqual(@as(u64, 250), s.get(.stt).dur());
    try std.testing.expectEqual(Stage.inject, s.spans[4].stage);
}
