//! P4 UI support: helper enums, derived view-row builders, and the cream
//! "paper" design tokens. main.zig owns Model/Msg/update (markup binds Model
//! decls only), so the Model methods the markup binds live there and delegate
//! to the pure builders here. History/stats/downloads render from the real
//! store + engines + platform through the Msg tags; the only synthetic data
//! left is the `seed_history` fixture this file's tests build on.

const std = @import("std");
const native_sdk = @import("native_sdk");
const contracts = @import("contracts.zig");
const theme = @import("theme.zig");

const canvas = native_sdk.canvas;
const EngineId = contracts.EngineId;
const PermKind = contracts.PermKind;
const PermState = contracts.PermState;
const Binding = contracts.Binding;

// ---------------------------------------------------------------- routing

/// Top-level surface the main window shows (single-window model routing:
/// markup binds one window's content, so settings + onboarding are in-window
/// sections gated by an `<if>` on the route).
pub const Route = enum { main, settings, onboarding };

pub const SettingsSection = enum { transcription, formatting, keybinds, behavior };

/// Which anchored dropdown picker is open (only one at a time).
pub const Picker = enum {
    none,
    cloud_engine,
    cloud_model,
    formatter_engine,
    formatter_model,
    mic_device,
};

/// Which binding the keybind recorder is currently capturing for.
pub const Capturing = enum { none, dictation, paste_last };

/// Per-provider "Test key" result state.
pub const TestState = enum { idle, testing, ok, fail };

/// Local model download lifecycle.
pub const DlState = enum { available, downloading, installed };

// -------------------------------------------------------- display naming

/// Human label for an engine id (dropdowns, provider rows, history meta).
pub fn engineName(id: EngineId) []const u8 {
    return switch (id) {
        .groq => "Groq",
        .openai => "OpenAI",
        .mistral => "Mistral",
        .custom_compat => "Custom (OpenAI-compatible)",
        .whispercpp => "Whisper (local)",
        .parakeet => "Parakeet (local)",
        .cerebras => "Cerebras",
        .gemini => "Gemini",
        .vercel_gateway => "Vercel AI Gateway",
    };
}

/// Short label used in the compact history meta line.
pub fn engineShort(id: EngineId) []const u8 {
    return switch (id) {
        .whispercpp => "Whisper",
        .parakeet => "Parakeet",
        .custom_compat => "Custom",
        .vercel_gateway => "Gateway",
        else => engineName(id),
    };
}

// ---------------------------------------------------------- option lists

/// The transcription engines offered in Cloud mode.
// `custom_compat` is intentionally NOT offered here: Settings has no base-URL
// field to configure it, so selecting it could only fail. It stays a valid
// EngineId (usable once a base-URL setting lands) and keeps a key slot.
pub const cloud_engines = [_]EngineId{ .groq, .openai, .mistral };
/// Cleanup-LLM providers. Vercel AI Gateway is the default (one key, gpt-oss
/// auto-routed to Cerebras/Groq with fallback); Groq is the one-key alt.
pub const formatter_engines = [_]EngineId{ .vercel_gateway, .groq, .cerebras, .gemini };
/// Every provider that can hold an API key (the Keys list).
pub const key_providers = [_]EngineId{ .groq, .openai, .mistral, .cerebras, .gemini, .vercel_gateway, .custom_compat };

/// `meta` is the dropdown's second breath: speed tier + $/1M-token pricing
/// ("fastest · $0.07 in / $0.30 out per 1M"). Shown in the menu items only —
/// the closed select stays just the short name.
pub const ModelInfo = struct { id: []const u8, name: []const u8, meta: []const u8 = "" };

/// STT model ids offered per cloud engine (seed catalog).
pub fn cloudModels(id: EngineId) []const ModelInfo {
    return switch (id) {
        .groq => &.{
            .{ .id = "whisper-large-v3-turbo", .name = "Whisper Large v3 Turbo" },
            .{ .id = "whisper-large-v3", .name = "Whisper Large v3" },
        },
        .openai => &.{
            .{ .id = "gpt-4o-transcribe", .name = "GPT-4o Transcribe" },
            .{ .id = "gpt-4o-mini-transcribe", .name = "GPT-4o mini Transcribe" },
            .{ .id = "whisper-1", .name = "Whisper v1" },
        },
        .mistral => &.{.{ .id = "voxtral-mini-transcribe-2", .name = "Voxtral Mini Transcribe 2" }},
        .custom_compat => &.{.{ .id = "custom", .name = "Custom model" }},
        else => &.{},
    };
}

pub fn formatterModels(id: EngineId) []const ModelInfo {
    return switch (id) {
        // Gateway prices are provider LIST prices (zero markup), verified
        // against vercel.com/ai-gateway/models July 2026. Curated for this
        // job (short in/out, latency-king): small + fast first, one quality
        // and one premium pick for the spread. Follow-on: pull live pricing
        // from GET /v1/models/{creator}/{model}/endpoints instead.
        .vercel_gateway => &.{
            .{ .id = "openai/gpt-oss-20b", .name = "GPT-OSS 20B", .meta = "fastest · $0.07 in / $0.30 out per 1M" },
            .{ .id = "meta/llama-3.1-8b", .name = "Llama 3.1 8B", .meta = "fastest · small · $0.05 in / $0.08 out per 1M" },
            .{ .id = "amazon/nova-micro", .name = "Nova Micro", .meta = "fast · tiny · $0.04 in / $0.14 out per 1M" },
            .{ .id = "mistral/ministral-3b", .name = "Ministral 3B", .meta = "cheap · tiny · $0.10 in / $0.10 out per 1M" },
            .{ .id = "google/gemini-2.5-flash-lite", .name = "Gemini 2.5 Flash Lite", .meta = "cheap · $0.10 in / $0.40 out per 1M" },
            .{ .id = "alibaba/qwen-3-14b", .name = "Qwen3 14B", .meta = "balanced · $0.12 in / $0.24 out per 1M" },
            .{ .id = "openai/gpt-oss-120b", .name = "GPT-OSS 120B", .meta = "quality · $0.15 in / $0.60 out per 1M" },
            .{ .id = "anthropic/claude-haiku-4.5", .name = "Claude Haiku 4.5", .meta = "premium · $1.00 in / $5.00 out per 1M" },
        },
        .groq => &.{
            .{ .id = "llama-3.1-8b-instant", .name = "Llama 3.1 8B Instant" },
            .{ .id = "gpt-oss-20b", .name = "GPT-OSS 20B" },
        },
        .cerebras => &.{.{ .id = "gpt-oss-120b", .name = "GPT-OSS 120B" }},
        .gemini => &.{
            .{ .id = "gemini-3.1-flash-lite", .name = "Gemini 3.1 Flash-Lite" },
            .{ .id = "gemini-2.5-flash-lite", .name = "Gemini 2.5 Flash-Lite" },
        },
        .custom_compat => &.{.{ .id = "custom", .name = "Custom model" }},
        else => &.{},
    };
}

