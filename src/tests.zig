//! P4 view tests — exercise the real markup dispatch path (no GUI): build the
//! view from a Model, find widgets by text/label/kind, dispatch the exact Msg a
//! press/toggle/change would, and assert the model transition + re-render. This
//! is the seam P3 relies on: the markup wires these Msgs, P3 fills the data.

const std = @import("std");
const native_sdk = @import("native_sdk");
const main = @import("main.zig");
const ui = @import("ui.zig");
const contracts = @import("contracts.zig");

const canvas = native_sdk.canvas;
const testing = std.testing;

const AppUi = main.AppUi;
const Model = main.Model;
const Msg = main.Msg;

const AppMarkup = canvas.MarkupView(Model, Msg);

fn buildTree(arena: std.mem.Allocator, model: *const Model) !AppUi.Tree {
    var view = try AppMarkup.init(arena, main.app_markup);
    var ui_builder = AppUi.init(arena);
    const node = view.build(&ui_builder, model) catch |err| {
        if (err == error.MarkupBuild) {
            std.debug.print("app.native:{d}:{d}: {s}\n", .{ view.diagnostic.line, view.diagnostic.column, view.diagnostic.message });
        }
        return err;
    };
    return ui_builder.finalize(node);
}

fn findByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) ?canvas.Widget {
    if (widget.kind == kind and std.mem.eql(u8, widget.text, text)) return widget;
    for (widget.children) |child| {
        if (findByText(child, kind, text)) |found| return found;
    }
    return null;
}

fn findByLabel(widget: canvas.Widget, kind: canvas.WidgetKind, label: []const u8) ?canvas.Widget {
    if (widget.kind == kind and std.mem.eql(u8, widget.semantics.label, label)) return widget;
    for (widget.children) |child| {
        if (findByLabel(child, kind, label)) |found| return found;
    }
    return null;
}

fn anyText(widget: canvas.Widget, text: []const u8) bool {
    if (widget.kind == .text and std.mem.eql(u8, widget.text, text)) return true;
    for (widget.children) |child| {
        if (anyText(child, text)) return true;
    }
    return false;
}

fn expectByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) !canvas.Widget {
    return findByText(widget, kind, text) orelse {
        std.debug.print("no {t} with text \"{s}\" - update this test if you changed app.native\n", .{ kind, text });
        return error.WidgetNotFound;
    };
}

fn expectByLabel(widget: canvas.Widget, kind: canvas.WidgetKind, label: []const u8) !canvas.Widget {
    return findByLabel(widget, kind, label) orelse {
        std.debug.print("no {t} labeled \"{s}\"\n", .{ kind, label });
        return error.WidgetNotFound;
    };
}

// update() takes the effects channel; the arms exercised here are pure model
// transitions that never touch fx (clipboard/timer arms are covered live by the
// automation smoke, not this fx-less helper).
fn dispatch(model: *Model, msg: Msg) void {
    const App = native_sdk.UiApp(Model, Msg);
    var fx: App.Effects = undefined;
    main.update(model, msg, &fx);
}

// -------------------------------------------------------------------- main

test "main window renders the greeting, zeroed stats, and the empty-history state" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .main;

    const tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Welcome back, Shri");
    // A fresh install is honestly 0/0/0 — thousands(total_words) is "0".
    _ = try expectByText(tree.root, .text, "0");
    _ = try expectByText(tree.root, .text, "total words");
    // No dictations yet → the empty state, never seed rows.
    _ = try expectByText(tree.root, .text, "No dictations yet");
    try testing.expect(!anyText(tree.root, "Let's ship the cream theme today and wire up the stat rail."));
}

test "the gear opens settings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .main;

    const tree = try buildTree(arena, &model);
    const gear = try expectByLabel(tree.root, .button, "Settings");
    dispatch(&model, tree.msgForPointer(gear.id, .up).?);
    try testing.expectEqual(ui.Route.settings, model.route);
}

test "a fresh install has no installed models and Download starts honestly" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;
    model.settings.stt_mode = .local;

    const tree = try buildTree(arena, &model);
    // Nothing is installed on a fresh install — every row says so explicitly,
    // and no false "Installed" chip renders anywhere.
    try testing.expect(anyText(tree.root, "Not installed"));
    try testing.expect(!anyText(tree.root, "Installed"));
    const dl = try expectByText(tree.root, .button, "Download");
    dispatch(&model, tree.msgForPointer(dl.id, .up).?);

    // The row is honestly "downloading" now — it never flips straight to
    // installed, and no fake-progress timer exists to advance it anymore.
    try testing.expect(model.dl_state[0] == .downloading);
    try testing.expectEqual(@as(f32, 0), model.dl_pct[0]);
}

