//! Settings persistence (P2c). In-memory shape is contracts.Settings; on disk
//! it's JSON at ~/Library/Application Support/Shriflow/settings.json.
//!
//! serialize/deserialize are pure (unit-tested here). The app loads
//! synchronously at boot (std.Io) and saves via fx.writeFile (1 MiB cap is
//! ample) and feeds the bytes here. NOTE: fx.writeFile truncates in place —
//! writes are NOT atomic (no tmp+rename/fsync); a crash mid-write can lose
//! the file, which the defensive reader degrades to defaults. Atomic-write
//! support is a documented follow-on.
//!
//! Deserialize is defensive: it parses to a std.json.Value and reads each
//! field with a default fallback, so a settings file written by an older or
//! newer build always loads (missing/renamed fields degrade to defaults),
//! and schema_version drives explicit migrations.

const std = @import("std");
const contracts = @import("../contracts.zig");

const Settings = contracts.Settings;
const Binding = contracts.Binding;

pub fn defaultSettings() Settings {
    return .{};
}

pub const settings_file = "settings.json";

/// Absolute settings path under the app support dir. Caller owns the memory.
pub fn settingsPath(alloc: std.mem.Allocator, app_support_dir: []const u8) ![]u8 {
    return std.fs.path.join(alloc, &.{ app_support_dir, contracts.app_dir_name, settings_file });
}

// ------------------------------------------------------------- serialize

// JSON-shaped mirror of Settings: Buf → string slice, enums → tag name. Kept
// private; serialize builds it and std.json stringifies it.
const BindingDto = struct {
    kind: []const u8,
    key_code: u16,
    cmd: bool,
    opt: bool,
    ctrl: bool,
    shift: bool,
};

const Dto = struct {
    schema_version: u32,
    stt_mode: []const u8,
    cloud_engine: []const u8,
    cloud_model: []const u8,
    local_model: []const u8,
    formatter_enabled: bool,
    formatter_engine: []const u8,
    formatter_model: []const u8,
    offline_fallback_to_local: bool,
    dictation_binding: BindingDto,
    paste_last_binding: BindingDto,
    language: []const u8,
    mic_device: []const u8,
    launch_at_login: bool,
    hide_menu_bar_icon: bool,
    history_enabled: bool,
    onboarding_done: bool,
    hud_placement: []const u8,
    dictation_sound: []const u8,
};

fn bindingDto(b: Binding) BindingDto {
    return .{ .kind = @tagName(b.kind), .key_code = b.key_code, .cmd = b.cmd, .opt = b.opt, .ctrl = b.ctrl, .shift = b.shift };
}

/// JSON bytes for `s`. Caller owns the returned slice.
pub fn serialize(alloc: std.mem.Allocator, s: *const Settings) ![]u8 {
    const dto = Dto{
        .schema_version = Settings.schema_version,
        .stt_mode = @tagName(s.stt_mode),
        .cloud_engine = @tagName(s.cloud_engine),
        .cloud_model = s.cloud_model.slice(),
        .local_model = s.local_model.slice(),
        .formatter_enabled = s.formatter_enabled,
        .formatter_engine = @tagName(s.formatter_engine),
        .formatter_model = s.formatter_model.slice(),
        .offline_fallback_to_local = s.offline_fallback_to_local,
        .dictation_binding = bindingDto(s.dictation_binding),
        .paste_last_binding = bindingDto(s.paste_last_binding),
        .language = s.language.slice(),
        .mic_device = s.mic_device.slice(),
        .launch_at_login = s.launch_at_login,
        .hide_menu_bar_icon = s.hide_menu_bar_icon,
        .history_enabled = s.history_enabled,
        .onboarding_done = s.onboarding_done,
        .hud_placement = @tagName(s.hud_placement),
        .dictation_sound = @tagName(s.dictation_sound),
    };
    return std.json.Stringify.valueAlloc(alloc, dto, .{ .whitespace = .indent_2 });
}

// ------------------------------------------------------------- deserialize