/// Resolve a model id to its display name within an engine's catalog.
pub fn modelName(catalog: []const ModelInfo, id: []const u8) []const u8 {
    for (catalog) |m| {
        if (std.mem.eql(u8, m.id, id)) return m.name;
    }
    return id; // unknown id: show it raw rather than nothing
}

// --------------------------------------------------------- local models

pub const LocalModelInfo = struct { id: []const u8, name: []const u8, size: []const u8, tier: []const u8, family: []const u8 };

pub const local_models = [_]LocalModelInfo{
    .{ .id = "large-v3-turbo-q5_0", .name = "Whisper · Quality", .size = "574 MB", .tier = "large-v3-turbo", .family = "Whisper" },
    .{ .id = "small-q5_1", .name = "Whisper · Balanced", .size = "190 MB", .tier = "small", .family = "Whisper" },
    .{ .id = "base.en-q5_1", .name = "Whisper · Light", .size = "60 MB", .tier = "base.en", .family = "Whisper" },
    .{ .id = "parakeet-tdt-0.6b-v2-int8", .name = "Parakeet · Fast", .size = "460 MB", .tier = "TDT 0.6B v2", .family = "Parakeet" },
};

/// Friendly name ("Quality"/"Balanced"/"Light") for a local model registry id.
pub fn localModelName(id: []const u8) []const u8 {
    for (local_models) |m| {
        if (std.mem.eql(u8, m.id, id)) return m.name;
    }
    return id;
}

// ------------------------------------------------------------ history rows

/// One dictation the main-window history list renders. The live app fills these
/// from the history store; a fresh install has none ("No dictations yet").
pub const HistEntry = struct {
    id: u32,
    group: []const u8, // day-group header label ("Today", "Yesterday", "July 6")
    time: []const u8,
    text: []const u8,
    app: []const u8,
    words: u32,
    engine: EngineId,
    deleted: bool = false,
};

/// One rendered history row: either a day-group header or an entry. The
/// markup renders the `<if r.is_header>` / `<else>` arms in one flat `for`.
pub const HistRow = struct {
    key: u32,
    is_header: bool,
    group: []const u8 = "",
    id: u32 = 0,
    text: []const u8 = "",
    time: []const u8 = "",
    meta: []const u8 = "",
};

/// Build the flat interleaved header+entry list from the (non-deleted) seed
/// entries, inserting a header row whenever the day-group changes.
pub fn buildHistoryRows(entries: []const HistEntry, arena: std.mem.Allocator) []const HistRow {
    var rows: std.ArrayList(HistRow) = .empty;
    var last_group: []const u8 = "";
    var key: u32 = 1;
    for (entries) |e| {
        if (e.deleted) continue;
        if (!std.mem.eql(u8, e.group, last_group)) {
            rows.append(arena, .{ .key = key, .is_header = true, .group = e.group }) catch return rows.items;
            key += 1;
            last_group = e.group;
        }
        // The frontmost app is not always known (nothing focused, or an app that
        // exposes no name): leading with a bare "·" reads as a missing field.
        const meta = if (e.app.len == 0)
            std.fmt.allocPrint(arena, "{d} words · {s}", .{ e.words, engineShort(e.engine) }) catch ""
        else
            std.fmt.allocPrint(arena, "{s} · {d} words · {s}", .{ e.app, e.words, engineShort(e.engine) }) catch "";
        rows.append(arena, .{
            .key = key,
            .is_header = false,
            .id = e.id,
            .text = e.text,
            .time = e.time,
            .meta = meta,
        }) catch return rows.items;
        key += 1;
    }
    return rows.toOwnedSlice(arena) catch rows.items;
}

pub fn hasEntries(entries: []const HistEntry) bool {
    for (entries) |e| {
        if (!e.deleted) return true;
    }
    return false;
}

// ------------------------------------------- owned history (real dictations)

/// One recorded dictation the Model actually OWNS (fixed bufs, no borrowed
/// slices — transcript text is copied in at record/load time). Rendering
/// derives the day-group and clock labels from `ts_ms` each frame, so "Today"
/// honestly becomes "Yesterday" after midnight.
pub const HistEntryOwned = struct {
    id: u32 = 0,
    ts_ms: i64 = 0,
    text: contracts.Buf(2048) = .{},
    app: contracts.Buf(128) = .{},
    engine: EngineId = .groq,
    words: u32 = 0,
};

// libc localtime — the only correct way to get the user's wall-clock day/time
// (DST + timezone). macOS struct tm layout.
const CTm = extern struct {
    tm_sec: c_int,
    tm_min: c_int,
    tm_hour: c_int,
    tm_mday: c_int,
    tm_mon: c_int,
    tm_year: c_int,
    tm_wday: c_int,
    tm_yday: c_int,
    tm_isdst: c_int,
    tm_gmtoff: c_long,
    tm_zone: ?[*:0]const u8,
};
extern "c" fn localtime_r(timep: *const c_long, result: *CTm) ?*CTm;

fn localTm(ts_ms: i64) CTm {
    var secs: c_long = @intCast(@divFloor(ts_ms, 1000));
    var tm: CTm = std.mem.zeroes(CTm);
    _ = localtime_r(&secs, &tm);
    return tm;
}

