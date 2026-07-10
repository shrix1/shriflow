//! Shriflow app root: Model, Msg, update — P4 UI.
//! The view lives in `app.native` (main window, settings, onboarding); the
//! tray lives in the `status_item` below. Everything is driven by fake/seed
//! data in the Model — P3 wires the real store/engines/platform through the
//! same Msg tags (see the P4 report for the tag → data map).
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

const boot_timer_key: u64 = 1;
const dl_timer_key: u64 = 2;
const clip_key: u64 = 3;

// ------------------------------------------------------------------ model

/// Seed API-key state: Groq + Deepgram already configured (Groq validated), the
/// rest empty — so the settings Keys list shows every affordance state.
const default_key_states = blk: {
    var s = [_]ui.KeyState{.{}} ** ui.key_providers.len;
    s[0] = .{ .saved = true, .last4 = contracts.Buf(4).init("a96b"), .test_state = .ok }; // groq
    s[1] = .{ .saved = true, .last4 = contracts.Buf(4).init("7d2f") }; // deepgram
    break :blk s;
};

pub const Msg = union(enum) {
    // --- navigation ---
    open_settings,
    close_settings,
    open_onboarding,
    select_section: ui.SettingsSection,

    // --- transcription: mode + pickers ---
    set_mode_cloud,
    set_mode_local,
    toggle_cloud_engine,
    toggle_cloud_model,
    toggle_realtime_engine,
    close_picker,
    pick_cloud_engine: EngineId,
    pick_cloud_model: []const u8,
    pick_realtime_engine: EngineId,
    pick_local_model: []const u8,
    download_model: []const u8,
    dl_tick: native_sdk.EffectTimer,

    // --- formatting ---
    toggle_formatter_engine,
    toggle_formatter_model,
    pick_formatter_engine: EngineId,
    pick_formatter_model: []const u8,
    toggle_formatter_enabled,

    // --- behavior ---
    toggle_realtime_mode,
    toggle_launch_login,
    toggle_history,
    toggle_offline_fallback,
    clear_history,

    // --- API keys ---
    edit_key: EngineId,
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
        "show_main",  "start_dictation", "copy_last",  "quit_app",
        "dl_tick",    "platform",        "stt",        "fmt",
        "download",   "poll_tick",       "fmt_fetch",  "fmt_line",
        "clip",       "file_io",
    };
};

