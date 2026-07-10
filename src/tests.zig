const std = @import("std");
const native_sdk = @import("native_sdk");
const main = @import("main.zig");

const canvas = native_sdk.canvas;
const testing = std.testing;

const AppUi = main.AppUi;
const Model = main.Model;
const Msg = main.Msg;

const AppMarkup = canvas.MarkupView(Model, Msg);

fn buildTree(arena: std.mem.Allocator, model: *const Model) !AppUi.Tree {
    var view = try AppMarkup.init(arena, main.app_markup);
    var ui = AppUi.init(arena);
    const node = view.build(&ui, model) catch |err| {
        if (err == error.MarkupBuild) {
            std.debug.print("app.native:{d}:{d}: {s}\n", .{ view.diagnostic.line, view.diagnostic.column, view.diagnostic.message });
        }
        return err;
    };
    return ui.finalize(node);
}

fn findByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) ?canvas.Widget {
    if (widget.kind == kind and std.mem.eql(u8, widget.text, text)) return widget;
    for (widget.children) |child| {
        if (findByText(child, kind, text)) |found| return found;
    }
    return null;
}

fn expectByText(widget: canvas.Widget, kind: canvas.WidgetKind, text: []const u8) !canvas.Widget {
    return findByText(widget, kind, text) orelse {
        std.debug.print("no {t} with text \"{s}\" - if you changed app.native, update this test\n", .{ kind, text });
        return error.WidgetNotFound;
    };
}

// P0 pipeline stand-in: a Msg dispatched from the markup drives the model
// through the typed dispatch path (the same seam P4's real views use).
test "the shell view renders and dispatches through typed messages" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var model = main.initialModel();
    var fx_stub: [0]u8 = undefined;
    _ = &fx_stub;

    var tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "Welcome back, Shri");
    _ = try expectByText(tree.root, .text, "0 taps recorded");

    const button = try expectByText(tree.root, .button, "Settings");
    dispatchForTest(&model, tree.msgForPointer(button.id, .up).?);
    try testing.expectEqual(@as(i64, 1), model.taps);

    tree = try buildTree(arena, &model);
    _ = try expectByText(tree.root, .text, "1 taps recorded");
}

test "the view lays out through the canvas engine" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();

    var model = main.initialModel();
    const tree = try buildTree(arena_state.allocator(), &model);

    var nodes: [128]canvas.WidgetLayoutNode = undefined;
    const layout = try canvas.layoutWidgetTree(tree.root, native_sdk.geometry.RectF.init(0, 0, 960, 640), &nodes);
    try testing.expect(layout.nodes.len > 0);
}

// update() takes the effects channel; tests that only exercise model
// transitions pass a scratch Effects value the arm never uses.
fn dispatchForTest(model: *Model, msg: Msg) void {
    const App = native_sdk.UiApp(Model, Msg);
    var fx: App.Effects = undefined;
    // .tap and other pure arms never touch fx; arms that do are tested via
    // the fake executor pattern (native-ui skill, "Test effects").
    main.update(model, msg, &fx);
}
