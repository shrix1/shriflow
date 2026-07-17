//! Shriflow app root: Model, Msg, update.
//! The view lives in `app.native` (main window, settings, onboarding); the
//! tray lives in the `status_item` below. The Model starts empty/honest (no
//! seed history, 0 stats, no models installed) and fills from the real
//! store/engines/platform through the Msg tags below.
//!
//! Contract discipline (other phases merge against this file): every contract
//! Msg variant + its update arm is preserved (.platform/.stt/.fmt/.download/
//! .poll_tick/.fmt_fetch/.fmt_line/.clip/.file_io), plus the effects/boot
//! wiring. UI tags are additive.

const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");

pub const contracts = @import("contracts.zig");
pub const session = @import("session.zig");
pub const ui = @import("ui.zig");

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const canvas = native_sdk.canvas;
const geometry = native_sdk.geometry;
const EngineId = contracts.EngineId;
const PermKind = contracts.PermKind;

const window_width: f32 = 960;
const window_height: f32 = 640;

const app_permissions = [_][]const u8{ native_sdk.security.permission_command, native_sdk.security.permission_view };
const shell_views = [_]native_sdk.ShellView{
    .{ .label = contracts.main_canvas_label, .kind = .gpu_surface, .fill = true, .role = "Shriflow main view", .accessibility_label = "Shriflow", .gpu_backend = .metal, .gpu_pixel_format = .bgra8_unorm, .gpu_present_mode = .timer, .gpu_alpha_mode = .@"opaque", .gpu_color_space = .srgb, .gpu_vsync = true },
};
const shell_windows = [_]native_sdk.ShellWindow{.{
    .label = "main",
    .title = "Shriflow",
    .width = window_width,
    .height = window_height,
    .min_width = 720,
    .min_height = 480,
    .restore_state = false,
    .views = &shell_views,
}};
const shell_scene: native_sdk.ShellConfig = .{ .windows = &shell_windows };

// ------------------------------------------------------------ effect keys

const poll_timer_key: u64 = 1; // repeating Bridge/engine-bus drain
const clip_key: u64 = 3;
const settings_file_key: u64 = 4; // async settings.json save
const history_file_key: u64 = 5; // async history.jsonl save (distinct: can overlap)

// --------------------------------------------------- P3 runtime singletons
// The platform (event tap, mic, HUD, Bridge — worker threads), the engine
// result bus, and the per-utterance session live for the whole process and
// have stable addresses, so they are file-scope singletons, NOT Model fields
// (the Model is rebuilt every frame; g_session's audio buffer is ~3 MB).
var g_platform: session.platform.Platform = .{};
var g_bus: session.EngineBus = .{};
var g_session: session.Session = .{};

/// In-memory API-key cache, keyed by provider index (ui.providerIndex). M1
/// populates it when the user saves a key; Keychain load-at-boot is a
/// documented follow-on (needs a *Runtime, not reachable from update()).
var g_keys: [ui.key_providers.len]contracts.Buf(256) = @splat(.{});

/// The most-recent finalized transcript — what "paste last transcript" (⌥⇧V)
/// and the tray "Copy last transcript" replay. Set on every completed dictation.
var g_last_text: contracts.Buf(4096) = .{};

/// Long-lived, thread-safe allocator engines keep worker/context state in.
const engine_gpa = std.heap.smp_allocator;

/// Resolved ~/Library/Application Support/Shriflow/models — filled by the
/// boot-time install scan and reused by the model downloader. Empty until
/// resolved; a resolve failure just leaves downloads/scan unavailable.
var g_models_dir_buf: [1024]u8 = undefined;
var g_models_dir: []const u8 = "";

/// Per-model cooperative cancel tokens for in-flight downloads (the download
/// worker holds a stable pointer to one for the life of the transfer).
var g_dl_cancels: [ui.local_models.len]session.stt.models.CancelToken = @splat(.{});

// ------------------------------ persistence (settings / history / Keychain)
// Settings load synchronously at boot (they drive the initial route/bindings)
// and save asynchronously via fx.writeFile on every change. History's source
// of truth is the JSONL byte mirror below — exactly the file's content; the
// Model's visible ring + stats are DERIVED from it on every change, so the
// display always matches disk and delete/clear need no tombstones.
const history_cap = 200; // visible ring (full history stays in the JSONL)
const hist_bytes_cap = 512 * 1024; // < the 1 MiB fx.writeFile cap
var g_keychain: session.platform.keychain.Runtime = .{};
var g_settings_path_buf: [1024]u8 = undefined;
var g_settings_path: []const u8 = "";
var g_history_path_buf: [1024]u8 = undefined;
var g_history_path: []const u8 = "";
var g_hist_bytes: [hist_bytes_cap]u8 = undefined;
var g_hist_len: usize = 0;
// A save issued while the previous same-key write is still running comes back
// `.rejected` — the LATEST state isn't on disk. These flags re-issue it from
// the 15 ms drive tick (bounded retry cadence; the model is already current).
var g_settings_dirty = false;
var g_history_dirty = false;

// ------------------------------------------------------------------ model

/// A fresh install has NO keys configured (the in-memory `g_keys` cache is
/// empty), so the settings Keys list reflects that honestly — every provider
/// shows "add a key" until the user saves one. (Was a demo seed that falsely
/// claimed keys were already saved, contradicting Test.)
const default_key_states = [_]ui.KeyState{.{}} ** ui.key_providers.len;

pub const Msg = union(enum) {
    // --- navigation ---
    open_settings,
    close_settings,
    open_onboarding,
    select_section: ui.SettingsSection,
    goto_formatter_key, // "Add key" → the key editor, preselected for the formatter provider

    // --- transcription: mode + pickers ---
    set_mode_cloud,
    set_mode_local,
    toggle_cloud_engine,
    toggle_cloud_model,
    close_picker,
    pick_cloud_engine: EngineId,
    pick_cloud_model: []const u8,
    pick_local_model: []const u8,
    download_model: []const u8,
    ask_delete_model: []const u8, // trash pressed → arm the row's confirm
    cancel_delete, // Cancel pressed
    delete_model: []const u8, // confirmed → uninstall for real

    // --- formatting ---
    toggle_formatter_engine,
    toggle_formatter_model,
    pick_formatter_engine: EngineId,
    pick_formatter_model: []const u8,
    toggle_formatter_enabled,

    // --- behavior ---
    toggle_launch_login,
    toggle_hide_menu_bar_icon,
    toggle_mic_picker,
    pick_mic_device: []const u8,
    toggle_history,
    toggle_offline_fallback,
    set_hud_placement: contracts.HudPlacement,
    set_dictation_sound: contracts.SoundTheme,
    clear_history,

    // --- API keys ---
    edit_key: EngineId,
    cancel_key_edit,
    key_input: canvas.TextInputEvent,
    save_key,
    test_key: EngineId,

    // --- keybinds recorder ---
    capture_dictation,
    capture_paste_last,
    cancel_capture,

    // --- history row actions ---
    copy_entry: u32,
    delete_entry: u32,

    // --- onboarding ---
    onboarding_finish,
    open_perm: PermKind,
    recheck_perms,
    playground_input: canvas.TextInputEvent,

    // --- tray / command-bar only (mapped in on_command; not in markup) ---
    show_main,
    start_dictation,
    copy_last,
    quit_app,

    // --- contract variants (contracts.zig "Msg contract") — P1/P2/P3 fill arms ---
    platform: contracts.PlatformEvent,
    stt: contracts.SttEvent,
    fmt: contracts.FormatEvent,
    download: contracts.DownloadEvent,
    poll_tick: native_sdk.EffectTimer,
    fmt_fetch: native_sdk.EffectResponse,
    fmt_line: native_sdk.EffectLine,
    clip: native_sdk.EffectClipboardResult,
    file_io: native_sdk.EffectFileResult,

    // Tags not reached from markup (tray commands, timer/effect terminals,
    // and the wave-1 contract arms) — declared so `native check`'s
    // model-contract step stays quiet.
    pub const view_unbound = .{
        "show_main", "start_dictation", "copy_last", "quit_app",
        "platform",  "stt",             "fmt",       "download",
        "poll_tick", "fmt_fetch",       "fmt_line",  "clip",
        "file_io",
    };
};