test "a model you have not downloaded cannot be selected" {
    var model = main.initialModel();
    model.settings.stt_mode = .local;
    model.settings.local_model = contracts.Buf(64).init("small-q5_1"); // Balanced, absent

    // Parakeet is on disk; Quality is not. Tapping Quality must NOT point the
    // engine at a model that isn't there — that is what produced the bogus
    // "Transcription engine unavailable" at dictation time.
    model.dl_state[3] = .installed; // Parakeet
    dispatch(&model, .{ .pick_local_model = "large-v3-turbo-q5_0" });
    try testing.expectEqualStrings("small-q5_1", model.settings.local_model.slice());

    // The installed one selects fine.
    dispatch(&model, .{ .pick_local_model = "parakeet-tdt-0.6b-v2-int8" });
    try testing.expectEqualStrings("parakeet-tdt-0.6b-v2-int8", model.settings.local_model.slice());
    try testing.expect(model.selectedLocalInstalled());
    try testing.expect(!model.selectedLocalMissing());
}

test "finishing a download heals a selection pointed at an absent model" {
    var model = main.initialModel();
    model.settings.stt_mode = .local;
    // Fresh install: pointed at Balanced, which nobody has downloaded.
    try testing.expect(model.selectedLocalMissing());

    var fx: native_sdk.UiApp(Model, Msg).Effects = undefined;
    main.update(&model, .{
        .download = .{
            .model = contracts.Buf(64).init("base.en-q5_1"), // Light finishes
            .pct = 100,
            .done = true,
        },
    }, &fx);

    // The model you just downloaded is the one you meant to use.
    try testing.expectEqualStrings("base.en-q5_1", model.settings.local_model.slice());
    try testing.expect(!model.selectedLocalMissing());
}

test "a valid selection is never overridden by another download" {
    var model = main.initialModel();
    model.settings.stt_mode = .local;
    model.dl_state[2] = .installed; // Light, on disk
    model.settings.local_model = contracts.Buf(64).init("base.en-q5_1");
    try testing.expect(model.selectedLocalInstalled());

    var fx: native_sdk.UiApp(Model, Msg).Effects = undefined;
    main.update(&model, .{
        .download = .{
            .model = contracts.Buf(64).init("large-v3-turbo-q5_0"), // Quality finishes
            .pct = 100,
            .done = true,
        },
    }, &fx);

    // Still Light — downloading a second model must not hijack a working choice.
    try testing.expectEqualStrings("base.en-q5_1", model.settings.local_model.slice());
}

test "uninstalling a model takes two presses, and Cancel backs out of the first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;
    model.settings.stt_mode = .local;
    model.dl_state[0] = .installed; // Quality, on disk
    model.dl_pct[0] = 1;

    // An installed row offers to uninstall itself; nothing is armed yet.
    var tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Installed"));
    try testing.expect(!anyText(tree.root, "Delete 574 MB?"));
    const trash = try expectByLabel(tree.root, .button, "Uninstall model");
    dispatch(&model, tree.msgForPointer(trash.id, .up).?);
    try testing.expectEqual(@as(?usize, 0), model.confirm_delete);

    // Armed: the row asks before it destroys 574 MB. Still installed — one press
    // must never be enough.
    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Delete 574 MB?"));
    try testing.expect(model.dl_state[0] == .installed);
    const cancel = try expectByText(tree.root, .button, "Cancel");
    dispatch(&model, tree.msgForPointer(cancel.id, .up).?);
    try testing.expectEqual(@as(?usize, null), model.confirm_delete);

    // Backed out cleanly — the row is plain "Installed" again.
    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Installed"));
    try testing.expect(!anyText(tree.root, "Delete 574 MB?"));

    // Re-arm, then confirm: now it goes.
    dispatch(&model, .{ .ask_delete_model = "large-v3-turbo-q5_0" });
    tree = try buildTree(arena, &model);
    const del = try expectByText(tree.root, .button, "Delete");
    dispatch(&model, tree.msgForPointer(del.id, .up).?);
    try testing.expect(model.dl_state[0] == .available);
    try testing.expectEqual(@as(f32, 0), model.dl_pct[0]);
    try testing.expectEqual(@as(?usize, null), model.confirm_delete);

    // The row is honestly back to not-installed, offering a re-download.
    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Not installed"));
    _ = try expectByText(tree.root, .button, "Download");
}