/// Local-calendar day ordinal for a wall-clock timestamp: shift the UTC epoch
/// seconds by the zone offset localtime reports FOR THAT INSTANT (DST-correct),
/// then count whole days.
pub fn localDayOrdinal(ts_ms: i64, gmtoff_s: i64) i64 {
    return @divFloor(@divFloor(ts_ms, 1000) + gmtoff_s, std.time.s_per_day);
}

/// Pure label-selection seam (unit-tested independent of the machine TZ):
/// 0 days back → Today, 1 → Yesterday, else the date label.
pub fn dayLabelKind(entry_day: i64, today: i64) enum { today, yesterday, date } {
    const back = today - entry_day;
    if (back <= 0) return .today; // future-stamped entries group as Today
    if (back == 1) return .yesterday;
    return .date;
}

const month_abbrev = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// Day-group header for an entry, relative to `now_ms` ("Today" / "Yesterday"
/// / "Jul 11"). Arena-allocated where dynamic.
pub fn historyGroupLabel(arena: std.mem.Allocator, ts_ms: i64, now_ms: i64) []const u8 {
    const etm = localTm(ts_ms);
    const ntm = localTm(now_ms);
    const eday = localDayOrdinal(ts_ms, @intCast(etm.tm_gmtoff));
    const nday = localDayOrdinal(now_ms, @intCast(ntm.tm_gmtoff));
    return switch (dayLabelKind(eday, nday)) {
        .today => "Today",
        .yesterday => "Yesterday",
        .date => std.fmt.allocPrint(arena, "{s} {d}", .{
            month_abbrev[@intCast(@mod(etm.tm_mon, 12))],
            @as(u32, @intCast(@max(etm.tm_mday, 1))),
        }) catch "Earlier",
    };
}

/// 12-hour wall-clock label ("9:46 PM") for an entry timestamp.
pub fn clockLabel(arena: std.mem.Allocator, ts_ms: i64) []const u8 {
    const tm = localTm(ts_ms);
    const h24: u32 = @intCast(@mod(tm.tm_hour, 24));
    const h12: u32 = if (h24 % 12 == 0) 12 else h24 % 12;
    const suffix = if (h24 < 12) "AM" else "PM";
    return std.fmt.allocPrint(arena, "{d}:{d:0>2} {s}", .{ h12, @as(u32, @intCast(@mod(tm.tm_min, 60))), suffix }) catch "";
}

/// Flatten a transcript for a history row. Formatted dictations can be
/// MULTI-LINE (lists, code blocks) — rendered raw they overflow the row and
/// overlap their neighbors — so every whitespace run (including newlines)
/// collapses to a single space and the row wraps the result.
///
/// `max_bytes` caps the length, cutting on a UTF-8 boundary and appending an
/// ellipsis. Callers that want the transcript in FULL pass its own length,
/// which can never truncate.
pub fn previewText(arena: std.mem.Allocator, full: []const u8, max_bytes: usize) []const u8 {
    var out = arena.alloc(u8, @min(full.len, max_bytes) + "…".len) catch return full;
    var n: usize = 0;
    var in_ws = false;
    var truncated = false;
    for (full) |c| {
        const ws = c == ' ' or c == '\t' or c == '\n' or c == '\r';
        if (ws) {
            in_ws = n > 0; // leading whitespace drops entirely
            continue;
        }
        if (in_ws) {
            if (n + 2 > max_bytes) {
                truncated = true;
                break;
            }
            out[n] = ' ';
            n += 1;
            in_ws = false;
        }
        if (n + 1 > max_bytes) {
            truncated = true;
            break;
        }
        out[n] = c;
        n += 1;
    }
    // Drop a dangling multi-byte UTF-8 sequence. This runs UNCONDITIONALLY, not
    // only when we truncated: the stored transcript can already have been cut
    // mid-codepoint by the entry buffer upstream, and rendering those orphan bytes
    // put a tofu box at the end of long dictations.
    var p = n;
    while (p > 0 and (out[p - 1] & 0xC0) == 0x80) p -= 1; // scan continuations
    if (p > 0 and out[p - 1] >= 0xC0) {
        const lead = out[p - 1];
        const expect: usize = if (lead >= 0xF0) 4 else if (lead >= 0xE0) 3 else 2;
        if (n - (p - 1) != expect) n = p - 1; // incomplete — remove it
    }
    if (truncated) {
        @memcpy(out[n .. n + "…".len], "…");
        n += "…".len;
    }
    return out[0..n];
}

/// Bridge an owned entry into the borrowed view shape buildHistoryRows eats.
/// The text/app slices point into the owned entry — valid for the frame.
pub fn ownedToView(e: *const HistEntryOwned, arena: std.mem.Allocator, now_ms: i64) HistEntry {
    return .{
        .id = e.id,
        .group = historyGroupLabel(arena, e.ts_ms, now_ms),
        .time = clockLabel(arena, e.ts_ms),
        // No cap: the row shows the WHOLE transcript, wrapped over as many lines
        // as it needs. Whitespace runs still collapse so a multi-line formatted
        // dictation (lists, code) reads as one flowing paragraph instead of
        // blowing the row apart.
        .text = previewText(arena, e.text.slice(), e.text.slice().len),
        .app = e.app.slice(),
        .words = e.words,
        .engine = e.engine,
    };
}

// ---------------------------------------------------- derived view rows

pub const SectionTab = struct { id: SettingsSection, name: []const u8, selected: bool };

pub fn sectionTabs(current: SettingsSection, arena: std.mem.Allocator) []const SectionTab {
    const defs = [_]struct { id: SettingsSection, name: []const u8 }{
        .{ .id = .transcription, .name = "Transcription" },
        .{ .id = .formatting, .name = "Formatting" },
        .{ .id = .keybinds, .name = "Keybinds" },
        .{ .id = .behavior, .name = "Behavior" },
    };
    const out = arena.alloc(SectionTab, defs.len) catch return &.{};
    for (defs, 0..) |d, i| out[i] = .{ .id = d.id, .name = d.name, .selected = d.id == current };
    return out;
}