pub const Model = struct {
    // routing / transient UI state
    route: ui.Route = .main,
    settings_section: ui.SettingsSection = .transcription,
    open_picker: ui.Picker = .none,
    capturing: ui.Capturing = .none,

    // settings mirror + live stats (the history store folds real dictations in;
    // a fresh install is 0/0/0 until the first dictation lands)
    settings: contracts.Settings = .{},
    stats: contracts.Stats = .{},

    // dictation history — the visible ring, derived from the JSONL mirror
    // (g_hist_bytes) by buildHistory. Empty on a fresh install ("No
    // dictations yet"); chronological in storage, rendered newest-first.
    history: [history_cap]ui.HistEntryOwned = @splat(.{}),
    history_len: usize = 0,

    // API keys (seed)
    key_states: [ui.key_providers.len]ui.KeyState = default_key_states,
    key_edit: EngineId = .groq,
    /// Is the inline key editor open? The row you pressed Edit on expands;
    /// without this the default provider would always look like it was being edited.
    key_editing: bool = false,
    key_draft: canvas.TextBuffer(256) = .{}, // modern sk-proj-… keys exceed 128

    // local model manager — honest "not installed" for every model until boot()'s
    // real install scan sets state; downloads report real progress, never fake.
    dl_state: [ui.local_models.len]ui.DlState = @splat(.available),
    dl_pct: [ui.local_models.len]f32 = @splat(0),
    // Uninstall is two-step (a 574 MB re-download is too costly to risk a mis-tap):
    // the index of the row whose "Delete?" confirm is armed. At most one at a time,
    // and cleared whenever the user navigates away from the list.
    confirm_delete: ?usize = null,

    // Attached audio inputs, refreshed when Settings opens (CoreAudio is polled,
    // not subscribed — a mic plugged in while Settings is already open shows up
    // the next time you come back to it).
    mics: [session.platform.mic.max_input_devices]session.platform.mic.InputDevice = @splat(.{ .uid = .{}, .name = .{} }),
    mic_count: usize = 0,

    // onboarding: unknown until boot()'s check_permissions reports real TCC state
    perms: [3]contracts.PermState = .{ .unknown, .unknown, .unknown },
    // flips on the FIRST .permission event, so permsBroken never fires on the
    // boot-instant .unknown placeholders
    perms_checked: bool = false,
    playground: canvas.TextBuffer(256) = .{},

    // preserved P0 wiring
    boot_ticks: i64 = 0,
    session_state: contracts.SessionState = .idle,
    clock: native_sdk.Clock = .system,

    // State the markup reads only THROUGH Model methods (routeMain, secX,
    // totalWords, historyRows, providerRows, …) or only from update/effects —
    // the field/iterable itself is never a direct binding, so it is declared
    // here to keep `native check --strict` quiet.
    pub const view_unbound = .{
        "route",         "settings_section",       "open_picker",    "capturing",
        "settings",      "stats",                  "history",        "history_len",
        "key_states",    "key_edit",               "key_editing",    "key_draft",
        "dl_state",      "dl_pct",                 "confirm_delete", "perms",
        "perms_checked", "playground",             "session_state",  "clock",
        "boot_ticks",
        // Read by update()/applyDownload, never rendered directly (the view uses
        // the per-row `active` flag and the selectedLocalMissing banner instead).
           "selectedLocalInstalled",
        // The device list is reached through micOptions()/micName(), never iterated raw.
        "mics",           "mic_count",
    };

    // -------- routing predicates --------
    pub fn routeMain(m: *const Model) bool {
        return m.route == .main;
    }
    pub fn routeSettings(m: *const Model) bool {
        return m.route == .settings;
    }
    pub fn routeOnboarding(m: *const Model) bool {
        return m.route == .onboarding;
    }

    // -------- history + stats --------
    pub fn hasHistory(m: *const Model) bool {
        return m.history_len > 0;
    }
    pub fn historyRows(m: *const Model, arena: std.mem.Allocator) []const ui.HistRow {
        // Newest-first: walk the chronological ring backwards, deriving the
        // day-group/time labels from each entry's timestamp NOW (so "Today"
        // rolls over honestly at midnight).
        const now_ms = native_sdk.nowMs();
        const views = arena.alloc(ui.HistEntry, m.history_len) catch return &.{};
        for (0..m.history_len) |i| {
            views[i] = ui.ownedToView(&m.history[m.history_len - 1 - i], arena, now_ms);
        }
        return ui.buildHistoryRows(views, arena);
    }
    pub fn totalWords(m: *const Model) u64 {
        return m.stats.total_words;
    }
    pub fn avgWpm(m: *const Model) u32 {
        return m.stats.avg_wpm;
    }
    pub fn dayStreak(m: *const Model) u32 {
        return m.stats.day_streak;
    }

    // -------- settings: section tabs --------
    pub fn sectionTabs(m: *const Model, arena: std.mem.Allocator) []const ui.SectionTab {
        return ui.sectionTabs(m.settings_section, arena);
    }
    pub fn secTranscription(m: *const Model) bool {
        return m.settings_section == .transcription;
    }
    pub fn secFormatting(m: *const Model) bool {
        return m.settings_section == .formatting;
    }
    pub fn secKeybinds(m: *const Model) bool {
        return m.settings_section == .keybinds;
    }
    pub fn secBehavior(m: *const Model) bool {
        return m.settings_section == .behavior;
    }

    // -------- transcription: mode + current selections --------
    pub fn isCloud(m: *const Model) bool {
        return m.settings.stt_mode == .cloud;
    }
    pub fn isLocal(m: *const Model) bool {
        return m.settings.stt_mode == .local;
    }
    pub fn cloudEngineName(m: *const Model) []const u8 {
        return ui.engineName(m.settings.cloud_engine);
    }
    pub fn cloudModelName(m: *const Model) []const u8 {
        return ui.modelName(ui.cloudModels(m.settings.cloud_engine), m.settings.cloud_model.slice());
    }

    // -------- transcription: option lists --------
    pub fn cloudEngineOptions(m: *const Model, arena: std.mem.Allocator) []const ui.EngineOption {
        return ui.engineOptions(&ui.cloud_engines, m.settings.cloud_engine, arena);
    }
    pub fn cloudModelOptions(m: *const Model, arena: std.mem.Allocator) []const ui.ModelOption {
        return ui.modelOptions(ui.cloudModels(m.settings.cloud_engine), m.settings.cloud_model.slice(), arena);
    }
    /// The unified Local model list: each row carries selection + install state.
    pub fn localDlRows(m: *const Model, arena: std.mem.Allocator) []const ui.LocalDlRow {
        return ui.localDlRows(m.dl_state, m.dl_pct, m.settings.local_model.slice(), m.confirm_delete, arena);
    }

    // -------- "what's active" summary + local readiness --------
    /// One-line summary of exactly what transcription is set to right now, shown
    /// at the top of the Transcription tab so the selection is never ambiguous.
    pub fn activeSttSummary(m: *const Model, arena: std.mem.Allocator) []const u8 {
        if (m.settings.stt_mode == .cloud) {
            return std.fmt.allocPrint(arena, "Cloud · {s} · {s}", .{ ui.engineName(m.settings.cloud_engine), m.cloudModelName() }) catch "Cloud";
        }
        return std.fmt.allocPrint(arena, "Local · {s}", .{ui.localModelName(m.settings.local_model.slice())}) catch "Local";
    }
    pub fn selectedLocalName(m: *const Model) []const u8 {
        return ui.localModelName(m.settings.local_model.slice());
    }
    /// True when Local mode is on but the chosen on-device model isn't downloaded
    /// — so we can warn "download it to use Local".
    pub fn selectedLocalMissing(m: *const Model) bool {
        if (m.settings.stt_mode != .local) return false;
        return !m.selectedLocalInstalled();
    }
    /// Is the selected on-device model actually on disk? Mode-independent — a
    /// local model can be staged while Cloud is the active mode.
    pub fn selectedLocalInstalled(m: *const Model) bool {
        const i = localIndex(m.settings.local_model.slice()) orelse return false;
        return m.dl_state[i] == .installed;
    }

    // -------- formatting --------
    pub fn formatterEngineName(m: *const Model) []const u8 {
        return ui.engineName(m.settings.formatter_engine);
    }
    pub fn formatterModelName(m: *const Model) []const u8 {
        return ui.modelName(ui.formatterModels(m.settings.formatter_engine), m.settings.formatter_model.slice());
    }
    pub fn formatterEngineOptions(m: *const Model, arena: std.mem.Allocator) []const ui.EngineOption {
        return ui.engineOptions(&ui.formatter_engines, m.settings.formatter_engine, arena);
    }
    pub fn formatterModelOptions(m: *const Model, arena: std.mem.Allocator) []const ui.ModelOption {
        return ui.modelOptions(ui.formatterModels(m.settings.formatter_engine), m.settings.formatter_model.slice(), arena);
    }
    pub fn formatterEnabled(m: *const Model) bool {
        return m.settings.formatter_enabled;
    }

    // -------- pickers open state --------
    pub fn pkCloudEngine(m: *const Model) bool {
        return m.open_picker == .cloud_engine;
    }
    pub fn pkCloudModel(m: *const Model) bool {
        return m.open_picker == .cloud_model;
    }
    pub fn pkFormatterEngine(m: *const Model) bool {
        return m.open_picker == .formatter_engine;
    }
    pub fn pkFormatterModel(m: *const Model) bool {
        return m.open_picker == .formatter_model;
    }

    // -------- API keys --------
    pub fn providerRows(m: *const Model, arena: std.mem.Allocator) []const ui.ProviderRow {
        return ui.providerRows(&m.key_states, m.key_edit, m.key_editing, arena);
    }
    pub fn keyDraftText(m: *const Model) []const u8 {
        return m.key_draft.text();
    }
    pub fn keyDraftEmpty(m: *const Model) bool {
        return m.key_draft.text().len == 0;
    }

    // -------- microphone --------
    /// Borrowed view of the attached inputs (the Model owns the backing Bufs).
    fn micList(m: *const Model, arena: std.mem.Allocator) []const ui.MicDevice {
        const out = arena.alloc(ui.MicDevice, m.mic_count) catch return &.{};
        for (0..m.mic_count) |i| {
            out[i] = .{ .uid = m.mics[i].uid.slice(), .name = m.mics[i].name.slice() };
        }
        return out;
    }
    pub fn micOptions(m: *const Model, arena: std.mem.Allocator) []const ui.MicOption {
        return ui.micOptions(m.micList(arena), m.settings.mic_device.slice(), arena);
    }
    pub fn micName(m: *const Model, arena: std.mem.Allocator) []const u8 {
        return ui.micName(m.micList(arena), m.settings.mic_device.slice());
    }
    pub fn pkMic(m: *const Model) bool {
        return m.open_picker == .mic_device;
    }

    // -------- behavior toggles (bound as `checked=`) --------
    pub fn launchAtLogin(m: *const Model) bool {
        return m.settings.launch_at_login;
    }
    pub fn hideMenuBarIcon(m: *const Model) bool {
        return m.settings.hide_menu_bar_icon;
    }
    pub fn historyEnabled(m: *const Model) bool {
        return m.settings.history_enabled;
    }
    pub fn offlineFallback(m: *const Model) bool {
        return m.settings.offline_fallback_to_local;
    }

    // -------- keybinds --------
    pub fn dictationLabel(m: *const Model, arena: std.mem.Allocator) []const u8 {
        return ui.bindingLabel(m.settings.dictation_binding, arena);
    }
    pub fn pasteLastLabel(m: *const Model, arena: std.mem.Allocator) []const u8 {
        return ui.bindingLabel(m.settings.paste_last_binding, arena);
    }
    pub fn capturingDictation(m: *const Model) bool {
        return m.capturing == .dictation;
    }
    pub fn capturingPasteLast(m: *const Model) bool {
        return m.capturing == .paste_last;
    }

    // -------- onboarding --------
    pub fn permSteps(m: *const Model, arena: std.mem.Allocator) []const ui.PermStep {
        return ui.permSteps(m.perms, arena);
    }
    pub fn playgroundText(m: *const Model) []const u8 {
        return m.playground.text();
    }
    /// Drives the onboarding stepper: how many of the three permissions are
    /// granted (0..3). The stepper marks that many steps complete.
    pub fn grantedCount(m: *const Model) usize {
        var n: usize = 0;
        for (m.perms) |p| {
            if (p == .granted) n += 1;
        }
        return n;
    }

    // -------- behavior: recording indicator placement --------
    pub fn hudPlacementOptions(m: *const Model, arena: std.mem.Allocator) []const ui.HudPlacementOption {
        return ui.hudPlacementOptions(m.settings.hud_placement, arena);
    }

    // -------- behavior: dictation sound feedback --------
    pub fn soundThemeOptions(m: *const Model, arena: std.mem.Allocator) []const ui.SoundThemeOption {
        return ui.soundThemeOptions(m.settings.dictation_sound, arena);
    }

    // -------- permissions: regression guidance --------
    /// Setup finished once, but a permission is no longer granted. The classic
    /// cause: any rebuild/update changes an ad-hoc code signature, and macOS
    /// silently drops the Mic/Accessibility/Input-Monitoring grants — the
    /// event tap dies and every keyboard feature (dictation key, the keybind
    /// recorder, Esc, paste-last) stops, with zero feedback. This drives the
    /// warning banners on the main window and in Settings → Keybinds.
    pub fn permsBroken(m: *const Model) bool {
        if (!m.settings.onboarding_done or !m.perms_checked) return false;
        for (m.perms) |p| {
            if (p != .granted) return true;
        }
        return false;
    }

    // -------- formatting: key guidance --------
    /// Formatting is ON but its provider has no saved API key — dictations
    /// paste exactly as spoken. Drives the "add your AI key" guidance on the
    /// main window and in Settings → Formatting.
    pub fn formatterKeyMissing(m: *const Model) bool {
        if (!m.settings.formatter_enabled) return false;
        return !m.key_states[ui.providerIndex(m.settings.formatter_engine)].saved;
    }

    // -------- helpers used by update --------
    fn entryText(m: *const Model, id: u32) []const u8 {
        for (m.history[0..m.history_len]) |*e| {
            if (e.id == id) return e.text.slice();
        }
        return "";
    }
    fn entryTs(m: *const Model, id: u32) ?i64 {
        for (m.history[0..m.history_len]) |*e| {
            if (e.id == id) return e.ts_ms;
        }
        return null;
    }
};