test "leaving the model list disarms a pending delete" {
    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;
    model.settings.stt_mode = .local;
    model.dl_state[0] = .installed;

    // Walking away must never leave a row one stray click from destruction.
    dispatch(&model, .{ .ask_delete_model = "large-v3-turbo-q5_0" });
    dispatch(&model, .close_settings);
    try testing.expectEqual(@as(?usize, null), model.confirm_delete);

    dispatch(&model, .{ .ask_delete_model = "large-v3-turbo-q5_0" });
    dispatch(&model, .set_mode_cloud); // the list itself is gone
    try testing.expectEqual(@as(?usize, null), model.confirm_delete);

    dispatch(&model, .{ .ask_delete_model = "large-v3-turbo-q5_0" });
    dispatch(&model, .{ .select_section = .formatting });
    try testing.expectEqual(@as(?usize, null), model.confirm_delete);
}

test "a model mid-download cannot be deleted out from under its worker" {
    var model = main.initialModel();
    model.dl_state[0] = .downloading;
    model.dl_pct[0] = 0.5;

    dispatch(&model, .{ .delete_model = "large-v3-turbo-q5_0" });
    try testing.expect(model.dl_state[0] == .downloading);
    try testing.expectEqual(@as(f32, 0.5), model.dl_pct[0]);
}

// ---------------------------------------------------------------- settings

test "section tabs switch the settings body" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;

    var tree = try buildTree(arena, &model);
    const tab = try expectByText(tree.root, .toggle_button, "Formatting");
    dispatch(&model, tree.msgFor(tab.id, .toggle).?);
    try testing.expectEqual(ui.SettingsSection.formatting, model.settings_section);

    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Clean up transcripts"));
}

test "transcription mode switches to local and lists the on-device models with a selection" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;

    var tree = try buildTree(arena, &model);
    const local = try expectByText(tree.root, .toggle_button, "Local");
    dispatch(&model, tree.msgFor(local.id, .toggle).?);
    try testing.expect(model.isLocal());

    tree = try buildTree(arena, &model);
    // The unified list shows every on-device model by its friendly name, across
    // both local families…
    try testing.expect(anyText(tree.root, "Whisper · Quality"));
    try testing.expect(anyText(tree.root, "Whisper · Balanced"));
    try testing.expect(anyText(tree.root, "Whisper · Light"));
    try testing.expect(anyText(tree.root, "Parakeet · Fast"));
    // …and on a fresh install NOTHING reads as selected, because nothing is
    // downloaded. Badging the default model "Selected" would claim a choice that
    // dies the moment you dictate.
    try testing.expect(findByText(tree.root, .badge, "Selected") == null);

    // Once a model is really on disk, it becomes the live selection.
    model.dl_state[0] = .installed;
    model.settings.local_model = contracts.Buf(64).init("large-v3-turbo-q5_0");
    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .badge, "Selected");
}

test "opening the provider dropdown and picking an option updates settings" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;
    model.open_picker = .cloud_engine; // the <if> renders the anchored menu

    const tree = try buildTree(arena, &model);
    const opt = try expectByText(tree.root, .menu_item, "OpenAI");
    dispatch(&model, tree.msgForPointer(opt.id, .up).?);

    try testing.expectEqual(contracts.EngineId.openai, model.settings.cloud_engine);
    try testing.expectEqual(ui.Picker.none, model.open_picker); // picking closes it
}

test "Edit opens an inline editor on the row you pressed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;

    // Nothing is being edited, so no key field is on screen anywhere — the
    // default provider must not render a permanently-open editor.
    var tree = try buildTree(arena, &model);
    try testing.expect(findByLabel(tree.root, .text_field, "API key") == null);

    // Press Edit on a provider far down the list (this is the one that looked
    // dead: it used to retitle a field scrolled off the top of the page).
    dispatch(&model, .{ .edit_key = .vercel_gateway });
    try testing.expect(model.key_editing);
    try testing.expectEqual(contracts.EngineId.vercel_gateway, model.key_edit);

    // The editor exists now, and exactly one row owns it.
    tree = try buildTree(arena, &model);
    _ = try expectByLabel(tree.root, .text_field, "API key");
    const rows = model.providerRows(arena);
    var open: usize = 0;
    for (rows) |r| {
        if (r.editing) open += 1;
    }
    try testing.expectEqual(@as(usize, 1), open);

    // Cancel collapses it again.
    dispatch(&model, .cancel_key_edit);
    tree = try buildTree(arena, &model);
    try testing.expect(findByLabel(tree.root, .text_field, "API key") == null);
}