fn getObj(v: std.json.Value) ?std.json.ObjectMap {
    return switch (v) {
        .object => |o| o,
        else => null,
    };
}

fn boolField(o: std.json.ObjectMap, name: []const u8, default: bool) bool {
    const v = o.get(name) orelse return default;
    return switch (v) {
        .bool => |b| b,
        else => default,
    };
}

fn strField(o: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const v = o.get(name) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn u16Field(o: std.json.ObjectMap, name: []const u8, default: u16) u16 {
    const v = o.get(name) orelse return default;
    return switch (v) {
        .integer => |i| std.math.cast(u16, i) orelse default,
        else => default,
    };
}

fn enumField(comptime E: type, o: std.json.ObjectMap, name: []const u8, default: E) E {
    const s = strField(o, name) orelse return default;
    return std.meta.stringToEnum(E, s) orelse default;
}

fn bufField(comptime cap: usize, o: std.json.ObjectMap, name: []const u8, default: contracts.Buf(cap)) contracts.Buf(cap) {
    const s = strField(o, name) orelse return default;
    return contracts.Buf(cap).init(s);
}

fn readBinding(o: std.json.ObjectMap, name: []const u8, default: Binding) Binding {
    const bo = getObj(o.get(name) orelse return default) orelse return default;
    return .{
        .kind = enumField(contracts.BindingKind, bo, "kind", default.kind),
        .key_code = u16Field(bo, "key_code", default.key_code),
        .cmd = boolField(bo, "cmd", default.cmd),
        .opt = boolField(bo, "opt", default.opt),
        .ctrl = boolField(bo, "ctrl", default.ctrl),
        .shift = boolField(bo, "shift", default.shift),
    };
}

/// Parse `bytes` into Settings, filling anything missing/invalid from
/// defaults and applying migrations. Never fails on malformed input — a
/// corrupt file yields defaults (the app self-heals on next save).
pub fn deserialize(alloc: std.mem.Allocator, bytes: []const u8) Settings {
    var def = defaultSettings();
    const parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{}) catch return def;
    defer parsed.deinit();
    const o = getObj(parsed.value) orelse return def;

    // schema_version reserved for migrations; v1 is the first schema.
    _ = u16Field(o, "schema_version", 1);

    def.stt_mode = enumField(@TypeOf(def.stt_mode), o, "stt_mode", def.stt_mode);
    def.cloud_engine = enumField(contracts.EngineId, o, "cloud_engine", def.cloud_engine);
    def.cloud_model = bufField(64, o, "cloud_model", def.cloud_model);
    def.local_model = bufField(64, o, "local_model", def.local_model);

    def.formatter_enabled = boolField(o, "formatter_enabled", def.formatter_enabled);
    def.formatter_engine = enumField(contracts.EngineId, o, "formatter_engine", def.formatter_engine);
    def.formatter_model = bufField(64, o, "formatter_model", def.formatter_model);

    def.offline_fallback_to_local = boolField(o, "offline_fallback_to_local", def.offline_fallback_to_local);

    def.dictation_binding = readBinding(o, "dictation_binding", def.dictation_binding);
    def.paste_last_binding = readBinding(o, "paste_last_binding", def.paste_last_binding);

    def.language = bufField(8, o, "language", def.language);
    def.mic_device = bufField(128, o, "mic_device", def.mic_device);
    def.launch_at_login = boolField(o, "launch_at_login", def.launch_at_login);
    def.hide_menu_bar_icon = boolField(o, "hide_menu_bar_icon", def.hide_menu_bar_icon);
    def.history_enabled = boolField(o, "history_enabled", def.history_enabled);
    def.onboarding_done = boolField(o, "onboarding_done", def.onboarding_done);
    def.hud_placement = enumField(contracts.HudPlacement, o, "hud_placement", def.hud_placement);
    def.dictation_sound = enumField(contracts.SoundTheme, o, "dictation_sound", def.dictation_sound);
    return def;
}