const App = native_sdk.UiApp(Model, Msg);
const Effects = App.Effects;

fn permIndex(kind: PermKind) usize {
    return switch (kind) {
        .microphone => 0,
        .accessibility => 1,
        .input_monitoring => 2,
    };
}

fn localIndex(id: []const u8) ?usize {
    for (ui.local_models, 0..) |m, i| {
        if (std.mem.eql(u8, m.id, id)) return i;
    }
    return null;
}

/// Resolve (once) the models directory into the static buffer. No-op on failure
/// (downloads/scan simply stay unavailable rather than crashing a user path).
fn resolveModelsDir() void {
    if (g_models_dir.len != 0) return;
    const asd = session.stt.models.defaultAppSupportDir(engine_gpa) catch return;
    defer engine_gpa.free(asd);
    const dir = session.stt.models.modelsDir(engine_gpa, asd) catch return;
    defer engine_gpa.free(dir);
    if (dir.len == 0 or dir.len > g_models_dir_buf.len) return;
    @memcpy(g_models_dir_buf[0..dir.len], dir);
    g_models_dir = g_models_dir_buf[0..dir.len];
}

/// Re-read the attached audio inputs. CoreAudio is polled, not subscribed, so
/// this runs when Settings (or the picker) opens rather than continuously — a mic
/// plugged in mid-session appears the next time the user looks.
fn refreshMics(model: *Model) void {
    model.mic_count = session.platform.mic.listDevices(&model.mics);
}