test "the save-key button is disabled until the draft has text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .transcription;
    model.key_editing = true; // the Save button only exists inside an OPEN row editor

    var tree = try buildTree(arena, &model);
    const save = try expectByText(tree.root, .button, "Save");
    // Disabled control yields a null dispatch.
    try testing.expect(tree.msgForPointer(save.id, .up) == null);

    // Type into the draft; Save becomes live and stores a masked key.
    model.key_draft.apply(.{ .insert_text = "gsk_live_test_key_9f3a" });
    tree = try buildTree(arena, &model);
    const save2 = try expectByText(tree.root, .button, "Save");
    dispatch(&model, tree.msgForPointer(save2.id, .up).?);
    try testing.expect(model.key_states[ui.providerIndex(.groq)].saved);
}

test "a recorded dictation renders a history row and updates stats" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .main;
    model.settings.onboarding_done = true;

    // Feed one JSONL line through the REAL load path (mirror → ring → stats),
    // exactly what boot()/recordHistory drive.
    main.buildHistory(&model, "{\"ts_ms\":1752240000000,\"duration_ms\":4200,\"words\":12,\"engine\":\"groq\",\"outcome\":\"injected\",\"app_bundle_id\":\"com.apple.TextEdit\",\"text\":\"ship the notch overlay today\",\"raw_text\":\"\",\"spans\":[]}\n");
    try testing.expect(model.hasHistory());
    try testing.expectEqual(@as(u64, 12), model.stats.total_words);

    const rows = model.historyRows(arena);
    try testing.expect(rows.len >= 2); // a day-group header + the entry
    try testing.expect(rows[0].is_header);

    // And the main window actually shows it — no more empty state.
    const tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "ship the notch overlay today"));
    try testing.expect(!anyText(tree.root, "No dictations yet"));
}

test "history stats stream over every line and the ring keeps the newest 200" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();

    // 1300 lines — past the old 1024-row stats buffer that silently froze
    // total_words, and past the 200-entry visible ring.
    var jsonl: std.ArrayList(u8) = .empty;
    for (0..1300) |i| {
        const line = try std.fmt.allocPrint(
            arena,
            "{{\"ts_ms\":{d},\"duration_ms\":1000,\"words\":2,\"engine\":\"groq\",\"outcome\":\"injected\",\"app_bundle_id\":\"\",\"text\":\"line {d}\",\"raw_text\":\"\",\"spans\":[]}}\n",
            .{ 1_752_240_000_000 + @as(i64, @intCast(i)) * 60_000, i },
        );
        try jsonl.appendSlice(arena, line);
    }
    main.buildHistory(&model, jsonl.items);

    // Stats count ALL 1300 dictations (2 words each), not just the first 1024.
    try testing.expectEqual(@as(u64, 2600), model.stats.total_words);
    // The visible ring holds exactly the newest 200, newest rendered first.
    try testing.expectEqual(@as(usize, 200), model.history_len);
    const rows = model.historyRows(arena);
    var newest_seen = false;
    for (rows) |r| {
        if (!r.is_header and std.mem.eql(u8, r.text, "line 1299")) newest_seen = true;
        try testing.expect(!std.mem.eql(u8, r.text, "line 0")); // oldest evicted
    }
    try testing.expect(newest_seen);
}

test "the recording-indicator toggle changes hud placement" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .behavior;
    try testing.expectEqual(contracts.HudPlacement.auto, model.settings.hud_placement);

    const tree = try buildTree(arena, &model);
    const notch = try expectByText(tree.root, .toggle_button, "Notch");
    dispatch(&model, tree.msgFor(notch.id, .toggle).?);
    try testing.expectEqual(contracts.HudPlacement.notch, model.settings.hud_placement);
}