pub const EngineOption = struct { id: EngineId, name: []const u8, selected: bool };

pub fn engineOptions(list: []const EngineId, current: EngineId, arena: std.mem.Allocator) []const EngineOption {
    const out = arena.alloc(EngineOption, list.len) catch return &.{};
    for (list, 0..) |id, i| out[i] = .{ .id = id, .name = engineName(id), .selected = id == current };
    return out;
}

pub const ModelOption = struct { id: []const u8, name: []const u8, selected: bool };

pub fn modelOptions(catalog: []const ModelInfo, current: []const u8, arena: std.mem.Allocator) []const ModelOption {
    const out = arena.alloc(ModelOption, catalog.len) catch return &.{};
    for (catalog, 0..) |m, i| {
        // Menu rows carry the tier + pricing meta; the closed select (via
        // modelName) stays just the short name.
        const label = if (m.meta.len > 0)
            std.fmt.allocPrint(arena, "{s}  —  {s}", .{ m.name, m.meta }) catch m.name
        else
            m.name;
        out[i] = .{ .id = m.id, .name = label, .selected = std.mem.eql(u8, m.id, current) };
    }
    return out;
}

/// Settings → Behavior "Recording indicator" toggle-group: where the HUD
/// shows while dictating (auto-detect the notch, force it, or bottom pill).
pub const HudPlacementOption = struct { id: contracts.HudPlacement, name: []const u8, selected: bool };

pub fn hudPlacementName(p: contracts.HudPlacement) []const u8 {
    return switch (p) {
        .auto => "Auto",
        .notch => "Notch",
        .bottom => "Bottom",
    };
}

pub fn hudPlacementOptions(current: contracts.HudPlacement, arena: std.mem.Allocator) []const HudPlacementOption {
    const all = [_]contracts.HudPlacement{ .auto, .notch, .bottom };
    const out = arena.alloc(HudPlacementOption, all.len) catch return &.{};
    for (all, 0..) |p, i| out[i] = .{ .id = p, .name = hudPlacementName(p), .selected = p == current };
    return out;
}

// ------------------------------------------------------- microphone input

/// A row in the microphone picker. `id` is the CoreAudio UID; the empty id is
/// the "System default" entry, which is always offered and always first.
pub const MicOption = struct { id: []const u8, name: []const u8, selected: bool };

pub const system_default_mic = "System default";

/// "System default" plus every attached input. `current` is settings.mic_device.
///
/// A device that was picked and has since been UNPLUGGED still gets a row (named
/// with what we persisted, marked selected) — dropping it would silently reset the
/// selection to default and hide the fact that the chosen mic is gone.
pub fn micOptions(devices: []const MicDevice, current: []const u8, arena: std.mem.Allocator) []const MicOption {
    var missing = current.len > 0;
    for (devices) |d| {
        if (std.mem.eql(u8, d.uid, current)) missing = false;
    }
    const n = 1 + devices.len + @as(usize, if (missing) 1 else 0);
    const out = arena.alloc(MicOption, n) catch return &.{};
    out[0] = .{ .id = "", .name = system_default_mic, .selected = current.len == 0 };
    for (devices, 0..) |d, i| {
        out[i + 1] = .{ .id = d.uid, .name = d.name, .selected = std.mem.eql(u8, d.uid, current) };
    }
    if (missing) out[n - 1] = .{ .id = current, .name = "Selected mic (unplugged)", .selected = true };
    return out;
}

/// Borrowed view of one input device (the Model owns the Bufs).
pub const MicDevice = struct { uid: []const u8, name: []const u8 };

/// The name to show for the CURRENT pick, for the closed picker.
pub fn micName(devices: []const MicDevice, current: []const u8) []const u8 {
    if (current.len == 0) return system_default_mic;
    for (devices) |d| {
        if (std.mem.eql(u8, d.uid, current)) return d.name;
    }
    return "Selected mic (unplugged)";
}

/// Settings → Behavior "Dictation sounds": each theme pairs a start blip with
/// a lower/softer stop blip so on/off read differently by ear. All are macOS
/// system sounds, played subtly (sound.zig's feedback_volume).
pub const SoundThemeOption = struct { id: contracts.SoundTheme, name: []const u8, selected: bool };

pub fn soundThemeName(t: contracts.SoundTheme) []const u8 {
    return switch (t) {
        .off => "Off",
        .pop => "Pop",
        .tink => "Tink",
        .glass => "Glass",
    };
}

/// The sound that marks recording START for a theme (null = silent).
pub fn soundStart(t: contracts.SoundTheme) ?contracts.SoundId {
    return switch (t) {
        .off => null,
        .pop => .pop,
        .tink => .tink,
        .glass => .glass,
    };
}

/// The sound that marks recording END (finish or cancel) for a theme.
pub fn soundStop(t: contracts.SoundTheme) ?contracts.SoundId {
    return switch (t) {
        .off => null,
        .pop => .bottle,
        .tink => .blow,
        .glass => .purr,
    };
}

/// Human one-liner for an engine failure — what the HUD error dropdown shows.
/// Raw provider payloads (JSON error bodies) must never reach the user; the
/// typed EngineErrorKind + engine name carry everything a person needs.
pub fn humanEngineError(e: contracts.EngineError, buf: []u8) []const u8 {
    const name = engineName(e.engine);
    return switch (e.kind) {
        .auth => std.fmt.bufPrint(buf, "Invalid {s} API key — update it in Settings", .{name}) catch "Invalid API key — update it in Settings",
        .rate_limited => std.fmt.bufPrint(buf, "{s} rate limit reached — try again shortly", .{name}) catch "Rate limit reached — try again shortly",
        .network => "No connection — check your internet and try again",
        .server => std.fmt.bufPrint(buf, "{s} is having trouble — try again", .{name}) catch "The provider is having trouble — try again",
        .bad_request => std.fmt.bufPrint(buf, "{s} couldn't process that audio — try again", .{name}) catch "Couldn't process that audio — try again",
        .decode => std.fmt.bufPrint(buf, "Unexpected reply from {s} — try again", .{name}) catch "Unexpected reply — try again",
        .model_missing => "Local model not downloaded — get it in Settings",
        .unsupported => std.fmt.bufPrint(buf, "{s} can't do that — pick another provider", .{name}) catch "Not supported — pick another provider",
        .cancelled => "Cancelled",
        .internal => "Something went wrong — try again",
    };
}