/// Boot-time install scan: mark every local model whose file is actually on
/// disk (at the exact registry size) as installed — honest state from the first
/// frame, no fake "installed". Cheap synchronous stat on the loop thread.
fn scanInstalledModels(model: *Model) void {
    resolveModelsDir();
    if (g_models_dir.len == 0) return;
    var threaded = std.Io.Threaded.init(engine_gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for (ui.local_models, 0..) |lm, i| {
        const info = session.stt.models.byId(lm.id) orelse continue;
        if (session.stt.models.isInstalled(io, engine_gpa, g_models_dir, info)) {
            model.dl_state[i] = .installed;
            model.dl_pct[i] = 1;
        }
    }
}

/// Kick off a REAL model download on a worker thread (P2b `models.download`),
/// which streams progress/terminal `DownloadEvent`s into `g_bus` (stamped seq 0)
/// that `handleEngine` folds into the manager rows. Marks the row downloading
/// synchronously; reverts to available if the worker can't start.
fn startModelDownload(model: *Model, id: []const u8) void {
    const i = localIndex(id) orelse return;
    if (model.dl_state[i] == .downloading) return; // already in flight — no double-spawn
    model.dl_state[i] = .downloading;
    model.dl_pct[i] = 0;
    if (@import("builtin").is_test) return; // never touch the network in unit tests
    resolveModelsDir();
    if (g_models_dir.len == 0) {
        model.dl_state[i] = .available; // no models dir → nothing to download into
        return;
    }
    // Safe reset: the .downloading guard above means no worker for slot i is
    // live, so this plain store races nothing.
    g_dl_cancels[i] = .{}; // fresh cancel token for this attempt
    // Registry literal (static lifetime): the worker holds the id for minutes.
    const worker_id = ui.local_models[i].id;
    const th = std.Thread.spawn(.{}, session.stt.models.download, .{
        engine_gpa, g_models_dir, worker_id, g_bus.dlSink(), &g_dl_cancels[i],
    }) catch {
        model.dl_state[i] = .available;
        return;
    };
    th.detach();
}

/// Uninstall a local model, reverting its row to the honest not-installed state.
/// Only flips the row once the file is actually gone — a failed delete leaves the
/// row saying "Installed", because it still is.
fn deleteLocalModel(model: *Model, id: []const u8) void {
    const i = localIndex(id) orelse return;
    if (model.dl_state[i] == .downloading) return; // in flight — not deletable
    model.confirm_delete = null;
    if (!uninstallModel(i)) return;
    model.dl_state[i] = .available;
    model.dl_pct[i] = 0;
}

/// The effectful half of an uninstall: delete the file (plus any stale `.part`)
/// and evict the model from RAM if the whisper context happens to be warm on it.
/// Returns false when the file couldn't be removed. A no-op under test — the
/// update-loop tests exercise the state transition, never real I/O.
///
/// The eviction is the subtle part. `ensureLoaded` short-circuits on a matching
/// model id BEFORE it checks the file exists, so a disk-only delete would leave
/// dictation cheerfully transcribing from an in-memory copy of a model the UI now
/// calls "Not installed" — and would hand back none of its ~900 MB.
fn uninstallModel(i: usize) bool {
    if (@import("builtin").is_test) return true;
    resolveModelsDir();
    if (g_models_dir.len == 0) return false; // no models dir → nothing to remove
    // Registry literal (static lifetime): outlives the detached evict thread.
    const id = ui.local_models[i].id;

    var threaded = std.Io.Threaded.init(engine_gpa, .{});
    defer threaded.deinit();
    // A single unlink — cheap on the loop thread, like boot's install scan.
    session.stt.models.deleteModel(threaded.io(), engine_gpa, g_models_dir, id) catch return false;

    // Eviction blocks on the whisper mutex, which an in-flight transcription can
    // hold for seconds — so it must not run on the loop thread. That in-flight
    // transcription still completes correctly (whisper.cpp copies the weights in
    // and holds no fd on the model file); the context is freed once it lets go.
    // Spawn inside each arm: std.Thread.spawn needs the function comptime-known,
    // so the engine can't be picked as a runtime function value.
    switch (session.stt.models.localEngineForModel(id)) {
        .whispercpp => {
            const th = std.Thread.spawn(.{}, session.stt.whispercpp.evictIfLoaded, .{id}) catch return true;
            th.detach();
        },
        .parakeet => {
            const th = std.Thread.spawn(.{}, session.stt.parakeet.evictIfLoaded, .{id}) catch return true;
            th.detach();
        },
        else => {},
    }
    return true;
}

/// Fold one download event into the local-model manager rows. A failed or
/// cancelled download reverts to the honest not-installed state (the `.part`
/// file stays for a later resume) — never a stuck spinner or a fake "installed".
fn applyDownload(model: *Model, fx: *Effects, de: contracts.DownloadEvent) void {
    const i = localIndex(de.model.slice()) orelse return;
    if (de.err != null) {
        model.dl_state[i] = .available;
        model.dl_pct[i] = 0;
        return;
    }
    model.dl_pct[i] = @as(f32, @floatFromInt(de.pct)) / 100.0;
    model.dl_state[i] = if (de.done) .installed else .downloading;

    // Heal a dead selection: if the model we're pointed at still isn't on disk,
    // the one that just finished becomes the selection. Downloading a model is
    // an unambiguous "I want to use this", and leaving the pointer on an absent
    // model would keep Local mode broken (and the warning banner up) even though
    // a usable model is now installed. A VALID selection is never overridden.
    // Mode-independent on purpose: you can stage a local model while on Cloud.
    if (de.done and !model.selectedLocalInstalled()) {
        model.settings.local_model = contracts.Buf(64).init(ui.local_models[i].id);
        persistSettings(model, fx);
    }
}

fn firstCloudModel(engine: EngineId) contracts.Buf(64) {
    const cat = ui.cloudModels(engine);
    if (cat.len > 0) return contracts.Buf(64).init(cat[0].id);
    return .{};
}
fn firstFormatterModel(engine: EngineId) contracts.Buf(64) {
    const cat = ui.formatterModels(engine);
    if (cat.len > 0) return contracts.Buf(64).init(cat[0].id);
    return .{};
}

// ==================================================== persistence wiring
// LOAD is synchronous in boot() (cheap <512 KB reads; the loaded settings
// drive the initial route + the binding/placement pushes). SAVE is async
// fx.writeFile from update arms — never blocks the loop.

/// Resolve (once) settings.json / history.jsonl paths into the static bufs.
/// No-op on failure — the app just runs non-persistent rather than crashing.
fn resolvePaths() void {
    if (g_settings_path.len != 0) return;
    const asd = session.stt.models.defaultAppSupportDir(engine_gpa) catch return;
    defer engine_gpa.free(asd);
    const sp = session.settings_store.settingsPath(engine_gpa, asd) catch return;
    defer engine_gpa.free(sp);
    const hp = session.history.historyPath(engine_gpa, asd) catch return;
    defer engine_gpa.free(hp);
    if (sp.len == 0 or sp.len > g_settings_path_buf.len) return;
    if (hp.len == 0 or hp.len > g_history_path_buf.len) return;
    @memcpy(g_settings_path_buf[0..sp.len], sp);
    @memcpy(g_history_path_buf[0..hp.len], hp);
    g_settings_path = g_settings_path_buf[0..sp.len];
    g_history_path = g_history_path_buf[0..hp.len];
}

/// Whole-file read into `buf`; null on absence/oversize/error (all mean
/// "start fresh" — the file self-heals on the next save).
fn readWholeFile(path: []const u8, buf: []u8) ?[]u8 {
    if (path.len == 0) return null;
    var threaded = std.Io.Threaded.init(engine_gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const dir = std.Io.Dir.cwd();
    const st = dir.statFile(io, path, .{}) catch return null;
    const size = std.math.cast(usize, st.size) orelse return null;
    if (size > buf.len) return null;
    var f = dir.openFile(io, path, .{ .mode = .read_only }) catch return null;
    defer f.close(io);
    const n = f.readPositionalAll(io, buf[0..size], 0) catch return null;
    return buf[0..n];
}

/// Load settings.json (defensive parse — a missing/corrupt file yields
/// defaults) and gate the initial route on the PERSISTED onboarding flag.
fn loadSettings(model: *Model) void {
    var buf: [16 * 1024]u8 = undefined;
    if (readWholeFile(g_settings_path, &buf)) |bytes| {
        model.settings = session.settings_store.deserialize(engine_gpa, bytes);
    }
    model.route = if (model.settings.onboarding_done) .main else .onboarding;
}

/// Rebuild the in-memory key cache + the settings-list "saved ••••1a2b" state
/// from the Keychain, one generic-password item per provider. Not-found and
/// read errors both leave the provider honestly unsaved.
fn hydrateKeychain(model: *Model) void {
    const store = session.keys.Store(session.platform.keychain.Runtime){ .runtime = &g_keychain };
    for (ui.key_providers, 0..) |p, i| {
        var buf: [256]u8 = undefined;
        const got = store.get(p, &buf) catch {
            std.log.warn("keychain read failed for {s}", .{@tagName(p)});
            continue;
        } orelse continue;
        if (got.len == 0) continue;
        g_keys[i] = contracts.Buf(256).init(got);
        const tail = got[got.len - @min(got.len, 4) ..];
        model.key_states[i] = .{ .saved = true, .last4 = contracts.Buf(4).init(tail), .test_state = .idle };
    }
}

/// Load history.jsonl into the byte mirror, then derive the ring + stats.
fn loadHistory(model: *Model) void {
    if (readWholeFile(g_history_path, &g_hist_bytes)) |bytes| {
        g_hist_len = bytes.len;
        // A crash-torn file can end mid-line. The parser skips the torn tail,
        // but the mirror must not KEEP it — the next append would memcpy a new
        // record straight onto it, merging both into one malformed line.
        // Truncate to the last complete line.
        if (g_hist_len > 0 and g_hist_bytes[g_hist_len - 1] != '\n') {
            g_hist_len = if (std.mem.lastIndexOfScalar(u8, g_hist_bytes[0..g_hist_len], '\n')) |nl| nl + 1 else 0;
        }
    }
    buildHistory(model, g_hist_bytes[0..g_hist_len]);
}

/// Derive the visible ring + stats from JSONL bytes (the single source of
/// truth). Malformed/torn lines are skipped. Stats STREAM over every line
/// (no fixed row cap — a capped buffer silently froze total_words once the
/// file outgrew it); the visible ring full-parses only the newest
/// `history_cap` lines via a modulo slice-ring (no per-line shifting — the
/// old evict-by-memmove cost O(n·cap) on the loop thread at paste time).
/// `pub` so tests can exercise the real render path without fx or a session.
pub fn buildHistory(model: *Model, jsonl: []const u8) void {
    model.history_len = 0;

    // Pass 1 — stream every line's numeric row into the store's StatsBuilder
    // and remember the newest `history_cap` line SLICES (into `jsonl`, stable
    // for this call) for the display ring.
    var sb = session.history.StatsBuilder{};
    var tail: [history_cap][]const u8 = undefined;
    var valid: usize = 0;
    var it = std.mem.splitScalar(u8, jsonl, '\n');
    while (it.next()) |line| {
        const row = session.history.parseRow(engine_gpa, line) orelse continue;
        sb.add(row);
        tail[valid % history_cap] = line;
        valid += 1;
    }
    // Pass 2 — day marking needs the final max_day (StatsBuilder contract).
    it = std.mem.splitScalar(u8, jsonl, '\n');
    while (it.next()) |line| {
        const row = session.history.parseRow(engine_gpa, line) orelse continue;
        sb.markDay(session.history.epochDay(row.ts_ms));
    }
    model.stats = sb.finalize();

    // Visible ring — full-parse only the kept tail, oldest-first (un-rotate
    // the modulo ring), ids keyed 1..n for this rebuild.
    const keep = @min(valid, history_cap);
    const first = valid - keep;
    for (0..keep) |i| {
        const e = session.history.parseEntry(engine_gpa, tail[(first + i) % history_cap]) orelse continue;
        model.history[model.history_len] = .{
            .id = @intCast(model.history_len + 1),
            .ts_ms = e.row.ts_ms,
            .text = e.text,
            .app = e.app_bundle_id,
            .engine = e.engine,
            .words = e.row.words,
        };
        model.history_len += 1;
    }
}

/// Append one dictation as a JSONL line to the byte mirror (evicting whole
/// oldest lines if the mirror would overflow). Full transcript text goes to
/// the file; the visible ring's 1024-byte display cap is applied on rebuild.
fn appendHistoryLine() void {
    const rec = contracts.HistoryRecord{
        .ts_ms = g_session.started_ms,
        .duration_ms = g_session.durationMs(),
        .words = session.history.wordsIn(g_session.finalText()),
        .engine = session.sttEngineId(&g_session),
        .outcome = g_session.outcome,
        .app_bundle_id = g_session.app_bundle,
        .spans = g_session.spans,
        .text = g_session.finalText(),
        .raw_text = g_session.raw(),
    };
    const line = session.history.recordToJson(engine_gpa, &rec) catch return;
    defer engine_gpa.free(line);
    const needed = line.len + 1;
    if (needed > g_hist_bytes.len) return; // absurd single line — drop it
    while (g_hist_len + needed > g_hist_bytes.len) {
        // Evict the oldest line whole (mirror stays valid JSONL).
        const nl = std.mem.indexOfScalar(u8, g_hist_bytes[0..g_hist_len], '\n') orelse {
            g_hist_len = 0;
            break;
        };
        std.mem.copyForwards(u8, g_hist_bytes[0 .. g_hist_len - nl - 1], g_hist_bytes[nl + 1 .. g_hist_len]);
        g_hist_len -= nl + 1;
    }
    @memcpy(g_hist_bytes[g_hist_len .. g_hist_len + line.len], line);
    g_hist_bytes[g_hist_len + line.len] = '\n';
    g_hist_len += needed;
}

/// Copy a history row's FULL transcript. The visible ring holds a 1024-byte
/// display copy (a max-length dictation exceeds it), so serve the untruncated
/// `text` from the row's JSONL line; the ring copy is the fallback. Safe to
/// pass the parser-owned slice: writeClipboard memcpys the text at call time.
fn copyEntryFull(model: *Model, fx: *Effects, id: u32) void {
    if (model.entryTs(id)) |ts| {
        var it = std.mem.splitScalar(u8, g_hist_bytes[0..g_hist_len], '\n');
        while (it.next()) |line| {
            const row = session.history.parseRow(engine_gpa, line) orelse continue;
            if (row.ts_ms != ts) continue;
            if (std.json.parseFromSlice(std.json.Value, engine_gpa, line, .{}) catch null) |parsed| {
                defer parsed.deinit();
                if (parsed.value == .object) {
                    if (parsed.value.object.get("text")) |v| {
                        if (v == .string) {
                            fx.writeClipboard(.{ .key = clip_key, .text = v.string, .on_result = Effects.clipboardMsg(.clip) });
                            return;
                        }
                    }
                }
            }
            break; // matching line found but unreadable — fall back
        }
    }
    fx.writeClipboard(.{ .key = clip_key, .text = model.entryText(id), .on_result = Effects.clipboardMsg(.clip) });
}

/// Remove the JSONL line whose ts_ms matches `ts` from the byte mirror
/// (delete-row support; display rebuilds from the mirror afterwards).
fn removeHistoryLine(ts: i64) void {
    var start: usize = 0;
    while (start < g_hist_len) {
        const rel = std.mem.indexOfScalar(u8, g_hist_bytes[start..g_hist_len], '\n') orelse g_hist_len - start;
        const end = start + rel; // line is [start, end)
        const line = g_hist_bytes[start..end];
        const row = session.history.parseRow(engine_gpa, line);
        if (row != null and row.?.ts_ms == ts) {
            const after = @min(end + 1, g_hist_len); // swallow the trailing \n
            std.mem.copyForwards(u8, g_hist_bytes[start .. g_hist_len - (after - start)], g_hist_bytes[after..g_hist_len]);
            g_hist_len -= after - start;
            return;
        }
        start = end + 1;
    }
}

/// Async settings save (fx.writeFile copies the bytes synchronously, so the
/// serialized buffer can be freed immediately). is_test-guarded: the unit-test
/// dispatch helper passes an undefined fx and must never touch the disk.
fn persistSettings(model: *Model, fx: *Effects) void {
    if (@import("builtin").is_test) return;
    resolvePaths();
    if (g_settings_path.len == 0) return;
    const bytes = session.settings_store.serialize(engine_gpa, &model.settings) catch return;
    defer engine_gpa.free(bytes);
    fx.writeFile(.{
        .key = settings_file_key,
        .path = g_settings_path,
        .bytes = bytes,
        .on_result = Effects.fileMsg(.file_io),
    });
}

/// Async whole-file history save from the byte mirror.
fn persistHistory(fx: *Effects) void {
    if (@import("builtin").is_test) return;
    resolvePaths();
    if (g_history_path.len == 0) return;
    fx.writeFile(.{
        .key = history_file_key,
        .path = g_history_path,
        .bytes = g_hist_bytes[0..g_hist_len],
        .on_result = Effects.fileMsg(.file_io),
    });
}

fn boot(model: *Model, fx: *Effects) void {
    // Restore persisted state FIRST — it drives the initial route (onboarding
    // vs main), the key list, the visible history, and the pushes below.
    resolvePaths();
    loadSettings(model);
    hydrateKeychain(model);
    loadHistory(model);

    // Bring up the platform (event tap + pre-warmed mic + HUD host) on the loop
    // thread, then push the user's LOADED bindings + HUD placement so the
    // hotkeys/overlay reflect what was persisted, not defaults.
    g_platform.start();
    g_platform.cmd(.{ .set_dictation_binding = model.settings.dictation_binding });
    g_platform.cmd(.{ .set_paste_last_binding = model.settings.paste_last_binding });
    g_platform.cmd(.{ .set_hud_placement = model.settings.hud_placement });
    // Reflect the real TCC state on the onboarding screen from the first frame
    // (the .permission events land in handlePlatform → model.perms).
    g_platform.cmd(.check_permissions);

    // Reflect which local models are actually installed on disk from frame one
    // (honest not-installed otherwise) — no fake seed state.
    scanInstalledModels(model);

    // Point capture at the mic the user chose BEFORE the first dictation. The shim
    // falls back to the system default on its own if that device is gone.
    refreshMics(model);
    session.platform.mic.setDevice(model.settings.mic_device.slice());

    // The repeating drain: every poll_interval_ms, fold the platform Bridge and
    // the engine bus into the app as ordinary Msgs (the fallback path that
    // always works; P1's dispatch_async fast path is an optimization on top).
    fx.startTimer(.{
        .key = poll_timer_key,
        .interval_ms = contracts.poll_interval_ms,
        .mode = .repeating,
        .on_fire = Effects.timerMsg(.poll_tick),
    });
}

// =========================================================== P3 drive loop

/// Drain both event sources on the loop thread and process each. Called from
/// the repeating `poll_tick` arm.
fn drive(model: *Model, fx: *Effects) void {
    reconcileTray(model, fx); // cheap no-op unless the setting and the menu bar disagree
    // Pick up a mic plugged in (or a default-input change) since the unit was built.
    // Here, on the idle loop thread — NOT on key-down, where rebuilding the audio unit
    // would eat a third of the record-start budget. One atomic load when nothing moved.
    if (!sessionActive(model)) session.platform.mic.reconcileDevice();
    var pbuf: [64]contracts.PlatformEvent = undefined;
    while (true) {
        const n = g_platform.drain(&pbuf);
        for (pbuf[0..n]) |ev| handlePlatform(model, fx, ev);
        if (n < pbuf.len) break;
    }
    var ebuf: [64]session.Stamped = undefined;
    while (true) {
        const n = g_bus.drain(&ebuf);
        for (ebuf[0..n]) |item| handleEngine(model, fx, item);
        if (n < ebuf.len) break;
    }
    // Tail-audio grace: after a key-up we keep the mic ring draining for a
    // short window so the final ~100 ms chunk isn't clipped, then finalize.
    if (g_finish_at_ms != 0 and native_sdk.monotonicMs() >= g_finish_at_ms) {
        g_finish_at_ms = 0;
        finalizeRecording(model);
    }
    // Deferred HUD hide: the shim auto-hides the success/err pill visually but
    // never routes through Platform.cmd, so `esc_armed` would stay set (stealing
    // the next Esc system-wide). This drives a real `.hud = .hidden` to disarm
    // it — but never over an active session or the interactive fallback card.
    if (g_hud_hide_at_ms != 0 and native_sdk.monotonicMs() >= g_hud_hide_at_ms) {
        g_hud_hide_at_ms = 0;
        if (!sessionActive(model) and model.session_state != .card) g_platform.cmd(.{ .hud = .hidden });
    }
    // Flush saves that were rejected for racing an in-flight same-key write.
    if (g_settings_dirty) {
        g_settings_dirty = false;
        persistSettings(model, fx);
    }
    if (g_history_dirty) {
        g_history_dirty = false;
        persistHistory(fx);
    }
}

/// Grace window (ms) between key-up and starting transcription, so the last
/// mic chunk (chunks are ~100 ms) is captured instead of dropped.
const finish_grace_ms: u64 = 90;
var g_finish_at_ms: u64 = 0;

// Deferred HUD-hide deadlines (ms after the shim's own visual auto-hide, so the
// ✓ flash / error text still shows) — see the drive() note above.
const success_hud_ms: u64 = 700;
const err_hud_ms: u64 = 2600;
var g_hud_hide_at_ms: u64 = 0;

fn scheduleHudHide(delay_ms: u64) void {
    g_hud_hide_at_ms = native_sdk.monotonicMs() + delay_ms;
}

fn sessionActive(model: *const Model) bool {
    return switch (model.session_state) {
        .idle, .card, .err => false,
        else => true,
    };
}

// Subtle sound feedback: a start blip when recording begins, a softer stop
// blip when it ends (finish OR cancel — both are "dictation over" by ear).
// The theme (Off/Pop/Tink/Glass) lives in Settings → Behavior.
fn playStartSound(model: *const Model) void {
    if (@import("builtin").is_test) return;
    if (ui.soundStart(model.settings.dictation_sound)) |s| g_platform.cmd(.{ .play_sound = s });
}
fn playStopSound(model: *const Model) void {
    if (@import("builtin").is_test) return;
    if (ui.soundStop(model.settings.dictation_sound)) |s| g_platform.cmd(.{ .play_sound = s });
}

// ------------------------------------------------------- platform events

fn handlePlatform(model: *Model, fx: *Effects, ev: contracts.PlatformEvent) void {
    switch (ev) {
        .hotkey => |h| switch (h.action) {
            .down => beginRecording(model),
            .up => requestFinish(model),
            // The tap thread posts BOTH .down (press) and .tap (<300 ms release)
            // for a quick tap. .down already started recording, so the .tap that
            // belongs to THIS press (elapsed < threshold since record-start) must
            // NOT stop it — that's toggle-ON. A later tap (elapsed ≥ threshold)
            // stops the toggle session.
            .tap => if (sessionActive(model)) {
                const elapsed = native_sdk.monotonicMs() -| g_session.spans.get(.record).start_ms;
                if (elapsed >= @as(u64, contracts.hold_tap_threshold_ms)) requestFinish(model);
            } else beginRecording(model),
            .cancel => cancelSession(model),
            .paste_last => pasteLast(),
        },
        .audio_chunk => |c| if (model.session_state == .recording) {
            g_session.pushAudio(c.samples);
            // Hard cap (90 s) reached: finalize now instead of silently dropping.
            if (g_session.samples().len >= session.max_batch_samples) requestFinish(model);
        },
        .audio_level => |lvl| g_platform.hudLevel(lvl),
        .inject_done => |o| onInjectDone(model, fx, o),
        .permission => |pc| {
            model.perms[permIndex(pc.kind)] = pc.state;
            model.perms_checked = true;
        },
        .binding_captured => |b| {
            switch (model.capturing) {
                .dictation => {
                    model.settings.dictation_binding = b;
                    g_platform.cmd(.{ .set_dictation_binding = b });
                    persistSettings(model, fx);
                },
                .paste_last => {
                    model.settings.paste_last_binding = b;
                    g_platform.cmd(.{ .set_paste_last_binding = b });
                    persistSettings(model, fx);
                },
                .none => {},
            }
            model.capturing = .none;
        },
        .panel => |a| switch (a) {
            .cancel_pressed => cancelSession(model),
            .confirm_pressed => requestFinish(model),
            // Copy = "I'm done with this card" (the transcript was written to
            // the clipboard BEFORE the card showed) — dismiss it, same as ✕.
            // The shim fades the panel out on the hide.
            .copy_pressed, .card_dismissed => {
                // Dismiss returns both the fallback card and a lingering error
                // state to idle (an .err otherwise sticks with no dismiss path)
                // AND orders the panel out — nothing else re-derives the HUD
                // from state, so hide explicitly.
                if (model.session_state == .card or model.session_state == .err) {
                    model.session_state = .idle;
                    g_hud_hide_at_ms = 0; // cancel any pending deferred hide
                    g_platform.cmd(.{ .hud = .hidden });
                }
            },
        },
        .focus => {}, // unused: the injector re-probes focus internally
        // A mic/tap-unavailable error only fails an ACTIVE session. At boot/idle
        // (e.g. the event tap can't start before Input Monitoring is granted)
        // the onboarding permission steps surface it — don't flash an error HUD.
        .mic_error => |m| if (sessionActive(model)) failSession(model, m.slice()),
    }
}

fn beginRecording(model: *Model) void {
    // Only from a resting state; a key-down mid-session is ignored (no overlap).
    if (sessionActive(model)) return;
    g_finish_at_ms = 0; // clear any stale grace/hide deadlines from the last session
    g_hud_hide_at_ms = 0;
    _ = g_session.begin(model.settings, native_sdk.nowMs(), native_sdk.monotonicMs());
    model.session_state = .recording;
    g_platform.cmd(.start_mic);
    g_platform.cmd(.{ .hud = .recording });
    playStartSound(model);
}

/// Key-up / tap-stop / ✓: stop the mic but keep the session in `.recording`
/// for a short grace so trailing audio chunks still accumulate; `drive()`
/// calls `finalizeRecording` once the grace expires.
fn requestFinish(model: *Model) void {
    if (model.session_state != .recording) return;
    g_platform.cmd(.stop_mic);
    playStopSound(model); // feedback on RELEASE, not after the grace window
    g_finish_at_ms = native_sdk.monotonicMs() + finish_grace_ms;
}

fn finalizeRecording(model: *Model) void {
    if (model.session_state != .recording) return; // cancelled during grace
    g_session.spans.get(.record).end_ms = native_sdk.monotonicMs();
    if (g_session.samples().len == 0) { // nothing captured — bail cleanly
        model.session_state = .idle;
        g_platform.cmd(.{ .hud = .hidden });
        return;
    }
    // Silence gate: Whisper hallucinates stock phrases on near-silent clips —
    // never upload one. A human message beats fake text pasted at the caret.
    if (session.isNearSilent(g_session.samples())) {
        failSession(model, "Didn't catch any speech — try again");
        return;
    }
    // Quiet mics upload quiet — normalize toward full-scale before encoding
    // (in place; the local fallback path reuses and benefits from it too).
    const gain = session.normalizePeak(g_session.samplesMut());
    if (gain > 1.0) std.log.info("normalized quiet clip: gain {d:.1}x", .{gain});
    model.session_state = .transcribing;
    g_platform.cmd(.{ .hud = .processing });
    kickoffTranscribe(model);
}

fn cancelSession(model: *Model) void {
    // Stop blip only when cancel is what ENDS the recording — a stray Esc
    // while idle stays silent, and a cancel after key-release (grace window /
    // mid-pipeline) already blipped at requestFinish.
    if (model.session_state == .recording and g_finish_at_ms == 0) playStopSound(model);
    g_session.seq +%= 1; // invalidate any in-flight async result
    g_finish_at_ms = 0; // abort a pending grace-finalize
    model.session_state = .idle;
    g_platform.cmd(.stop_mic);
    g_platform.cmd(.{ .hud = .hidden });
}

fn failSession(model: *Model, message: []const u8) void {
    g_session.seq +%= 1;
    g_finish_at_ms = 0;
    model.session_state = .err;
    g_platform.cmd(.stop_mic);
    g_platform.cmd(.{ .hud = .{ .err = contracts.Buf(160).init(message) } });
    scheduleHudHide(err_hud_ms);
}

fn pasteLast() void {
    if (g_last_text.len == 0) return; // nothing dictated yet
    g_platform.cmd(.{ .inject = .{ .text = g_last_text.slice() } });
}

// ------------------------------------------------------- transcription

fn kickoffTranscribe(model: *Model) void {
    const eid = session.sttEngineId(&g_session);
    const engine = session.stt.engineFor(engine_gpa, eid) orelse {
        failSession(model, "Transcription engine unavailable");
        return;
    };
    const key = g_keys[ui.providerIndex(eid)].slice();
    const opts = session.sttOptsFor(&g_session, key, g_last_text.slice());
    g_session.spans.get(.stt).start_ms = native_sdk.monotonicMs();
    // The engine copies the samples internally and posts exactly one terminal
    // SttEvent to the bus from a worker thread, stamped with this session's seq
    // so a stale result is dropped by handleEngine.
    engine.transcribe(g_session.samples(), opts, g_bus.sttSink(g_session.seq));
}

// ------------------------------------------------------- engine results

fn handleEngine(model: *Model, fx: *Effects, item: session.Stamped) void {
    // Model downloads are session-independent (stamped seq 0), so handle them
    // ABOVE the stale-seq guard — otherwise a dictation bumping g_session.seq
    // would make the guard drop the download's progress/terminal events.
    if (item.ev == .download) {
        applyDownload(model, fx, item.ev.download);
        return;
    }
    // Drop a stale worker's result (from a cancelled or older utterance): its
    // seq won't match the current session. Free any owned payload so the late
    // transcript/clean-text doesn't leak.
    if (item.seq != g_session.seq) {
        session.freeOwned(item.ev);
        return;
    }
    switch (item.ev) {
        .stt => |se| switch (se) {
            .done => |t| {
                onSttDone(model, t.text);
                contracts.event_alloc.free(t.text); // event_alloc-owned — copied into session
            },
            .err => |e| onSttErr(model, e),
        },
        .fmt => |fe| switch (fe) {
            .ok => |txt| {
                onFmtDone(model, txt);
                contracts.event_alloc.free(txt);
            },
            .fallback_raw => onFmtDone(model, g_session.raw()), // raw is session-owned; no free
            .err => onFmtDone(model, g_session.raw()),
        },
        .download => {}, // handled above the stale-seq guard
    }
}

fn onSttDone(model: *Model, text: []const u8) void {
    if (model.session_state != .transcribing) return; // stale/cancelled
    g_session.spans.get(.stt).end_ms = native_sdk.monotonicMs();
    g_session.setRaw(text);
    model.session_state = .formatting;
    if (session.shouldFormat(&g_session, g_session.raw())) {
        kickoffFormat(model);
    } else {
        // Skip the formatter: zero-duration format span, inject the raw text.
        const now = native_sdk.monotonicMs();
        g_session.spans.get(.format).start_ms = now;
        g_session.spans.get(.format).end_ms = now;
        injectFinal(model);
    }
}

fn onSttErr(model: *Model, e: contracts.EngineError) void {
    if (model.session_state != .transcribing) return;
    // Offline fallback: a TRANSIENT cloud failure with local fallback enabled →
    // retry once locally (only if we weren't already local; auth/bad-request
    // errors surface instead of being masked).
    if (!e.engine.isLocal() and session.shouldFallbackLocal(&g_session, e.kind)) {
        g_session.active.stt_mode = .local; // this session now transcribes locally
        kickoffTranscribe(model);
        return;
    }
    // The HUD shows a human sentence; the raw provider payload (often a JSON
    // error body) goes to the log only.
    std.log.warn("stt {t} error from {t} (http {d}): {s}", .{ e.kind, e.engine, e.http_status, e.detail.slice() });
    var msg_buf: [160]u8 = undefined;
    failSession(model, ui.humanEngineError(e, &msg_buf));
}

fn kickoffFormat(model: *Model) void {
    const fid = g_session.active.formatter_engine;
    const fmtr = session.format.formatterFor(engine_gpa, fid) orelse {
        injectFinal(model); // no formatter available → inject raw
        return;
    };
    const key = g_keys[ui.providerIndex(fid)].slice();
    // No key configured → skip the doomed 401 round-trip (which would burn up to
    // format_timeout_ms before falling back) and inject the raw transcript now.
    if (key.len == 0) {
        injectFinal(model);
        return;
    }
    const fctx = contracts.FormatCtx{
        .engine = fid,
        .model = g_session.active.formatter_model,
        .api_key = contracts.Buf(256).init(key),
        .app_bundle_id = g_session.app_bundle,
    };
    g_session.spans.get(.format).start_ms = native_sdk.monotonicMs();
    fmtr.format(g_session.raw(), fctx, g_bus.fmtSink(g_session.seq));
}

fn onFmtDone(model: *Model, text: []const u8) void {
    if (model.session_state != .formatting) return;
    g_session.spans.get(.format).end_ms = native_sdk.monotonicMs();
    g_session.setClean(text);
    injectFinal(model);
}

// ------------------------------------------------------- injection + record

fn injectFinal(model: *Model) void {
    model.session_state = .injecting;
    g_session.spans.get(.inject).start_ms = native_sdk.monotonicMs();
    // Synchronous on the loop thread; the outcome comes back as .inject_done.
    g_platform.cmd(.{ .inject = .{ .text = g_session.finalText() } });
}

fn onInjectDone(model: *Model, fx: *Effects, outcome: contracts.InjectOutcome) void {
    if (model.session_state != .injecting) return;
    const now = native_sdk.monotonicMs();
    g_session.spans.get(.inject).end_ms = now;
    g_session.spans.get(.total).end_ms = now;
    g_session.outcome = outcome;
    model.session_state = session.afterInject(outcome);

    // Remember this transcript for paste-last / copy-last regardless of where it
    // landed (injected, or clipboard when there was no editable target).
    g_last_text.set(g_session.finalText());

    // No editable target (or a secure field): the text is the user's only copy,
    // so put it on the clipboard BEFORE the card shows (the card's Copy reads it).
    if (outcome == .no_target or outcome == .secure_field) {
        fx.writeClipboard(.{ .key = clip_key, .text = g_session.finalText(), .on_result = Effects.clipboardMsg(.clip) });
    }
    g_platform.cmd(.{ .hud = session.hudAfterInject(outcome) });
    // Disarm Esc after the shim's ~600 ms ✓ flash (see scheduleHudHide).
    if (outcome == .injected) scheduleHudHide(success_hud_ms);
    recordHistory(model, fx, outcome);
}

/// Record a completed dictation: append its JSONL line to the mirror, rebuild
/// the visible ring + stats from the mirror (display always matches disk),
/// and flush the file. Only successfully-inserted dictations count.
fn recordHistory(model: *Model, fx: *Effects, outcome: contracts.InjectOutcome) void {
    if (!model.settings.history_enabled or outcome != .injected) return;
    appendHistoryLine();
    buildHistory(model, g_hist_bytes[0..g_hist_len]);
    persistHistory(fx);
}

pub fn update(model: *Model, msg: Msg, fx: *Effects) void {
    switch (msg) {
        // ---- navigation ----
        .open_settings => {
            model.route = .settings;
            model.open_picker = .none;
            refreshMics(model);
        },
        .close_settings => {
            model.route = .main;
            model.confirm_delete = null;
            cancelCapture(model);
        },
        .open_onboarding => model.route = .onboarding,
        .select_section => |s| {
            model.settings_section = s;
            model.open_picker = .none;
            model.confirm_delete = null;
            cancelCapture(model);
        },
        // Jump straight to the API-keys editor, preselected for the CURRENT
        // formatter provider (the keys block renders in the Transcription tab
        // in BOTH modes — never flip the user's stt_mode to reach it).
        .goto_formatter_key => {
            model.route = .settings;
            model.settings_section = .transcription;
            model.key_edit = model.settings.formatter_engine;
            model.key_editing = true; // open that provider's inline editor
            model.key_draft.clear();
            model.open_picker = .none;
        },

        // ---- transcription ----
        .set_mode_cloud => {
            model.settings.stt_mode = .cloud;
            model.confirm_delete = null; // the list is gone — don't leave a row armed
            persistSettings(model, fx);
        },
        .set_mode_local => {
            model.settings.stt_mode = .local;
            persistSettings(model, fx);
        },
        .toggle_cloud_engine => model.open_picker = if (model.open_picker == .cloud_engine) .none else .cloud_engine,
        .toggle_cloud_model => model.open_picker = if (model.open_picker == .cloud_model) .none else .cloud_model,
        .close_picker => model.open_picker = .none,
        .pick_cloud_engine => |e| {
            model.settings.cloud_engine = e;
            model.settings.cloud_model = firstCloudModel(e);
            model.open_picker = .none;
            persistSettings(model, fx);
        },
        .pick_cloud_model => |id| {
            model.settings.cloud_model = contracts.Buf(64).init(id);
            model.open_picker = .none;
            persistSettings(model, fx);
        },
        // Only an INSTALLED model can be selected. Selecting one you haven't
        // downloaded used to be allowed, and it silently poisoned dictation: the
        // engine got asked for a model that isn't on disk and the session died
        // with a confusing error. There is no meaningful "selected but absent"
        // state — the row's Download button is the only way forward.
        .pick_local_model => |id| {
            const i = localIndex(id) orelse return;
            if (model.dl_state[i] != .installed) return; // not downloaded → not selectable
            model.settings.local_model = contracts.Buf(64).init(id);
            model.confirm_delete = null; // picking a row disarms any pending confirm
            persistSettings(model, fx);
        },
        // Kick off a REAL download on a worker thread; its progress/terminal
        // events stream back through g_bus (seq 0) → handleEngine. Real bytes,
        // real percent, real "Installed" — never a faked animation.
        .download_model => |id| startModelDownload(model, id),
        // Uninstall is two-step: arm the row, then confirm. Deleting the SELECTED
        // model is allowed — the selection stays put and the existing
        // selectedLocalMissing banner takes over, exactly as on a fresh install.
        .ask_delete_model => |id| model.confirm_delete = localIndex(id),
        .cancel_delete => model.confirm_delete = null,
        .delete_model => |id| deleteLocalModel(model, id),

        // ---- formatting ----
        .toggle_formatter_engine => model.open_picker = if (model.open_picker == .formatter_engine) .none else .formatter_engine,
        .toggle_formatter_model => model.open_picker = if (model.open_picker == .formatter_model) .none else .formatter_model,
        .pick_formatter_engine => |e| {
            model.settings.formatter_engine = e;
            model.settings.formatter_model = firstFormatterModel(e);
            model.open_picker = .none;
            persistSettings(model, fx);
        },
        .pick_formatter_model => |id| {
            model.settings.formatter_model = contracts.Buf(64).init(id);
            model.open_picker = .none;
            persistSettings(model, fx);
        },
        .toggle_formatter_enabled => {
            model.settings.formatter_enabled = !model.settings.formatter_enabled;
            persistSettings(model, fx);
        },

        // ---- behavior ----
        .toggle_launch_login => {
            model.settings.launch_at_login = !model.settings.launch_at_login;
            persistSettings(model, fx);
        },
        // Re-enumerate on open: a mic plugged in since boot should be there.
        .toggle_mic_picker => {
            if (model.open_picker == .mic_device) {
                model.open_picker = .none;
            } else {
                refreshMics(model);
                model.open_picker = .mic_device;
            }
        },
        // Applies immediately — switching input rebuilds the audio unit, so it is
        // refused mid-dictation rather than yanking the mic out from under a
        // recording that is already running.
        .pick_mic_device => |uid| {
            model.open_picker = .none;
            // sessionActive, NOT `!= .idle`: `.err` is sticky (any failed dictation,
            // including the common "didn't catch any speech", parks the state there
            // until the next recording), and `.card` is just a shown result. Gating on
            // `!= .idle` made the picker silently do nothing after any failure.
            if (sessionActive(model)) return;
            model.settings.mic_device = contracts.Buf(128).init(uid);
            session.platform.mic.setDevice(uid);
            persistSettings(model, fx);
        },
        // The next tick's reconcileTray puts this on screen (or takes it off).
        .toggle_hide_menu_bar_icon => {
            model.settings.hide_menu_bar_icon = !model.settings.hide_menu_bar_icon;
            persistSettings(model, fx);
        },
        .toggle_history => {
            model.settings.history_enabled = !model.settings.history_enabled;
            persistSettings(model, fx);
        },
        .toggle_offline_fallback => {
            model.settings.offline_fallback_to_local = !model.settings.offline_fallback_to_local;
            persistSettings(model, fx);
        },
        .set_hud_placement => |p| {
            model.settings.hud_placement = p;
            g_platform.cmd(.{ .set_hud_placement = p }); // live re-anchor if showing
            persistSettings(model, fx);
        },
        .set_dictation_sound => |t| {
            model.settings.dictation_sound = t;
            playStartSound(model); // audible preview of the picked theme (Off = silent)
            persistSettings(model, fx);
        },
        .clear_history => {
            g_hist_len = 0;
            model.history_len = 0;
            model.stats = .{};
            persistHistory(fx);
        },

        // ---- API keys ----
        .edit_key => |id| {
            model.key_edit = id;
            model.key_editing = true;
            model.key_draft.clear();
        },
        .cancel_key_edit => {
            model.key_editing = false;
            model.key_draft.clear();
        },
        .key_input => |edit| model.key_draft.apply(edit),
        .save_key => {
            const draft = model.key_draft.text();
            if (draft.len > 0) {
                const idx = ui.providerIndex(model.key_edit);
                // Persist to the Keychain FIRST — the UI only claims "saved"
                // when it actually is (a failed write showed "•••• saved",
                // then the key silently vanished on relaunch). The key is
                // still cached for THIS session either way; a failure shows
                // as unsaved + a failed test chip so the user knows.
                var persisted = true;
                if (!@import("builtin").is_test) {
                    const store = session.keys.Store(session.platform.keychain.Runtime){ .runtime = &g_keychain };
                    store.set(model.key_edit, draft) catch {
                        persisted = false;
                        std.log.warn("keychain save failed for {s}", .{@tagName(model.key_edit)});
                    };
                }
                const tail = draft[draft.len - @min(draft.len, 4) ..];
                g_keys[idx] = contracts.Buf(256).init(draft);
                model.key_states[idx] = .{
                    .saved = persisted,
                    .last4 = contracts.Buf(4).init(tail),
                    .test_state = if (persisted) .idle else .fail,
                };
                model.key_draft.clear();
                model.key_editing = false; // saved → collapse the row's editor
            }
        },
        .test_key => |id| {
            const idx = ui.providerIndex(id);
            // A cached key "passes"; a real 1 s micro-request is a follow-on.
            model.key_states[idx].test_state = if (g_keys[idx].len > 0) .ok else .fail;
        },

        // ---- keybinds recorder ---- (arm the tap to report the next chord)
        .capture_dictation => {
            model.capturing = .dictation;
            g_platform.cmd(.capture_next_binding);
        },
        .capture_paste_last => {
            model.capturing = .paste_last;
            g_platform.cmd(.capture_next_binding);
        },
        .cancel_capture => cancelCapture(model),

        // ---- history row actions ----
        .copy_entry => |id| copyEntryFull(model, fx, id),
        .delete_entry => |id| {
            // Delete = remove the line from the mirror, rebuild, flush — the
            // display and the file can never disagree.
            if (model.entryTs(id)) |ts| {
                removeHistoryLine(ts);
                buildHistory(model, g_hist_bytes[0..g_hist_len]);
                persistHistory(fx);
            }
        },

        // ---- onboarding ----
        .onboarding_finish => {
            model.settings.onboarding_done = true;
            model.route = .main;
            persistSettings(model, fx); // never see onboarding twice
        },
        .open_perm => |kind| {
            // Open the right System Settings privacy pane; the actual grant
            // arrives as a .permission event when P1 re-checks on app-activate.
            g_platform.cmd(.{ .open_settings_pane = kind });
            g_platform.cmd(.{ .request_permission = kind });
        },
        .recheck_perms => g_platform.cmd(.check_permissions),
        .playground_input => |edit| model.playground.apply(edit),

        // ---- tray / command-bar ----
        .show_main => model.route = .main,
        // Tray "Start dictation" toggles a session (no key held).
        .start_dictation => if (sessionActive(model)) requestFinish(model) else beginRecording(model),
        .copy_last => if (g_last_text.len > 0) fx.writeClipboard(.{
            .key = clip_key,
            .text = g_last_text.slice(),
            .on_result = Effects.clipboardMsg(.clip),
        }),
        .quit_app => g_platform.cmd(.quit_app),

        // ---- P3 drive loop: drain the platform Bridge + engine bus ----
        .poll_tick => |timer| switch (timer.outcome) {
            .fired => drive(model, fx),
            .rejected => {},
        },
        // Fast-path delivery (if registerDeliver is ever wired) routes through
        // the same handler as the poll drain. In poll-only mode this is unreached.
        .platform => |ev| handlePlatform(model, fx, ev),
        // P2b download progress feeds the local model manager rows (fast-path
        // delivery; the poll drain routes through handleEngine's hoisted arm).
        .download => |ev| applyDownload(model, fx, ev),
        // Persistence save terminals: nothing to fold back into the model
        // (the model already changed before the write). `.rejected` = a save
        // raced the previous same-key write → mark dirty so drive() re-issues
        // it (never retry .io_failed here: a full disk would spin). Everything
        // else non-ok is surfaced.
        .file_io => |res| switch (res.outcome) {
            .ok => {},
            .rejected => if (res.key == settings_file_key) {
                g_settings_dirty = true;
            } else if (res.key == history_file_key) {
                g_history_dirty = true;
            },
            else => std.log.warn("persist write failed (key {d}): {t}", .{ res.key, res.outcome }),
        },
        .stt, .fmt, .fmt_fetch, .fmt_line, .clip => {},
    }
}

fn onCommand(name: []const u8) ?Msg {
    if (std.mem.eql(u8, name, "app.show")) return .show_main;
    if (std.mem.eql(u8, name, "app.settings")) return .open_settings;
    if (std.mem.eql(u8, name, "dictation.start")) return .start_dictation;
    if (std.mem.eql(u8, name, "transcript.copy_last")) return .copy_last;
    if (std.mem.eql(u8, name, "app.quit")) return .quit_app;
    return null;
}

// ------------------------------------------------------------------- view

pub const AppUi = canvas.Ui(Msg);
pub const app_markup = @embedFile("app.native");

// -------------------------------------------------------------------- app

/// Dismiss the keybind recorder AND disarm the tap. Resetting only the model
/// left the tap's capture flag armed, so the next key pressed anywhere in
/// macOS was consumed and silently bound as the shortcut.
fn cancelCapture(model: *Model) void {
    if (model.capturing != .none) g_platform.cmd(.capture_cancel);
    model.capturing = .none;
}

pub fn initialModel() Model {
    var m = Model{};
    // Onboarding gate (PLAN.md §3-P4.4): a fresh install lands on onboarding
    // until the three permissions flow is finished.
    if (!m.settings.onboarding_done) m.route = .onboarding;
    return m;
}

/// Menu-bar icon path: dev runs load the repo-relative asset (CWD = repo); a
/// bundled .app launched from Finder has CWD "/" — resolve inside the
/// bundle's Contents/Resources instead (the packager embeds assets/ there).
var g_tray_icon_buf: [1024]u8 = undefined;
fn trayIconPath() []const u8 {
    const rel = "assets/tray-icon.png";
    var exe_buf: [1024]u8 = undefined;
    var n: u32 = exe_buf.len;
    if (std.c._NSGetExecutablePath(&exe_buf, &n) != 0) return rel;
    const exe = std.mem.sliceTo(exe_buf[0..], 0);
    const dir = std.fs.path.dirname(exe) orelse return rel;
    const p = std.fmt.bufPrint(&g_tray_icon_buf, "{s}/../Resources/{s}", .{ dir, rel }) catch return rel;
    var threaded = std.Io.Threaded.init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    _ = std.Io.Dir.cwd().statFile(io, p, .{}) catch return rel; // not bundled → dev path
    return p;
}

// The menu-bar extra, defined once so the initial install and every later
// re-show build the SAME item. Icon-only: an empty title keeps the classic
// square well and leaves just the equalizer glyph up there. (AppKit only falls
// back to the app-name initial when there is no image EITHER — the icon
// resolves, so nothing textual is drawn.)
const tray_title = "";
const tray_tooltip = "Shriflow";
const tray_items = [_]native_sdk.platform.TrayMenuItem{
    .{ .id = 1, .label = "Start dictation", .command = "dictation.start" },
    .{ .id = 2, .label = "Copy last transcript", .command = "transcript.copy_last" },
    .{ .separator = true },
    .{ .id = 3, .label = "Settings…", .command = "app.settings" },
    .{ .id = 4, .label = "Show Shriflow", .command = "app.show" },
    .{ .separator = true },
    .{ .id = 5, .label = "Quit Shriflow", .command = "app.quit" },
};

/// What the menu bar currently shows. The SDK installs the status item itself on
/// its install frame, so we start from "visible" and only ever act on a mismatch.
var g_tray_hidden: bool = false;

/// Drive the menu-bar extra to match `settings.hide_menu_bar_icon`. macOS has no
/// "dim" state for an NSStatusItem — it is removed and re-created — so this
/// reconciles rather than toggles.
///
/// Called every tick, which is what makes the PERSISTED setting stick: on a cold
/// start the SDK always installs the item, and the first tick after boot loads
/// the settings takes it back off. Idempotent, and a no-op in the common case.
///
/// Runs on the loop thread, which is the AppKit main thread NSStatusBar demands.
/// Hiding does not strand the user: the dictation hotkey still works, and the
/// window comes back by relaunching Shriflow.
fn reconcileTray(model: *const Model, fx: *Effects) void {
    const want_hidden = model.settings.hide_menu_bar_icon;
    const services = fx.services orelse return; // no platform services → try again next tick
    if (want_hidden) {
        // RE-ASSERTED every tick, deliberately not latched. The SDK owns the status
        // item's install frame, and it can (re)create the icon after we have already
        // run — a one-shot removal would then "succeed" against a tray that did not
        // exist yet, latch, and leave the icon up forever with the setting saying
        // hidden. Removing an already-gone item is a nil check, so this is free.
        services.removeTray() catch return;
        g_tray_hidden = true;
        return;
    }
    if (!g_tray_hidden) return; // already showing — don't rebuild it every tick
    services.createTray(.{
        .title = tray_title,
        .icon_path = trayIconPath(),
        .tooltip = tray_tooltip,
        .items = &tray_items,
    }) catch return;
    g_tray_hidden = false;
}

pub fn main(init: std.process.Init) !void {
    std.log.info("shriflow shim v{d}, session module ready", .{session.platform.shimVersion()});

    const app_state = try App.create(std.heap.page_allocator, .{
        .name = "shriflow",
        .scene = shell_scene,
        .canvas_label = contracts.main_canvas_label,
        .tokens = ui.paperTokens(),
        .update_fx = update,
        .init_fx = boot,
        .on_command = onCommand,
        .status_item = .{
            .title = tray_title,
            .icon_path = trayIconPath(), // 5-bar equalizer glyph (template; bundle-aware path)
            .tooltip = tray_tooltip,
            .items = &tray_items,
        },
        .markup = .{ .source = app_markup, .watch_path = "src/app.native", .io = init.io },
    });
    defer app_state.destroy();
    app_state.model = initialModel();

    try runner.runWithOptions(app_state.app(), .{
        .app_name = "shriflow",
        .window_title = "Shriflow",
        .bundle_id = "com.shriflow.app",
        .icon_path = "assets/icon.png",
        .default_frame = geometry.RectF.init(0, 0, window_width, window_height),
        .restore_state = false,
        .js_window_api = false,
        .security = .{
            .permissions = &app_permissions,
            .navigation = .{ .allowed_origins = &.{ "zero://inline", "zero://app" } },
        },
    }, init);
}

test {
    _ = @import("tests.zig");
    _ = @import("contracts.zig");
    _ = @import("session.zig");
    _ = @import("theme.zig");
    _ = @import("ui.zig");
}