test "a missing formatter key shows the add-AI-key guidance and Add key jumps to the editor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .main;

    // Fresh install: formatting is ON but its provider has no key → guidance.
    try testing.expect(model.formatterKeyMissing());
    var tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Dictations paste as spoken — add an AI key to auto-fix grammar and punctuation."));

    // "Add key" jumps to the key editor, preselected for the formatter
    // provider — WITHOUT flipping the transcription mode.
    model.settings.stt_mode = .local;
    const add = try expectByText(tree.root, .button, "Add key");
    dispatch(&model, tree.msgForPointer(add.id, .up).?);
    try testing.expectEqual(ui.Route.settings, model.route);
    try testing.expectEqual(ui.SettingsSection.transcription, model.settings_section);
    try testing.expectEqual(model.settings.formatter_engine, model.key_edit);
    try testing.expect(model.isLocal()); // mode untouched

    // The keys block renders in LOCAL mode too (cleanup still needs a key).
    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "API keys"));

    // Saving the formatter provider's key clears the guidance everywhere.
    model.key_states[ui.providerIndex(model.settings.formatter_engine)] = .{ .saved = true };
    try testing.expect(!model.formatterKeyMissing());
    model.route = .main;
    tree = try buildTree(arena, &model);
    try testing.expect(!anyText(tree.root, "Dictations paste as spoken — add an AI key to auto-fix grammar and punctuation."));
}

test "the dictation-sound toggle picks a theme (and Off silences it)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .behavior;
    try testing.expectEqual(contracts.SoundTheme.pop, model.settings.dictation_sound); // subtle default ON

    var tree = try buildTree(arena, &model);
    const glass = try expectByText(tree.root, .toggle_button, "Glass");
    dispatch(&model, tree.msgFor(glass.id, .toggle).?);
    try testing.expectEqual(contracts.SoundTheme.glass, model.settings.dictation_sound);

    tree = try buildTree(arena, &model);
    const off = try expectByText(tree.root, .toggle_button, "Off");
    dispatch(&model, tree.msgFor(off.id, .toggle).?);
    try testing.expectEqual(contracts.SoundTheme.off, model.settings.dictation_sound);
    // Off maps to no sounds at all — the pure seam the play hooks consult.
    try testing.expect(ui.soundStart(.off) == null);
    try testing.expect(ui.soundStop(.off) == null);
}

test "hiding the menu bar icon is a real, persisted setting" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .behavior;
    try testing.expect(!model.hideMenuBarIcon()); // shown by default

    const tree = try buildTree(arena, &model);
    const sw = try expectByLabel(tree.root, .switch_control, "Hide menu bar icon");
    dispatch(&model, tree.msgForPointer(sw.id, .up).?); // the REAL click path, not a synthetic .change
    try testing.expect(model.hideMenuBarIcon());

    // It must survive a round-trip through settings.json, or the icon comes back
    // on the next launch and the toggle is a lie.
    const store = main.session.settings_store;
    const json = try store.serialize(arena, &model.settings);
    const back = store.deserialize(arena, json);
    try testing.expect(back.hide_menu_bar_icon);
}

test "a behavior switch dispatches its toggle" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .behavior;
    try testing.expect(model.historyEnabled()); // default on

    const tree = try buildTree(arena, &model);
    const sw = try expectByLabel(tree.root, .switch_control, "Save history");
    dispatch(&model, tree.msgForPointer(sw.id, .up).?); // the REAL click path, not a synthetic .change
    try testing.expect(!model.historyEnabled());
}

// ---------------------------------------------------------------- keybinds

test "the keybind recorder captures a binding from P1's flow" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .keybinds;

    var tree = try buildTree(arena, &model);
    const record = try expectByText(tree.root, .button, "Record");
    dispatch(&model, tree.msgForPointer(record.id, .up).?);
    try testing.expect(model.capturingDictation());

    tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "Listening… press keys"));

    // P1 delivers the captured chord through the .platform event; it lands on
    // the dictation binding and clears the recorder.
    const chord = contracts.Binding{ .kind = .chord, .key_code = 49, .ctrl = true };
    dispatch(&model, .{ .platform = .{ .binding_captured = chord } });
    try testing.expectEqual(contracts.BindingKind.chord, model.settings.dictation_binding.kind);
    try testing.expectEqual(ui.Capturing.none, model.capturing);
}

// -------------------------------------------------------------- onboarding