pub fn soundThemeOptions(current: contracts.SoundTheme, arena: std.mem.Allocator) []const SoundThemeOption {
    const all = [_]contracts.SoundTheme{ .off, .pop, .tink, .glass };
    const out = arena.alloc(SoundThemeOption, all.len) catch return &.{};
    for (all, 0..) |t, i| out[i] = .{ .id = t, .name = soundThemeName(t), .selected = t == current };
    return out;
}

// (The separate on-device chip picker was merged into `localDlRows` — the model
// list now carries both selection and install state, so there's one source of
// truth instead of a picker + a manager showing the same three models.)

// --------------------------------------------------------- provider rows

pub const KeyState = struct {
    saved: bool = false,
    last4: contracts.Buf(4) = .{},
    test_state: TestState = .idle,
};

pub const ProviderRow = struct {
    id: EngineId,
    name: []const u8,
    saved: bool,
    masked: []const u8, // "••••" style (ASCII dots) tail, or "Not set"
    editing: bool,
    test_label: []const u8,
    test_ok: bool,
    test_fail: bool,
    testing: bool,
};

fn testLabel(s: TestState) []const u8 {
    return switch (s) {
        .idle => "",
        .testing => "Testing…",
        .ok => "Valid key",
        .fail => "Invalid key",
    };
}

/// `open` is whether the key editor is actually open; without it the default
/// `edit` provider (groq) would render a permanently-expanded editor.
pub fn providerRows(states: []const KeyState, editing: EngineId, open: bool, arena: std.mem.Allocator) []const ProviderRow {
    const out = arena.alloc(ProviderRow, key_providers.len) catch return &.{};
    for (key_providers, 0..) |id, i| {
        const st = states[i];
        const masked = if (st.saved)
            (std.fmt.allocPrint(arena, "....{s}", .{st.last4.slice()}) catch "....")
        else
            "Not set";
        out[i] = .{
            .id = id,
            .name = engineName(id),
            .saved = st.saved,
            .masked = masked,
            .editing = open and id == editing,
            .test_label = testLabel(st.test_state),
            .test_ok = st.test_state == .ok,
            .test_fail = st.test_state == .fail,
            .testing = st.test_state == .testing,
        };
    }
    return out;
}

/// Index of a provider within `key_providers` (parallel to the KeyState array).
pub fn providerIndex(id: EngineId) usize {
    for (key_providers, 0..) |p, i| {
        if (p == id) return i;
    }
    return 0;
}

// --------------------------------------------------- local download rows

pub const LocalDlRow = struct {
    id: []const u8,
    name: []const u8,
    size: []const u8,
    installed: bool,
    downloading: bool,
    available: bool,
    pct: f32,
    pct_label: []const u8,
    /// settings.local_model points at this row.
    selected: bool,
    /// Selected AND on disk — i.e. the model Local mode will ACTUALLY use.
    /// Only this drives the checkmark and the "Selected" badge: a fresh install
    /// points at a model nobody has downloaded yet, and badging that row
    /// "Selected" claims a live choice that would fail the moment you dictate.
    active: bool,
    /// Selection glyph for the row (filled check when selected, else a ring).
    icon: []const u8,
    /// This row's uninstall confirm is armed — show "Delete {size}?" instead of
    /// the plain "Installed" tail.
    confirming: bool,
};

/// One unified list for the Local view: each model's selection state AND its
/// install state, so "which model" and "is it downloaded" read as one thing.
/// `current` is the selected local-model id (settings.local_model); `confirm` is
/// the index of the row awaiting delete confirmation, if any.
pub fn localDlRows(states: [local_models.len]DlState, pcts: [local_models.len]f32, current: []const u8, confirm: ?usize, arena: std.mem.Allocator) []const LocalDlRow {
    const out = arena.alloc(LocalDlRow, local_models.len) catch return &.{};
    for (local_models, 0..) |m, i| {
        const pct = pcts[i];
        const is_sel = std.mem.eql(u8, m.id, current);
        out[i] = .{
            .id = m.id,
            .name = m.name,
            .size = m.size,
            .installed = states[i] == .installed,
            .downloading = states[i] == .downloading,
            .available = states[i] == .available,
            .pct = pct,
            .pct_label = std.fmt.allocPrint(arena, "{d}%", .{@as(u32, @intFromFloat(@round(pct * 100.0)))}) catch "",
            .selected = is_sel,
            .active = is_sel and states[i] == .installed,
            .icon = if (is_sel) "check-circle" else "circle-dot",
            .confirming = confirm == i,
        };
    }
    return out;
}

// ------------------------------------------------------- binding labels

/// ASCII-word label for a binding (never symbol glyphs — ⌘/⌥/⇧ are outside the
/// bundled face and would render as tofu; the markup font-coverage guard
/// rejects them). "Fn", or "Option Shift V".
pub fn bindingLabel(b: Binding, arena: std.mem.Allocator) []const u8 {
    if (b.kind == .fn_key) return "Fn / Globe";
    var parts: std.ArrayList([]const u8) = .empty;
    if (b.ctrl) parts.append(arena, "Control") catch {};
    if (b.opt) parts.append(arena, "Option") catch {};
    if (b.shift) parts.append(arena, "Shift") catch {};
    if (b.cmd) parts.append(arena, "Command") catch {};
    parts.append(arena, keyName(b.key_code)) catch {};
    return std.mem.join(arena, " ", parts.items) catch keyName(b.key_code);
}

/// Minimal kVK_* → label map for the keys our default bindings use.
fn keyName(key_code: u16) []const u8 {
    return switch (key_code) {
        9 => "V",
        49 => "Space",
        else => "Key",
    };
}