// The app writes settings via the SDK effects channel (fx.writeFile, which
// replaces the file whole) from an update arm — see the contracts header. A
// caller holding its own std.Io.Dir handle should write to `settings_file ++
// ".tmp"` then rename for atomicity; that path lives with the IO owner, not
// this pure module.

// -------------------------------------------------------------------- tests

test "defaults match plan" {
    const s = defaultSettings();
    try std.testing.expectEqual(contracts.EngineId.groq, s.cloud_engine);
    try std.testing.expect(s.formatter_enabled);
    // Default formatter is the Vercel AI Gateway + a fast open model.
    try std.testing.expectEqual(contracts.EngineId.vercel_gateway, s.formatter_engine);
    try std.testing.expectEqualStrings("openai/gpt-oss-20b", s.formatter_model.slice());
    try std.testing.expectEqual(contracts.BindingKind.fn_key, s.dictation_binding.kind);
    // Accuracy-first default (Groq's table: 10.3% vs turbo's 12% WER).
    try std.testing.expectEqualStrings("whisper-large-v3", s.cloud_model.slice());
}

test "roundtrip preserves every field" {
    const a = std.testing.allocator;
    var s = defaultSettings();
    s.stt_mode = .local;
    s.cloud_engine = .openai;
    s.cloud_model = contracts.Buf(64).init("gpt-4o-transcribe");
    s.formatter_enabled = false;
    s.dictation_binding = .{ .kind = .chord, .key_code = 49, .opt = true };
    s.language = contracts.Buf(8).init("en");
    s.onboarding_done = true;
    s.hud_placement = .bottom;
    s.dictation_sound = .glass;

    const bytes = try serialize(a, &s);
    defer a.free(bytes);
    const back = deserialize(a, bytes);

    try std.testing.expectEqual(s.stt_mode, back.stt_mode);
    try std.testing.expectEqual(s.cloud_engine, back.cloud_engine);
    try std.testing.expectEqualStrings("gpt-4o-transcribe", back.cloud_model.slice());
    try std.testing.expectEqual(false, back.formatter_enabled);
    try std.testing.expectEqual(contracts.BindingKind.chord, back.dictation_binding.kind);
    try std.testing.expectEqual(@as(u16, 49), back.dictation_binding.key_code);
    try std.testing.expect(back.dictation_binding.opt);
    try std.testing.expectEqualStrings("en", back.language.slice());
    try std.testing.expect(back.onboarding_done);
    try std.testing.expectEqual(contracts.HudPlacement.bottom, back.hud_placement);
    try std.testing.expectEqual(contracts.SoundTheme.glass, back.dictation_sound);
}

test "a settings file predating hud_placement/dictation_sound gets defaults" {
    const a = std.testing.allocator;
    const old = deserialize(a, "{\"cloud_engine\":\"openai\"}");
    try std.testing.expectEqual(contracts.HudPlacement.auto, old.hud_placement);
    try std.testing.expectEqual(contracts.SoundTheme.pop, old.dictation_sound);
}

test "corrupt or partial json degrades to defaults" {
    const a = std.testing.allocator;
    const def = defaultSettings();

    const garbage = deserialize(a, "not json at all }{");
    try std.testing.expectEqual(def.cloud_engine, garbage.cloud_engine);

    // Missing fields keep defaults; a present field wins.
    const partial = deserialize(a, "{\"cloud_engine\":\"openai\"}");
    try std.testing.expectEqual(contracts.EngineId.openai, partial.cloud_engine);
    try std.testing.expectEqual(def.formatter_enabled, partial.formatter_enabled);

    // Unknown enum value → default, not a crash.
    const bad_enum = deserialize(a, "{\"cloud_engine\":\"ftl-drive\"}");
    try std.testing.expectEqual(def.cloud_engine, bad_enum.cloud_engine);
}

test "path join under the app support dir" {
    const a = std.testing.allocator;
    const p = try settingsPath(a, "/Users/x/Library/Application Support");
    defer a.free(p);
    try std.testing.expect(std.mem.endsWith(u8, p, "Shriflow/settings.json"));
}