test "onboarding renders three steps and finishes into the main window" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    // A fresh install is gated onto onboarding.
    try testing.expectEqual(ui.Route.onboarding, model.route);

    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Welcome to Shriflow");
    try testing.expect(anyText(tree.root, "Microphone"));
    try testing.expect(anyText(tree.root, "Accessibility"));
    try testing.expect(anyText(tree.root, "Input Monitoring"));

    // The "Open Settings" deep link exists per step (clicking it issues real
    // platform commands — opens System Settings — so we don't drive it here).
    _ = try expectByText(tree.root, .button, "Open Settings");
    // A granted permission arrives as a .permission platform event (P1 emits it
    // from the real TCC check); the onboarding chips reflect model.perms.
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .microphone, .state = .granted } } });
    try testing.expectEqual(contracts.PermState.granted, model.perms[0]);

    tree = try buildTree(arena, &model);
    const start = try expectByText(tree.root, .button, "Get started");
    dispatch(&model, tree.msgForPointer(start.id, .up).?);
    try testing.expect(model.settings.onboarding_done);
    try testing.expectEqual(ui.Route.main, model.route);
}

// ------------------------------------------------------------------ layout

test "each surface lays out through the canvas engine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    inline for (.{ ui.Route.main, ui.Route.settings, ui.Route.onboarding }) |route| {
        var model = main.initialModel();
        model.route = route;
        const tree = try buildTree(arena, &model);
        var nodes: [512]canvas.WidgetLayoutNode = undefined;
        const layout = try canvas.layoutWidgetTree(tree.root, native_sdk.geometry.RectF.init(0, 0, 960, 640), &nodes);
        try testing.expect(layout.nodes.len > 0);
    }
}

// ------------------------------------------- permission regression banner

test "revoked permissions surface a banner on main instead of dying silently" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.settings.onboarding_done = true;
    model.route = .main;

    // Boot instant: states are the .unknown placeholders and check_permissions
    // has not answered yet — no banner may flash.
    {
        const tree = try buildTree(arena, &model);
        try testing.expect(!anyText(tree.root, "Dictation is off — macOS revoked its permissions (app updates and rebuilds do this). Grant them again to dictate."));
    }

    // The re-check reports Input Monitoring gone (the classic post-rebuild TCC
    // reset): the main window must say so.
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .microphone, .state = .granted } } });
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .accessibility, .state = .granted } } });
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .input_monitoring, .state = .denied } } });
    {
        const tree = try buildTree(arena, &model);
        try testing.expect(anyText(tree.root, "Dictation is off — macOS revoked its permissions (app updates and rebuilds do this). Grant them again to dictate."));
        const fix = try expectByText(tree.root, .button, "Fix permissions");
        dispatch(&model, tree.msgForPointer(fix.id, .up).?);
        try testing.expectEqual(ui.Route.onboarding, model.route);
    }

    // All three granted again → the banner goes away.
    model.route = .main;
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .input_monitoring, .state = .granted } } });
    {
        const tree = try buildTree(arena, &model);
        try testing.expect(!anyText(tree.root, "Dictation is off — macOS revoked its permissions (app updates and rebuilds do this). Grant them again to dictate."));
    }
}

test "the keybinds recorder warns when the tap cannot hear keys" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    model.settings.onboarding_done = true;
    model.route = .settings;
    model.settings_section = .keybinds;
    dispatch(&model, .{ .platform = .{ .permission = .{ .kind = .accessibility, .state = .denied } } });

    const tree = try buildTree(arena, &model);
    try testing.expect(anyText(tree.root, "The recorder can't hear keys — Accessibility and Input Monitoring are off. Grant them, then record your shortcut."));
}

test "dismissing the keybind recorder disarms capture everywhere" {
    var model = main.initialModel();
    model.route = .settings;
    model.settings_section = .keybinds;

    // Cancel button.
    dispatch(&model, .capture_dictation);
    try testing.expectEqual(ui.Capturing.dictation, model.capturing);
    dispatch(&model, .cancel_capture);
    try testing.expectEqual(ui.Capturing.none, model.capturing);

    // Switching sections mid-capture.
    dispatch(&model, .capture_paste_last);
    try testing.expectEqual(ui.Capturing.paste_last, model.capturing);
    dispatch(&model, .{ .select_section = .behavior });
    try testing.expectEqual(ui.Capturing.none, model.capturing);

    // Leaving settings mid-capture.
    model.settings_section = .keybinds;
    dispatch(&model, .capture_dictation);
    dispatch(&model, .close_settings);
    try testing.expectEqual(ui.Capturing.none, model.capturing);
}