// ------------------------------------------------------- onboarding steps

pub const PermStep = struct {
    kind: PermKind,
    title: []const u8,
    desc: []const u8,
    granted: bool,
    denied: bool,
    state_label: []const u8,
};

fn permStateLabel(s: PermState) []const u8 {
    return switch (s) {
        .unknown => "Not requested",
        .denied => "Denied",
        .granted => "Granted",
    };
}

pub fn permSteps(states: [3]PermState, arena: std.mem.Allocator) []const PermStep {
    const defs = [_]struct { kind: PermKind, title: []const u8, desc: []const u8 }{
        .{ .kind = .microphone, .title = "Microphone", .desc = "Capture your voice while you hold the dictation key." },
        .{ .kind = .accessibility, .title = "Accessibility", .desc = "Insert the finished text into whatever app you're using." },
        .{ .kind = .input_monitoring, .title = "Input Monitoring", .desc = "Detect the Fn / Globe key press that starts dictation." },
    };
    const out = arena.alloc(PermStep, defs.len) catch return &.{};
    for (defs, 0..) |d, i| out[i] = .{
        .kind = d.kind,
        .title = d.title,
        .desc = d.desc,
        .granted = states[i] == .granted,
        .denied = states[i] == .denied,
        .state_label = permStateLabel(states[i]),
    };
    return out;
}

// -------------------------------------------------------------- tokens

fn col(t: theme.Rgba) canvas.Color {
    return canvas.Color.rgba(t.r, t.g, t.b, t.a);
}

/// The cream "paper" theme: cream canvas, ink text, muted captions, soft
/// radii, oversized display numerals for the stat rail. Fixed (does not follow
/// system dark mode) — Shriflow's main surfaces are always the paper theme.
pub fn paperTokens() canvas.DesignTokens {
    var t = canvas.DesignTokens.theme(.{ .color_scheme = .light });
    t.colors.background = col(theme.canvas_bg);
    t.colors.surface = col(theme.surface);
    t.colors.surface_subtle = col(theme.surface_subtle);
    t.colors.surface_pressed = col(theme.hairline);
    t.colors.text = col(theme.ink);
    t.colors.text_muted = col(theme.muted);
    t.colors.border = col(theme.hairline);
    t.colors.accent = col(theme.accent);
    t.colors.accent_text = col(theme.canvas_bg);
    t.colors.destructive = col(theme.hud_error);
    t.colors.focus_ring = col(theme.muted);
    t.colors.disabled = col(theme.surface_subtle);
    // Soft paper radii on the 8-pt-ish grid.
    t.radius = .{ .sm = 8, .md = 10, .lg = 14, .xl = 18 };
    // Hero numerals for the stat rail; slightly tighter heading rung.
    t.typography.heading_size = 26;
    t.typography.display_size = 42;
    return t;
}

// A synthetic history sample — TEST-ONLY (the shipping Model starts empty and
// fills from the history store). Exercises the header/entry row builder.
const seed_history = [_]HistEntry{
    .{ .id = 1, .group = "Today", .time = "2:45 PM", .text = "Let's ship the cream theme today and wire up the stat rail.", .app = "Chrome", .words = 11, .engine = .groq },
    .{ .id = 2, .group = "Today", .time = "1:12 PM", .text = "Reminder to review the pull request before the standup.", .app = "Slack", .words = 9, .engine = .groq },
    .{ .id = 3, .group = "Today", .time = "10:03 AM", .text = "Draft the release notes for version zero point one.", .app = "Notes", .words = 9, .engine = .whispercpp },
    .{ .id = 4, .group = "Yesterday", .time = "6:30 PM", .text = "The onboarding flow needs three permission steps.", .app = "Cursor", .words = 7, .engine = .groq },
    .{ .id = 5, .group = "Yesterday", .time = "4:15 PM", .text = "Move the settings window into a secondary panel.", .app = "Mail", .words = 8, .engine = .groq },
    .{ .id = 6, .group = "July 6", .time = "9:00 AM", .text = "Kick off the platform integration work this week.", .app = "Chrome", .words = 8, .engine = .groq },
    .{ .id = 7, .group = "July 6", .time = "8:41 AM", .text = "Buy oat milk and coffee filters on the way home.", .app = "Notes", .words = 10, .engine = .whispercpp },
};

test "history rows insert group headers" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const rows = buildHistoryRows(&seed_history, arena_state.allocator());
    // First row is the "Today" header.
    try std.testing.expect(rows[0].is_header);
    try std.testing.expectEqualStrings("Today", rows[0].group);
    // Three day-groups in the seed data → three header rows.
    var headers: usize = 0;
    for (rows) |r| {
        if (r.is_header) headers += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), headers);
}

test "deleted entries drop out and can empty a group" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var entries = seed_history;
    for (&entries) |*e| {
        if (!std.mem.eql(u8, e.group, "July 6")) e.deleted = true;
    }
    const rows = buildHistoryRows(&entries, arena_state.allocator());
    for (rows) |r| {
        if (r.is_header) try std.testing.expectEqualStrings("July 6", r.group);
    }
    try std.testing.expect(hasEntries(&entries));
}

test "day label kind: today / yesterday / date (pure, TZ-independent)" {
    try std.testing.expectEqual(.today, dayLabelKind(20_000, 20_000));
    try std.testing.expectEqual(.yesterday, dayLabelKind(19_999, 20_000));
    try std.testing.expectEqual(.date, dayLabelKind(19_998, 20_000));
    try std.testing.expectEqual(.today, dayLabelKind(20_001, 20_000)); // future-stamped
}

test "local day ordinal shifts by the zone offset" {
    // 1000 s before midnight UTC: still the previous day at UTC, already the
    // next day at +2000 s of offset.
    const ts_ms: i64 = (86_400 - 1000) * 1000;
    try std.testing.expectEqual(@as(i64, 0), localDayOrdinal(ts_ms, 0));
    try std.testing.expectEqual(@as(i64, 1), localDayOrdinal(ts_ms, 2000));
    try std.testing.expectEqual(@as(i64, 0), localDayOrdinal(0, 0));
}