pub const Model = struct {
    // routing / transient UI state
    route: ui.Route = .main,
    settings_section: ui.SettingsSection = .transcription,
    open_picker: ui.Picker = .none,
    capturing: ui.Capturing = .none,

    // settings mirror + stats (seed; P3 loads the real store)
    settings: contracts.Settings = .{},
    stats: contracts.Stats = .{ .total_words = 18_432, .avg_wpm = 128, .day_streak = 7 },

    // seed history
    history: [ui.seed_history.len]ui.SeedEntry = ui.seed_history,

    // API keys (seed)
    key_states: [ui.key_providers.len]ui.KeyState = default_key_states,
    key_edit: EngineId = .groq,
    key_draft: canvas.TextBuffer(128) = .{},

    // local model manager (seed: Quality available, Balanced installed, Light mid-download)
    dl_state: [ui.local_models.len]ui.DlState = .{ .available, .installed, .downloading },
    dl_pct: [ui.local_models.len]f32 = .{ 0, 1, 0.45 },

    // onboarding (seed permission states show all three chips)
    perms: [3]contracts.PermState = .{ .granted, .denied, .unknown },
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
        "route",       "settings_section", "open_picker", "capturing",
        "settings",    "stats",            "history",     "key_states",
        "key_edit",    "key_draft",        "dl_state",    "dl_pct",
        "perms",       "playground",       "session_state", "clock",
        "boot_ticks",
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
        return ui.hasEntries(&m.history);
    }
    pub fn historyRows(m: *const Model, arena: std.mem.Allocator) []const ui.HistRow {
        return ui.buildHistoryRows(&m.history, arena);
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
    pub fn realtimeEngineName(m: *const Model) []const u8 {
        return ui.engineName(m.settings.realtime_engine);
    }

    // -------- transcription: option lists --------
    pub fn cloudEngineOptions(m: *const Model, arena: std.mem.Allocator) []const ui.EngineOption {
        return ui.engineOptions(&ui.cloud_engines, m.settings.cloud_engine, arena);
    }
    pub fn cloudModelOptions(m: *const Model, arena: std.mem.Allocator) []const ui.ModelOption {
        return ui.modelOptions(ui.cloudModels(m.settings.cloud_engine), m.settings.cloud_model.slice(), arena);
    }
    pub fn realtimeEngineOptions(m: *const Model, arena: std.mem.Allocator) []const ui.EngineOption {
        return ui.engineOptions(&ui.realtime_engines, m.settings.realtime_engine, arena);
    }
    pub fn localModelChips(m: *const Model, arena: std.mem.Allocator) []const ui.LocalModelOption {
        return ui.localModelOptions(m.settings.local_model.slice(), arena);
    }
    pub fn localDlRows(m: *const Model, arena: std.mem.Allocator) []const ui.LocalDlRow {
        return ui.localDlRows(m.dl_state, m.dl_pct, arena);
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
    pub fn pkRealtimeEngine(m: *const Model) bool {
        return m.open_picker == .realtime_engine;
    }
    pub fn pkFormatterEngine(m: *const Model) bool {
        return m.open_picker == .formatter_engine;
    }
    pub fn pkFormatterModel(m: *const Model) bool {
        return m.open_picker == .formatter_model;
    }

    // -------- API keys --------
    pub fn providerRows(m: *const Model, arena: std.mem.Allocator) []const ui.ProviderRow {
        return ui.providerRows(&m.key_states, m.key_edit, arena);
    }
    pub fn keyEditName(m: *const Model) []const u8 {
        return ui.engineName(m.key_edit);
    }
    pub fn keyDraftText(m: *const Model) []const u8 {
        return m.key_draft.text();
    }
    pub fn keyDraftEmpty(m: *const Model) bool {
        return m.key_draft.text().len == 0;
    }

    // -------- behavior toggles (bound as `checked=`) --------
    pub fn realtimeOn(m: *const Model) bool {
        return m.settings.delivery_mode == .realtime;
    }
    pub fn launchAtLogin(m: *const Model) bool {
        return m.settings.launch_at_login;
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

    // -------- helpers used by update --------
    fn entryText(m: *const Model, id: u32) []const u8 {
        for (m.history) |e| {
            if (e.id == id and !e.deleted) return e.text;
        }
        return "";
    }
    fn newestText(m: *const Model) []const u8 {
        for (m.history) |e| {
            if (!e.deleted) return e.text;
        }
        return "";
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

fn firstCloudModel(engine: EngineId) contracts.Buf(64) {
    const cat = ui.cloudModels(engine);
    if (cat.len > 0) return contracts.Buf(64).init(cat[0].id);
    return .{};
}
fn firstRealtimeModel(engine: EngineId) contracts.Buf(64) {
    const cat = ui.realtimeModels(engine);
    if (cat.len > 0) return contracts.Buf(64).init(cat[0].id);
    return .{};
}
fn firstFormatterModel(engine: EngineId) contracts.Buf(64) {
    const cat = ui.formatterModels(engine);
    if (cat.len > 0) return contracts.Buf(64).init(cat[0].id);
    return .{};
}

fn boot(model: *Model, fx: *Effects) void {
    _ = model;
    // Proves the effects channel end-to-end; P3 repurposes this key as the
    // Bridge fallback drain timer (contracts.poll_interval_ms).
    fx.startTimer(.{
        .key = boot_timer_key,
        .interval_ms = 100,
        .mode = .one_shot,
        .on_fire = Effects.timerMsg(.poll_tick),
    });
}

pub fn update(model: *Model, msg: Msg, fx: *Effects) void {
    switch (msg) {
        // ---- navigation ----
        .open_settings => {
            model.route = .settings;
            model.open_picker = .none;
        },
        .close_settings => model.route = .main,
        .open_onboarding => model.route = .onboarding,
        .select_section => |s| {
            model.settings_section = s;
            model.open_picker = .none;
        },

        // ---- transcription ----
        .set_mode_cloud => model.settings.stt_mode = .cloud,
        .set_mode_local => model.settings.stt_mode = .local,
        .toggle_cloud_engine => model.open_picker = if (model.open_picker == .cloud_engine) .none else .cloud_engine,
        .toggle_cloud_model => model.open_picker = if (model.open_picker == .cloud_model) .none else .cloud_model,
        .toggle_realtime_engine => model.open_picker = if (model.open_picker == .realtime_engine) .none else .realtime_engine,
        .close_picker => model.open_picker = .none,
        .pick_cloud_engine => |e| {
            model.settings.cloud_engine = e;
            model.settings.cloud_model = firstCloudModel(e);
            model.open_picker = .none;
        },
        .pick_cloud_model => |id| {
            model.settings.cloud_model = contracts.Buf(64).init(id);
            model.open_picker = .none;
        },
        .pick_realtime_engine => |e| {
            model.settings.realtime_engine = e;
            model.settings.realtime_model = firstRealtimeModel(e);
            model.open_picker = .none;
        },
        .pick_local_model => |id| model.settings.local_model = contracts.Buf(64).init(id),
        .download_model => |id| {
            if (localIndex(id)) |i| {
                model.dl_state[i] = .downloading;
                model.dl_pct[i] = 0;
                fx.startTimer(.{
                    .key = dl_timer_key,
                    .interval_ms = 220,
                    .mode = .repeating,
                    .on_fire = Effects.timerMsg(.dl_tick),
                });
            }
        },
        .dl_tick => |timer| switch (timer.outcome) {
            .fired => {
                var any = false;
                for (&model.dl_state, 0..) |*st, i| {
                    if (st.* != .downloading) continue;
                    model.dl_pct[i] = @min(1.0, model.dl_pct[i] + 0.08);
                    if (model.dl_pct[i] >= 1.0) {
                        st.* = .installed;
                    } else any = true;
                }
                if (!any) fx.cancelTimer(dl_timer_key);
            },
            .rejected => {},
        },

        // ---- formatting ----
        .toggle_formatter_engine => model.open_picker = if (model.open_picker == .formatter_engine) .none else .formatter_engine,
        .toggle_formatter_model => model.open_picker = if (model.open_picker == .formatter_model) .none else .formatter_model,
        .pick_formatter_engine => |e| {
            model.settings.formatter_engine = e;
            model.settings.formatter_model = firstFormatterModel(e);
            model.open_picker = .none;
        },
        .pick_formatter_model => |id| {
            model.settings.formatter_model = contracts.Buf(64).init(id);
            model.open_picker = .none;
        },
        .toggle_formatter_enabled => model.settings.formatter_enabled = !model.settings.formatter_enabled,

        // ---- behavior ----
        .toggle_realtime_mode => model.settings.delivery_mode = if (model.settings.delivery_mode == .realtime) .batch else .realtime,
        .toggle_launch_login => model.settings.launch_at_login = !model.settings.launch_at_login,
        .toggle_history => model.settings.history_enabled = !model.settings.history_enabled,
        .toggle_offline_fallback => model.settings.offline_fallback_to_local = !model.settings.offline_fallback_to_local,
        .clear_history => {
            for (&model.history) |*e| e.deleted = true;
            model.stats = .{};
        },

        // ---- API keys ----
        .edit_key => |id| {
            model.key_edit = id;
            model.key_draft.clear();
        },
        .key_input => |edit| model.key_draft.apply(edit),
        .save_key => {
            const draft = model.key_draft.text();
            if (draft.len > 0) {
                const idx = ui.providerIndex(model.key_edit);
                const tail = draft[draft.len - @min(draft.len, 4) ..];
                model.key_states[idx] = .{ .saved = true, .last4 = contracts.Buf(4).init(tail), .test_state = .idle };
                model.key_draft.clear();
            }
        },
        .test_key => |id| {
            const idx = ui.providerIndex(id);
            // Fake: a saved key "passes". P3 replaces with a real 1s micro-request.
            model.key_states[idx].test_state = if (model.key_states[idx].saved) .ok else .fail;
        },

        // ---- keybinds recorder ----
        .capture_dictation => model.capturing = .dictation,
        .capture_paste_last => model.capturing = .paste_last,
        .cancel_capture => model.capturing = .none,

        // ---- history row actions ----
        .copy_entry => |id| fx.writeClipboard(.{
            .key = clip_key,
            .text = model.entryText(id),
            .on_result = Effects.clipboardMsg(.clip),
        }),
        .delete_entry => |id| {
            for (&model.history) |*e| {
                if (e.id == id) e.deleted = true;
            }
        },

        // ---- onboarding ----
        .onboarding_finish => {
            model.settings.onboarding_done = true;
            model.route = .main;
        },
        .open_perm => |kind| {
            // Fake: simulates the user granting in System Settings. P1 replaces
            // this with PlatformCmd.open_settings_pane + a real .permission event.
            model.perms[permIndex(kind)] = .granted;
        },
        .recheck_perms => {
            for (&model.perms) |*p| p.* = .granted;
        },
        .playground_input => |edit| model.playground.apply(edit),

        // ---- tray / command-bar ----
        .show_main => model.route = .main,
        .start_dictation => {}, // TODO(P3): session.begin() via the bridge
        .copy_last => fx.writeClipboard(.{
            .key = clip_key,
            .text = model.newestText(),
            .on_result = Effects.clipboardMsg(.clip),
        }),
        .quit_app => {}, // TODO(P1/P3): PlatformCmd.quit_app

        // ---- contract arms (wave-1 fills these) ----
        .poll_tick => |timer| switch (timer.outcome) {
            .fired => model.boot_ticks += 1,
            .rejected => {},
        },
        .platform => |ev| switch (ev) {
            // The keybind recorder result from P1's capture flow lands here.
            .binding_captured => |b| {
                switch (model.capturing) {
                    .dictation => model.settings.dictation_binding = b,
                    .paste_last => model.settings.paste_last_binding = b,
                    .none => {},
                }
                model.capturing = .none;
            },
            // Live TCC re-checks (P1 emits on app-activate).
            .permission => |pc| model.perms[permIndex(pc.kind)] = pc.state,
            else => {},
        },
        // P2b download progress feeds the local model manager rows.
        .download => |ev| {
            if (localIndex(ev.model.slice())) |i| {
                model.dl_pct[i] = @as(f32, @floatFromInt(ev.pct)) / 100.0;
                model.dl_state[i] = if (ev.done) .installed else .downloading;
            }
        },
        .stt, .fmt, .fmt_fetch, .fmt_line, .clip, .file_io => {},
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

pub fn initialModel() Model {
    var m = Model{};
    // Onboarding gate (PLAN.md §3-P4.4): a fresh install lands on onboarding
    // until the three permissions flow is finished.
    if (!m.settings.onboarding_done) m.route = .onboarding;
    return m;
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
            .title = "SF",
            .tooltip = "Shriflow",
            .items = &.{
                .{ .id = 1, .label = "Start dictation", .command = "dictation.start" },
                .{ .id = 2, .label = "Copy last transcript", .command = "transcript.copy_last" },
                .{ .separator = true },
                .{ .id = 3, .label = "Settings…", .command = "app.settings" },
                .{ .id = 4, .label = "Show Shriflow", .command = "app.show" },
                .{ .separator = true },
                .{ .id = 5, .label = "Quit Shriflow", .command = "app.quit" },
            },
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
