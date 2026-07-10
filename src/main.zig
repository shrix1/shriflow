//! Shriflow app root: Model, Msg, update — P0 shell.
//! The view lives in `app.native`; platform/engines/store land in wave 1.
//! Msg carries the contract variants (contracts.zig bottom) as no-op arms so
//! every phase compiles against the final shape from day one.

const std = @import("std");
const runner = @import("runner");
const native_sdk = @import("native_sdk");

pub const contracts = @import("contracts.zig");
pub const session = @import("session.zig");

pub const panic = std.debug.FullPanic(native_sdk.debug.capturePanic);

const canvas = native_sdk.canvas;
const geometry = native_sdk.geometry;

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

// ------------------------------------------------------------------ model

pub const Msg = union(enum) {
    // UI (markup) tags
    tap,

    // Contract variants (see contracts.zig "Msg contract") — P1/P2/P3 fill arms.
    platform: contracts.PlatformEvent,
    stt: contracts.SttEvent,
    fmt: contracts.FormatEvent,
    download: contracts.DownloadEvent,
    poll_tick: native_sdk.EffectTimer,
    fmt_fetch: native_sdk.EffectResponse,
    fmt_line: native_sdk.EffectLine,
    clip: native_sdk.EffectClipboardResult,
    file_io: native_sdk.EffectFileResult,

    pub const view_unbound = .{ "platform", "stt", "fmt", "download", "poll_tick", "fmt_fetch", "fmt_line", "clip", "file_io" };
};

pub const Model = struct {
    taps: i64 = 0,
    boot_ticks: i64 = 0,
    session_state: contracts.SessionState = .idle,
    clock: native_sdk.Clock = .system,

    pub const view_unbound = .{ "session_state", "clock" };

    pub fn stateName(model: *const Model) []const u8 {
        return @tagName(model.session_state);
    }
};

const App = native_sdk.UiApp(Model, Msg);
const Effects = App.Effects;

const boot_timer_key: u64 = 1;

fn boot(model: *Model, fx: *Effects) void {
    _ = model;
    // Proves the effects channel end-to-end at P0; P3 repurposes this key as
    // the Bridge fallback drain timer (contracts.poll_interval_ms).
    fx.startTimer(.{
        .key = boot_timer_key,
        .interval_ms = 100,
        .mode = .one_shot,
        .on_fire = Effects.timerMsg(.poll_tick),
    });
}

pub fn update(model: *Model, msg: Msg, fx: *Effects) void {
    _ = fx;
    switch (msg) {
        .tap => model.taps += 1,
        .poll_tick => |timer| switch (timer.outcome) {
            .fired => model.boot_ticks += 1,
            .rejected => {},
        },
        // Wave-1 arms (P1 platform, P2 engines, P3 session wiring):
        .platform, .stt, .fmt, .download, .fmt_fetch, .fmt_line, .clip, .file_io => {},
    }
}

fn onCommand(name: []const u8) ?Msg {
    if (std.mem.eql(u8, name, "app.show")) return .tap; // TODO(P3): real show/focus
    return null;
}

// ------------------------------------------------------------------- view

pub const AppUi = canvas.Ui(Msg);
pub const app_markup = @embedFile("app.native");

// -------------------------------------------------------------------- app

pub fn initialModel() Model {
    return .{};
}

pub fn main(init: std.process.Init) !void {
    std.log.info("shriflow shim v{d}, session module ready", .{session.platform.shimVersion()});

    const app_state = try App.create(std.heap.page_allocator, .{
        .name = "shriflow",
        .scene = shell_scene,
        .canvas_label = contracts.main_canvas_label,
        .update_fx = update,
        .init_fx = boot,
        .on_command = onCommand,
        .status_item = .{
            .title = "SF",
            .tooltip = "Shriflow",
            .items = &.{
                .{ .id = 1, .label = "Open Shriflow", .command = "app.show" },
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
}