test "previewText: multi-line transcripts collapse to one bounded line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // List-formatted dictation → single line, single spaces, no newlines.
    const multi = "Three tasks today:\n\n- fix the bug\n- ship the app\n- write `injectFinal` docs";
    const p = previewText(a, multi, 140);
    try std.testing.expect(std.mem.indexOfScalar(u8, p, '\n') == null);
    try std.testing.expectEqualStrings("Three tasks today: - fix the bug - ship the app - write `injectFinal` docs", p);

    // Short text passes through untouched; long text truncates with an ellipsis.
    try std.testing.expectEqualStrings("hi there", previewText(a, "hi   there", 140));
    const long = previewText(a, "a" ** 200, 140);
    try std.testing.expectEqual(@as(usize, 140 + "…".len), long.len);
    try std.testing.expect(std.mem.endsWith(u8, long, "…"));

    // Truncation never splits a multi-byte char (é = 2 bytes at the cut).
    const utf8 = previewText(a, "ab\u{00E9}\u{00E9}", 3);
    try std.testing.expect(std.unicode.utf8ValidateSlice(utf8));
    try std.testing.expect(std.mem.endsWith(u8, utf8, "…"));
}

test "ownedToView bridges an owned entry into a renderable row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const now_ms: i64 = 1_752_240_000_000; // some 2025 wall-clock instant
    var e = HistEntryOwned{ .id = 7, .ts_ms = now_ms, .words = 4, .engine = .groq };
    e.text.set("ship the notch hud");
    e.app.set("com.apple.TextEdit");

    const view = ownedToView(&e, a, now_ms);
    try std.testing.expectEqualStrings("Today", view.group); // same instant → Today
    try std.testing.expectEqualStrings("ship the notch hud", view.text);
    try std.testing.expect(view.time.len >= 6); // "H:MM AM"
    const rows = buildHistoryRows(&.{view}, a);
    try std.testing.expectEqual(@as(usize, 2), rows.len); // header + entry
    try std.testing.expect(rows[0].is_header);
    try std.testing.expectEqualStrings("com.apple.TextEdit · 4 words · Groq", rows[1].meta);
}

test "history meta drops the app segment when the app is unknown" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const view = HistEntry{ .id = 1, .group = "Today", .time = "9:41 AM", .text = "hello", .app = "", .words = 4, .engine = .groq };
    const rows = buildHistoryRows(&.{view}, a);
    try std.testing.expectEqualStrings("4 words · Groq", rows[1].meta); // not "· 4 words · Groq"
}

test "engine errors read as human sentences, never raw payloads" {
    var buf: [160]u8 = undefined;
    const auth = humanEngineError(.{ .kind = .auth, .engine = .groq, .http_status = 401, .detail = contracts.Buf(160).init("{\"error\":{\"message\":\"Invalid API Key\"}}") }, &buf);
    try std.testing.expectEqualStrings("Invalid Groq API key — update it in Settings", auth);
    try std.testing.expect(std.mem.indexOf(u8, auth, "{") == null); // no JSON leaks

    try std.testing.expectEqualStrings(
        "No connection — check your internet and try again",
        humanEngineError(.{ .kind = .network, .engine = .openai }, &buf),
    );
    try std.testing.expectEqualStrings(
        "Local model not downloaded — get it in Settings",
        humanEngineError(.{ .kind = .model_missing, .engine = .whispercpp }, &buf),
    );
    const rate = humanEngineError(.{ .kind = .rate_limited, .engine = .vercel_gateway }, &buf);
    try std.testing.expect(std.mem.indexOf(u8, rate, "rate limit") != null);
}

test "gateway formatter catalog: spread of small/fast models, pricing on every row" {
    const cat = formatterModels(.vercel_gateway);
    try std.testing.expect(cat.len >= 8);
    // The default (Settings.formatter_model) must stay the catalog head —
    // firstFormatterModel picks [0] when the provider changes.
    try std.testing.expectEqualStrings("openai/gpt-oss-20b", cat[0].id);
    for (cat) |m| {
        try std.testing.expect(m.meta.len > 0); // every row carries tier + pricing
        try std.testing.expect(std.mem.indexOf(u8, m.meta, "$") != null);
        try std.testing.expect(std.mem.indexOf(u8, m.meta, "per 1M") != null);
        try std.testing.expect(m.id.len <= 64); // fits contracts.Buf(64)
    }
    // The dropdown rows compose name + meta; the closed select stays short.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const opts = modelOptions(cat, "openai/gpt-oss-20b", arena_state.allocator());
    try std.testing.expect(std.mem.indexOf(u8, opts[1].name, "$0.05 in / $0.08 out") != null);
    try std.testing.expectEqualStrings("GPT-OSS 20B", modelName(cat, "openai/gpt-oss-20b"));
}

test "mic options always offer System default and mark the current pick" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const devices = [_]MicDevice{
        .{ .uid = "BuiltInMicrophoneDevice", .name = "MacBook Pro Microphone" },
        .{ .uid = "AppleUSBAudioEngine:Blue:Yeti", .name = "Yeti Stereo Microphone" },
    };

    // Nothing chosen → System default is the selection.
    const def = micOptions(&devices, "", a);
    try std.testing.expectEqual(@as(usize, 3), def.len);
    try std.testing.expectEqualStrings(system_default_mic, def[0].name);
    try std.testing.expect(def[0].selected);
    try std.testing.expect(!def[1].selected);
    try std.testing.expectEqualStrings(system_default_mic, micName(&devices, ""));

    // A specific mic chosen → that row is selected, default is not.
    const yeti = micOptions(&devices, "AppleUSBAudioEngine:Blue:Yeti", a);
    try std.testing.expect(!yeti[0].selected);
    try std.testing.expect(yeti[2].selected);
    try std.testing.expectEqualStrings("Yeti Stereo Microphone", micName(&devices, "AppleUSBAudioEngine:Blue:Yeti"));
}

test "a real USB mic UID survives the round-trip without being cut" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The actual CoreAudio UID shape for a USB mic — 70+ bytes. At Buf(64) this
    // was silently truncated, so the UID we stored could never strcmp-match the
    // real device again: the picker showed the Yeti as selected while capture
    // quietly kept using the built-in mic.
    const yeti_uid = "AppleUSBAudioEngine:Blue Microphones:Yeti Stereo Microphone:797_2019/06/12:1,2";
    try std.testing.expect(yeti_uid.len > 64);

    var stored = contracts.Buf(128).init(yeti_uid);
    try std.testing.expectEqualStrings(yeti_uid, stored.slice()); // no silent cut

    const devices = [_]MicDevice{.{ .uid = yeti_uid, .name = "Yeti Stereo Microphone" }};
    const opts = micOptions(&devices, stored.slice(), a);
    try std.testing.expectEqual(@as(usize, 2), opts.len); // default + the Yeti, no phantom "unplugged" row
    try std.testing.expect(opts[1].selected);
    try std.testing.expectEqualStrings("Yeti Stereo Microphone", micName(&devices, stored.slice()));
}

test "a transcript cut mid-codepoint upstream never renders orphan bytes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    // The stored entry buffer can cut the text mid-UTF-8 (a long dictation hits the
    // Buf cap). previewText no longer truncates, so its repair has to run anyway —
    // otherwise those orphan bytes render as a tofu box at the end of the row.
    const cut = "hello world\xE2\x80"; // a dangling 2-of-3 bytes of "…"
    const out = previewText(a, cut, cut.len);
    try std.testing.expectEqualStrings("hello world", out);
    try std.testing.expect(std.unicode.utf8ValidateSlice(out));

    // A COMPLETE trailing multi-byte char is still kept intact.
    const whole = "caf\u{00E9}";
    try std.testing.expectEqualStrings(whole, previewText(a, whole, whole.len));
}

test "a mic that was unplugged still shows, rather than silently reverting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const devices = [_]MicDevice{.{ .uid = "BuiltInMicrophoneDevice", .name = "MacBook Pro Microphone" }};

    // The Yeti is gone, but it is still the user's choice — say so instead of
    // quietly snapping the picker back to "System default" as if they never picked.
    const opts = micOptions(&devices, "AppleUSBAudioEngine:Blue:Yeti", a);
    try std.testing.expectEqual(@as(usize, 3), opts.len); // default + built-in + the missing one
    try std.testing.expect(!opts[0].selected);
    try std.testing.expect(opts[2].selected);
    try std.testing.expectEqualStrings("Selected mic (unplugged)", opts[2].name);
}

test "hud placement options mark the current choice" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const opts = hudPlacementOptions(.notch, arena_state.allocator());
    try std.testing.expectEqual(@as(usize, 3), opts.len);
    try std.testing.expectEqualStrings("Auto", opts[0].name);
    try std.testing.expect(!opts[0].selected);
    try std.testing.expect(opts[1].selected); // Notch
    try std.testing.expectEqualStrings("Bottom", opts[2].name);
}

test "provider rows mask saved keys and mark the edited one" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var states = [_]KeyState{.{}} ** key_providers.len;
    states[0] = .{ .saved = true, .last4 = contracts.Buf(4).init("a96b"), .test_state = .ok };
    const rows = providerRows(&states, .openai, true, arena_state.allocator());
    try std.testing.expectEqual(EngineId.groq, rows[0].id);
    try std.testing.expectEqualStrings("....a96b", rows[0].masked);
    try std.testing.expect(rows[0].test_ok);
    // openai is index 1 in key_providers and is the one being edited.
    try std.testing.expect(rows[1].editing);
    try std.testing.expectEqualStrings("Not set", rows[1].masked);

    // Editor closed → no row claims to be under edit, not even the default one.
    const shut = providerRows(&states, .openai, false, arena_state.allocator());
    for (shut) |r| try std.testing.expect(!r.editing);
}

test "local rows carry selection and install state together" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var states: [local_models.len]DlState = @splat(.available);
    var pcts: [local_models.len]f32 = @splat(0);
    states[0] = .installed;
    pcts[0] = 1;
    states[1] = .downloading;
    pcts[1] = 0.42;

    const rows = localDlRows(states, pcts, local_models[1].id, null, arena_state.allocator());
    try std.testing.expectEqual(local_models.len, rows.len);

    try std.testing.expect(rows[0].installed);
    try std.testing.expect(!rows[0].selected);
    try std.testing.expect(rows[1].downloading);
    try std.testing.expect(rows[1].selected); // the current pick
    try std.testing.expectEqualStrings("42%", rows[1].pct_label);
    try std.testing.expect(rows[2].available);

    // No confirm armed → no row offers to delete itself.
    for (rows) |r| try std.testing.expect(!r.confirming);
}

test "delete confirm arms exactly one row" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const states: [local_models.len]DlState = @splat(.installed);
    const pcts: [local_models.len]f32 = @splat(1);
    const armed = local_models.len - 1; // the last row asked to be uninstalled

    const rows = localDlRows(states, pcts, local_models[1].id, armed, arena_state.allocator());
    for (rows, 0..) |r, i| {
        try std.testing.expectEqual(i == armed, r.confirming);
    }
    // Arming a delete never disturbs selection or install state.
    try std.testing.expect(rows[1].selected);
    try std.testing.expect(rows[armed].installed);
}

test "binding labels stay ASCII (no tofu glyphs)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("Fn / Globe", bindingLabel(.{ .kind = .fn_key }, a));
    const chord = bindingLabel(.{ .kind = .chord, .key_code = 9, .opt = true, .shift = true }, a);
    try std.testing.expectEqualStrings("Option Shift V", chord);
    for (chord) |c| try std.testing.expect(c < 128);
}

test "paper tokens are cream, not white" {
    const t = paperTokens();
    // canvas_bg #FAF9F6 → red channel ~0.98, clearly not pure white surface.
    try std.testing.expect(t.colors.background.r > 0.95);
    try std.testing.expect(t.colors.background.b < t.colors.background.r); // warmer than blue
    try std.testing.expectEqual(@as(f32, 42), t.typography.display_size);
}
