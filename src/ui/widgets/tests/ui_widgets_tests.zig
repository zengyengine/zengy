//! Headless Tests for `ui-widgets` (`src/ui/widgets/tests/ui_widgets_tests.zig`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");

test "IME preedit retains idle composition without changing committed text or undo" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();
    var input = window.InputService{};
    const tb = try rt.tree.createNode(null, .{ .id = "ime-retained", .kind = .textbox, .focusable = true, .style = .{ .width = 180, .height = 32 } });
    _ = try mgr.attach(rt.tree.idOf(tb).?, "edit", .{ .text_input = .{} });
    rt.tree.setFocus(tb, true);
    input.injectTextEditing("abc", 1, 1);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    const edit = &mgr.findByTag("edit").?.behavior.text_input.edit;
    try testing.expectEqualStrings("abc", edit.preedit[0..edit.preedit_len]);
    try testing.expectEqual(@as(i32, 1), edit.preedit_selection_len);
    try testing.expectEqualStrings("", rt.tree.nodes.items[tb].text);
    try testing.expectEqual(@as(u8, 0), edit.undo_count);
    input.beginFrame();
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    try testing.expectEqualStrings("abc", edit.preedit[0..edit.preedit_len]);
    input.injectTextEditing("", 0, 0);
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqual(@as(usize, 0), edit.preedit_len);
    input.beginFrame();
    input.injectTextEditing("def", 0, 0);
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    input.beginFrame();
    input.injectText("done");
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqualStrings("done", rt.tree.nodes.items[tb].text);
    try testing.expectEqual(@as(usize, 0), edit.preedit_len);
    input.beginFrame();
    input.injectTextEditing("again", 0, 0);
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    input.beginFrame();
    input.injectKey(window.KeyCode.backspace, true);
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqualStrings("done", rt.tree.nodes.items[tb].text);
    try testing.expectEqualStrings("again", edit.preedit[0..edit.preedit_len]);
    rt.tree.setFocus(null, false);
    input.beginFrame();
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqual(@as(usize, 0), edit.preedit_len);
    try testing.expectEqualStrings("done", rt.tree.nodes.items[tb].text);
}

test "focused textbox updates IME caret and clears it after focus loss or hiding" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();
    var input = window.InputService{};
    const tb = try rt.tree.createNode(null, .{ .id = "ime", .kind = .textbox, .focusable = true, .style = .{ .width = 180, .height = 32 } });
    _ = try mgr.attach(rt.tree.idOf(tb).?, "edit", .{ .text_input = .{} });
    rt.tree.setFocus(tb, true);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    const first = input.text_input_area.?;
    input.beginFrame();
    input.injectText("abc");
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    try testing.expect(input.text_input_area.?.x > first.x);
    try testing.expect(input.text_input_area.?.height > 0);
    rt.tree.setFocus(null, false);
    input.beginFrame();
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expect(input.text_input_area == null);
    rt.tree.setFocus(tb, true);
    rt.tree.setVisibility(tb, false);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    try testing.expect(input.text_input_area == null);
}

test "WidgetManager syncs inline preedit painting, IME caret area, password masking, and lifecycle" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();
    var input = window.InputService{};

    const tb = try rt.tree.createNode(null, .{
        .id = "ime-paint",
        .kind = .textbox,
        .text = "ab",
        .focusable = true,
        .style = .{ .position = .absolute, .left = 10, .top = 10, .width = 180, .height = 32, .padding = 4 },
    });
    _ = try mgr.attach(rt.tree.idOf(tb).?, "edit", .{ .text_input = .{} });
    rt.tree.setFocus(tb, true);
    rt.tree.text_cursor = 1; // "a" | "b"
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    const base_area = input.text_input_area.?;

    // Start IME preedit in the middle of "ab" -> composed "axyb" with selection on "y".
    input.beginFrame();
    input.injectTextEditing("xy", 1, 1);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);

    const edit = &mgr.findByTag("edit").?.behavior.text_input.edit;
    try testing.expectEqualStrings("ab", rt.tree.nodes.items[tb].text);
    try testing.expectEqual(@as(u8, 0), edit.undo_count);
    try testing.expectEqualStrings("xy", rt.tree.activePreedit());
    try testing.expect(input.text_input_area.?.x > base_area.x);

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    try rt.paint(frame_alloc, &cmds);
    var saw_composed = false;
    var saw_underline = false;
    for (cmds.items) |cmd| {
        if (cmd == .text and std.mem.eql(u8, cmd.text.content, "axyb")) saw_composed = true;
        // Default font_scale is 2.0: 2 chars * (4.4 * 2.0) = 17.6px underline.
        if (cmd == .rect and @abs(cmd.rect.height - 1.0) < 0.01 and @abs(cmd.rect.width - 17.6) < 0.02) saw_underline = true;
    }
    try testing.expect(saw_composed and saw_underline);

    // Idle frame preserves inline preedit painting and caret area.
    input.beginFrame();
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
    try testing.expectEqualStrings("xy", rt.tree.activePreedit());
    try testing.expect(input.text_input_area.?.x > base_area.x);

    // Explicit cancel clears inline preedit and restores base caret area.
    input.beginFrame();
    input.injectTextEditing("", 0, 0);
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqualStrings("", rt.tree.activePreedit());
    try testing.expectEqual(base_area.x, input.text_input_area.?.x);

    cmds.clearRetainingCapacity();
    try rt.paint(frame_alloc, &cmds);
    var saw_committed = false;
    for (cmds.items) |cmd| {
        if (cmd == .text and std.mem.eql(u8, cmd.text.content, "ab")) saw_committed = true;
    }
    try testing.expect(saw_committed);

    // Password field bound to WidgetManager masks inline preedit.
    const pw = try rt.tree.createNode(null, .{
        .id = "ime-pw",
        .kind = .textbox,
        .text = "x",
        .mask_char = '*',
        .focusable = true,
        .style = .{ .position = .absolute, .left = 10, .top = 60, .width = 180, .height = 32, .padding = 4 },
    });
    _ = try mgr.attach(rt.tree.idOf(pw).?, "pw", .{ .text_input = .{} });
    rt.tree.setFocus(pw, true);
    input.beginFrame();
    input.injectTextEditing("pass", 0, 4);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);

    cmds.clearRetainingCapacity();
    try rt.paint(frame_alloc, &cmds);
    var saw_pw_masked = false;
    for (cmds.items) |cmd| {
        if (cmd == .text) {
            try testing.expect(std.mem.indexOf(u8, cmd.text.content, "pass") == null);
            if (std.mem.eql(u8, cmd.text.content, "*****")) saw_pw_masked = true;
        }
    }
    try testing.expect(saw_pw_masked);

    // Focus loss clears tree preedit and IME input area.
    rt.tree.setFocus(null, false);
    input.beginFrame();
    try mgr.processFrame(&rt.tree, &input, null, 400, 300);
    try testing.expectEqualStrings("", rt.tree.activePreedit());
    try testing.expect(input.text_input_area == null);
}

test "color conversions round-trip sRGBA <-> HSLA/HWBA and hex" {
    const col = graphics.Color{ .r = 0.024, .g = 0.373, .b = 0.275, .a = 0.702 };
    var buf: [16]u8 = undefined;
    const hex = try ui_widgets.color.formatHexRgba(col, &buf);
    const parsed = ui_widgets.color.parseHexRgba(hex).?;
    try testing.expectApproxEqAbs(col.r, parsed.r, 0.01);
    try testing.expectApproxEqAbs(col.g, parsed.g, 0.01);
    try testing.expectApproxEqAbs(col.b, parsed.b, 0.01);
    try testing.expectApproxEqAbs(col.a, parsed.a, 0.01);

    const hsla = ui_widgets.color.srgbaToHsla(col);
    const back_hsl = ui_widgets.color.hslaToSrgba(hsla);
    try testing.expectApproxEqAbs(col.r, back_hsl.r, 0.01);
    try testing.expectApproxEqAbs(col.g, back_hsl.g, 0.01);
    try testing.expectApproxEqAbs(col.b, back_hsl.b, 0.01);

    const hwba = ui_widgets.color.srgbaToHwba(col);
    const back_hwb = ui_widgets.color.hwbaToSrgba(hwba);
    try testing.expectApproxEqAbs(col.r, back_hwb.r, 0.01);
    try testing.expectApproxEqAbs(col.g, back_hwb.g, 0.01);
    try testing.expectApproxEqAbs(col.b, back_hwb.b, 0.01);
}

test "WidgetManager headless button, fast-click checkbox, radio group, and slider drag" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.registerModule(ui_widgets.module());
    try app.initialize();

    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const input = @as(*window.InputService, @ptrCast(@alignCast(@constCast((try app.services.getService("engine.input", 1)).api_ptr))));

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 300, .height = 200 } });
    const cb_idx = try tree.createNode(root, .{ .id = "cb", .kind = .button, .style = .{ .height = 24 } });
    const r1_idx = try tree.createNode(root, .{ .id = "r1", .kind = .button, .style = .{ .height = 24 } });
    const r2_idx = try tree.createNode(root, .{ .id = "r2", .kind = .button, .style = .{ .height = 24 } });
    const sl_idx = try tree.createNode(root, .{ .id = "sl", .kind = .custom, .style = .{ .height = 24 } });

    const cb_id = tree.idOf(cb_idx).?;
    const r1_id = tree.idOf(r1_idx).?;
    const r2_id = tree.idOf(r2_idx).?;
    const sl_id = tree.idOf(sl_idx).?;

    _ = try mgr.attach(cb_id, "fast_cb", .{ .checkbox = .{ .fast_click = true } });
    _ = try mgr.attach(r1_id, "radio1", .{ .radio = .{ .group_id = 1, .checked = true } });
    _ = try mgr.attach(r2_id, "radio2", .{ .radio = .{ .group_id = 1, .checked = false } });
    _ = try mgr.attach(sl_id, "slider", .{ .slider = .{ .value = 0, .range = .{ .min = 0, .max = 100 } } });

    tree.layoutTree(300, 200);

    // 1. Fast-click checkbox toggles immediately on press.
    const cb_rect = tree.nodes.items[cb_idx].layout;
    input.beginFrame();
    input.injectMouseMove(cb_rect.x + 5, cb_rect.y + 5);
    input.injectMouseButton(.left, true);
    try mgr.processFrame(tree, input, null, 300, 200);
    try testing.expect(tree.nodes.items[cb_idx].checked);

    // Release mouse.
    input.beginFrame();
    input.injectMouseButton(.left, false);
    try mgr.processFrame(tree, input, null, 300, 200);

    // 2. Radio2 click deselects Radio1.
    const r2_rect = tree.nodes.items[r2_idx].layout;
    input.beginFrame();
    input.injectMouseMove(r2_rect.x + 5, r2_rect.y + 5);
    input.injectMouseButton(.left, true);
    try mgr.processFrame(tree, input, null, 300, 200);
    input.beginFrame();
    input.injectMouseButton(.left, false);
    try mgr.processFrame(tree, input, null, 300, 200);
    try testing.expect(!tree.nodes.items[r1_idx].checked);
    try testing.expect(tree.nodes.items[r2_idx].checked);

    // 3. Slider drag to midpoint (~50.0) even when mouse moves vertically outside rect (pointer capture).
    const sl_rect = tree.nodes.items[sl_idx].layout;
    input.beginFrame();
    input.injectMouseMove(sl_rect.x + 2, sl_rect.y + 10);
    input.injectMouseButton(.left, true);
    try mgr.processFrame(tree, input, null, 300, 200);

    input.beginFrame();
    input.injectMouseMove(sl_rect.x + sl_rect.width * 0.5, sl_rect.y + 80);
    try mgr.processFrame(tree, input, null, 300, 200);
    try testing.expectApproxEqAbs(@as(f64, 50.0), mgr.findByNode(sl_id).?.behavior.slider.value, 1.0);

    // 4. Integer NumberInput accumulates sub-integer drag deltas across frames without rounding back to 0.
    input.beginFrame();
    input.injectMouseButton(.left, false);
    try mgr.processFrame(tree, input, null, 300, 200);

    const ni_idx = try tree.createNode(root, .{ .id = "ni", .kind = .custom, .style = .{ .height = 24 } });
    const ni_id = tree.idOf(ni_idx).?;
    _ = try mgr.attach(ni_id, "int_input", .{ .number_input = .{ .value = .{ .i32 = 0 }, .step = 0.05 } });
    tree.layoutTree(300, 200);
    const ni_rect = tree.nodes.items[ni_idx].layout;

    input.beginFrame();
    input.injectMouseMove(ni_rect.x + 5, ni_rect.y + 5);
    input.injectMouseButton(.left, true);
    try mgr.processFrame(tree, input, null, 300, 200);

    // 5 small 2px drags = 10px total -> should reach 5 (0.5 per px).
    for (1..6) |step_i| {
        input.beginFrame();
        input.injectMouseMove(ni_rect.x + 5 + @as(f32, @floatFromInt(step_i * 2)), ni_rect.y + 5);
        try mgr.processFrame(tree, input, null, 300, 200);
    }
    try testing.expectEqual(@as(i32, 5), mgr.findByNode(ni_id).?.behavior.number_input.value.i32);
}

test "WidgetManager node index: attach replaces in place, finds in O(1), and survives clear" {
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();

    const n = 2000;
    for (0..n) |i| {
        const id: ui_core.UiNodeId = .{ .index = @intCast(i), .generation = 1 };
        const slot = try mgr.attach(id, "w", .{ .button = .{} });
        try testing.expectEqual(i, slot);
    }
    const mid: ui_core.UiNodeId = .{ .index = 1234, .generation = 1 };
    try testing.expectEqual(@as(usize, 1234), try mgr.attach(mid, "replaced", .{ .button = .{} }));
    try testing.expectEqual(@as(usize, n), mgr.bindings.items.len);
    try testing.expectEqualStrings("replaced", mgr.findByNode(mid).?.tag);
    // Same index, different generation is a different (stale) node.
    try testing.expect(mgr.findByNode(.{ .index = 1234, .generation = 2 }) == null);

    mgr.clear();
    try testing.expect(mgr.findByNode(mid) == null);
    try testing.expectEqual(@as(usize, 0), try mgr.attach(mid, "", .{ .button = .{} }));
}

test "TextEditState never truncates undo snapshots and clips paste on UTF-8 boundaries" {
    var st: ui_widgets.text_edit.TextEditState = .{};
    st.pushUndo("short");
    try testing.expectEqual(@as(u8, 1), st.undo_count);
    // Oversized text clears history rather than recording a truncated copy.
    const long: [200]u8 = @splat('x');
    st.pushUndo(&long);
    try testing.expectEqual(@as(u8, 0), st.undo_count);

    const clip = ui_widgets.text_edit.TextEditState.clipPaste;
    try testing.expectEqualStrings("ab", clip("abcdef", 2, true));
    // 'é' is 2 bytes: room for 2 bytes after 'a' must not split it.
    try testing.expectEqualStrings("a", clip("aé", 2, true));
    try testing.expectEqualStrings("aé", clip("aé", 3, true));
    try testing.expectEqualStrings("one", clip("one\ntwo", 100, false));
    try testing.expectEqualStrings("one\ntwo", clip("one\ntwo", 100, true));
}

test "NumberInput confirms by Tab with a final event, rejects non-finite text, and caret blinks by elapsed time" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.registerModule(ui_widgets.module());
    try app.initialize();
    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const input = @as(*window.InputService, @ptrCast(@alignCast(@constCast((try app.services.getService("engine.input", 1)).api_ptr))));

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 300, .height = 200 } });
    const ni_idx = try tree.createNode(root, .{ .id = "ni", .kind = .textbox, .focusable = true, .style = .{ .height = 24 } });
    const other_idx = try tree.createNode(root, .{ .id = "other", .kind = .button, .style = .{ .height = 24 } });
    const ni_id = tree.idOf(ni_idx).?;
    _ = try mgr.attach(ni_id, "num", .{ .number_input = .{ .value = .{ .f64 = 1.0 }, .range = .{ .min = 0, .max = 100 }, .mode = .editing } });
    _ = other_idx;
    tree.layoutTree(300, 200);
    tree.focused_node = ni_idx;
    try tree.setNodeText(ni_idx, "42");

    input.beginFrame();
    input.injectKey(window.KeyCode.tab, true);
    try mgr.processFrame(tree, input, null, 300, 200);

    const ni = mgr.findByNode(ni_id).?.behavior.number_input;
    try testing.expectEqual(@as(f64, 42.0), ni.value.f64);
    try testing.expect(ni.mode == .idle);
    var finals: usize = 0;
    for (mgr.eventsSlice()) |ev| {
        if (std.meta.eql(ev.node, ni_id) and ev.is_final) finals += 1;
    }
    try testing.expectEqual(@as(usize, 1), finals);

    // "nan"/"inf" parse as floats but must never become the value.
    mgr.findByNode(ni_id).?.behavior.number_input.mode = .editing;
    tree.focused_node = ni_idx;
    try tree.setNodeText(ni_idx, "nan");
    input.beginFrame();
    input.injectKey(window.KeyCode.tab, true);
    try mgr.processFrame(tree, input, null, 300, 200);
    try testing.expectEqual(@as(f64, 42.0), mgr.findByNode(ni_id).?.behavior.number_input.value.f64);

    // Caret phase advances by elapsed time: 2 frames of 100 ms -> 0.2, regardless of frame count.
    tree.focused_node = ni_idx;
    tree.caret_phase = 0.0;
    input.beginFrame();
    try mgr.processFrameWithDt(tree, input, null, 300, 200, 100.0);
    input.beginFrame();
    try mgr.processFrameWithDt(tree, input, null, 300, 200, 100.0);
    try testing.expectApproxEqAbs(@as(f32, 0.2), tree.caret_phase, 0.001);
}

test "clicking empty space or plain chrome blurs the focused text input" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.registerModule(ui_widgets.module());
    try app.initialize();
    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const input = @as(*window.InputService, @ptrCast(@alignCast(@constCast((try app.services.getService("engine.input", 1)).api_ptr))));

    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel, .style = .{ .width = 300, .height = 300 } });
    const tb = try tree.createNode(root, .{ .id = "tb", .kind = .textbox, .style = .{ .height = 24 } });
    const chrome = try tree.createNode(root, .{ .id = "chrome", .kind = .panel, .pickable = true, .style = .{ .height = 40 } });
    tree.layoutTree(300, 300);

    const click = struct {
        fn at(i: *window.InputService, m: *ui_widgets.WidgetManager, t: *ui_core.UiTree, x: f32, y: f32) !void {
            i.beginFrame();
            i.injectMouseMove(x, y);
            i.injectMouseButton(.left, true);
            try m.processFrame(t, i, null, 300, 300);
            i.beginFrame();
            i.injectMouseButton(.left, false);
            try m.processFrame(t, i, null, 300, 300);
        }
    }.at;

    const tb_r = tree.nodes.items[tb].layout;
    try click(input, mgr, tree, tb_r.x + 2, tb_r.y + 2);
    try testing.expectEqual(@as(?usize, tb), tree.focused_node);

    // Plain (non-focusable, unbound) chrome must blur instead of taking focus.
    const ch_r = tree.nodes.items[chrome].layout;
    try click(input, mgr, tree, ch_r.x + 2, ch_r.y + 2);
    try testing.expect(tree.focused_node == null);
    try testing.expect(!tree.nodes.items[tb].focused);

    // Refocus, then click far outside every node.
    try click(input, mgr, tree, tb_r.x + 2, tb_r.y + 2);
    try testing.expectEqual(@as(?usize, tb), tree.focused_node);
    try click(input, mgr, tree, 299, 299);
    try testing.expect(tree.focused_node == null);
}

test "WidgetManager prunes dead bindings and restores focus on popover Escape" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(ui_core.module());
    try app.registerModule(ui_widgets.module());
    try app.initialize();

    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const input = @as(*window.InputService, @ptrCast(@alignCast(@constCast((try app.services.getService("engine.input", 1)).api_ptr))));

    const anchor = try tree.createNode(null, .{ .id = "anchor", .kind = .button, .focusable = true, .style = .{ .width = 80, .height = 24 } });
    const pop = try tree.createNode(null, .{ .id = "pop", .kind = .panel, .style = .{ .width = 100, .height = 60, .visible = false } });
    const inner = try tree.createNode(pop, .{ .id = "inner", .kind = .button, .focusable = true, .style = .{ .width = 80, .height = 24 } });
    const doomed = try tree.createNode(null, .{ .id = "doomed", .kind = .button, .focusable = true, .style = .{ .width = 80, .height = 24 } });

    const anchor_id = tree.idOf(anchor).?;
    const pop_id = tree.idOf(pop).?;
    const doomed_id = tree.idOf(doomed).?;
    _ = try mgr.attach(anchor_id, "a", .{ .button = .{} });
    _ = try mgr.attach(pop_id, "p", .{ .popover = .{ .anchor = anchor_id, .open = true } });
    _ = try mgr.attach(doomed_id, "d", .{ .button = .{} });

    // Focus anchor, run frame so popover opens & records restore_focus, then move focus inside popover.
    tree.setFocus(anchor, true);
    try mgr.processFrame(tree, input, null, 300, 300);
    tree.setFocus(inner, true);

    // Remove doomed node and press Escape to close popover.
    tree.removeSubtree(doomed);
    input.beginFrame();
    input.injectKey(window.KeyCode.escape, true);
    try mgr.processFrame(tree, input, null, 300, 300);

    try testing.expect(mgr.findByNode(doomed_id) == null);
    try testing.expectEqual(@as(?usize, anchor), tree.focused_node);
}

test "WidgetManager.processFrameWithRuntime routes through EventRouter and respects preventDefault" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();

    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();

    var input = window.InputService{};

    const btn = try rt.tree.createNode(null, .{
        .id = "rt_btn",
        .kind = .button,
        .focusable = true,
        .style = .{ .width = 120, .height = 36 },
    });
    const bid = rt.tree.idOf(btn).?;
    _ = try mgr.attach(bid, "rt_btn", .{ .button = .{ .activate_on_press = true } });

    rt.step(0.016, 0.016, 400, 300, 1.0);

    var block_click = false;
    try rt.events.on(bid, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const flag: *bool = @ptrCast(@alignCast(raw.?));
            if (flag.*) ev.preventDefault();
        }
    }.call, &block_click);

    // Click without preventDefault -> button activates.
    input.beginFrame();
    input.injectMouseMove(30, 15);
    input.injectMouseButton(.left, true);
    const consumed1 = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expect(consumed1);
    try testing.expectEqual(@as(usize, 1), mgr.event_queue.items.items.len);

    // Click with preventDefault -> button activation is suppressed.
    block_click = true;
    input.beginFrame();
    input.injectMouseButton(.left, false);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    input.beginFrame();
    input.injectMouseButton(.left, true);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expectEqual(@as(usize, 0), mgr.event_queue.items.items.len);
}

test "WidgetManager.processFrameWithRuntime forwards key_down, suppresses pointer_up after pointer_down preventDefault, and avoids double text_input" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();

    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();

    var input = window.InputService{};

    const root = try rt.tree.createNode(null, .{
        .id = "root",
        .kind = .panel,
        .style = .{ .width = 400, .height = 300, .gap = 8 },
    });
    // Default release-activated button (activate_on_press = false).
    const btn = try rt.tree.createNode(root, .{
        .id = "rel_btn",
        .kind = .button,
        .focusable = true,
        .style = .{ .width = 120, .height = 36 },
    });
    const tb = try rt.tree.createNode(root, .{
        .id = "tb",
        .kind = .textbox,
        .focusable = true,
        .style = .{ .width = 160, .height = 32 },
    });
    const bid = rt.tree.idOf(btn).?;
    const tid = rt.tree.idOf(tb).?;
    _ = try mgr.attach(bid, "rel_btn", .{ .button = .{} });
    _ = try mgr.attach(tid, "tb", .{ .text_input = .{} });

    rt.step(0.016, 0.016, 400, 300, 1.0);

    // 1. key_down forwarding: Enter on focused button activates it.
    rt.tree.setFocus(btn, true);
    input.beginFrame();
    input.injectKey(window.KeyCode.enter, true);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expectEqual(@as(usize, 1), mgr.eventsSlice().len);
    try testing.expect(mgr.eventsSlice()[0].payload == .activate);

    // 2. pointer_down preventDefault suppresses matching pointer_up activation.
    var block_down = true;
    try rt.events.on(bid, .pointer_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const flag: *bool = @ptrCast(@alignCast(raw.?));
            if (flag.*) ev.preventDefault();
        }
    }.call, &block_down);

    const br = rt.tree.nodes.items[btn].layout;
    input.beginFrame();
    input.injectMouseMove(br.x + 10, br.y + 10);
    input.injectMouseButton(.left, true);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    input.beginFrame();
    input.injectMouseButton(.left, false);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expectEqual(@as(usize, 0), mgr.eventsSlice().len);

    // Subsequent normal press + release activates as expected.
    block_down = false;
    input.beginFrame();
    input.injectMouseButton(.left, true);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    input.beginFrame();
    input.injectMouseButton(.left, false);
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expectEqual(@as(usize, 1), mgr.eventsSlice().len);

    // 3. Both key_down and text_input on the same frame must not double-insert text.
    rt.tree.setFocus(tb, true);
    input.beginFrame();
    input.injectKey(window.KeyCode.a, true);
    input.injectText("a");
    _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16.0, 400, 300, 1.0);
    try testing.expectEqualStrings("a", rt.tree.nodes.items[tb].text);
}

test "held editing keys repeat in a text field through both frame paths" {
    const Key = window.KeyCode;
    for ([_]bool{ false, true }) |with_runtime| {
        var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
        defer rt.deinit();
        var mgr = ui_widgets.WidgetManager.init(testing.allocator);
        defer mgr.deinit();
        var input = window.InputService{};
        const field = try rt.tree.createNode(null, .{ .id = "field", .kind = .textbox, .focusable = true, .style = .{ .width = 180, .height = 32 } });
        _ = try mgr.attach(rt.tree.idOf(field).?, "field", .{ .text_input = .{} });
        try rt.tree.setNodeText(field, "abcdef");
        rt.tree.setFocus(field, true);
        rt.tree.text_cursor = 6;

        const Hold = struct {
            fn frame(m: *ui_widgets.WidgetManager, r: *ui_core.runtime.UiRuntime, in: *window.InputService, runtime: bool) !void {
                if (runtime) {
                    _ = try m.processFrameWithRuntime(r, in, null, 16, 400, 300, 1);
                } else {
                    try m.processFrame(&r.tree, in, null, 400, 300);
                }
            }

            fn key(m: *ui_widgets.WidgetManager, r: *ui_core.runtime.UiRuntime, in: *window.InputService, runtime: bool, code: u8, repeats: usize) !void {
                in.beginFrame();
                in.injectKey(code, true);
                try frame(m, r, in, runtime);
                for (0..repeats) |_| {
                    in.beginFrame();
                    in.injectKeyRepeat(code);
                    try frame(m, r, in, runtime);
                }
                in.injectKey(code, false);
            }
        };

        try Hold.key(&mgr, &rt, &input, with_runtime, Key.backspace, 1);
        try testing.expectEqualStrings("abcd", rt.tree.nodes.items[field].text);
        try Hold.key(&mgr, &rt, &input, with_runtime, Key.left, 2);
        try testing.expectEqual(@as(usize, 1), rt.tree.text_cursor);
        try Hold.key(&mgr, &rt, &input, with_runtime, Key.delete, 1);
        try testing.expectEqualStrings("ad", rt.tree.nodes.items[field].text);

        // A held undo stops at the oldest edit of the field and leaves the global history alone.
        const Global = struct {
            fn undo(raw: ?*anyopaque) void {
                const count: *usize = @ptrCast(@alignCast(raw.?));
                count.* += 1;
            }
        };
        var undone: usize = 0;
        mgr.undo_history.pushCustom("edit", Global.undo, Global.undo, &undone);
        input.injectModifiers(.{ .ctrl = true });
        try Hold.key(&mgr, &rt, &input, with_runtime, Key.z, 8);
        try testing.expectEqualStrings("abcdef", rt.tree.nodes.items[field].text);
        try testing.expectEqual(@as(usize, 0), undone);
        try Hold.key(&mgr, &rt, &input, with_runtime, Key.y, 1);
        try testing.expectEqualStrings("abcd", rt.tree.nodes.items[field].text);
    }
}

test "UiRuntime reports a repeated navigation key as a repeat and never repeats activation keys" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();
    var input = window.InputService{};
    const node = try rt.tree.createNode(null, .{ .id = "node", .kind = .button, .focusable = true, .style = .{ .width = 80, .height = 24 } });
    rt.tree.setFocus(node, true);
    const Seen = struct { downs: usize = 0, repeats: usize = 0 };
    var seen: Seen = .{};
    try rt.events.on(rt.tree.idOf(node).?, .key_down, false, struct {
        fn call(raw: ?*anyopaque, ev: *ui_core.event_router.UiEvent) void {
            const s: *Seen = @ptrCast(@alignCast(raw.?));
            s.downs += 1;
            if (ev.key_repeat) s.repeats += 1;
        }
    }.call, &seen);
    for ([_]u8{ window.KeyCode.down, window.KeyCode.enter, window.KeyCode.space, window.KeyCode.z }) |code| {
        input.beginFrame();
        input.injectKey(code, true);
        _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
        input.beginFrame();
        input.injectKeyRepeat(code);
        _ = try mgr.processFrameWithRuntime(&rt, &input, null, 16, 400, 300, 1);
        input.injectKey(code, false);
    }
    try testing.expectEqual(@as(usize, 5), seen.downs);
    try testing.expectEqual(@as(usize, 1), seen.repeats);
}

test "assistive slider value applies without a pointer" {
    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();
    const sl = try rt.tree.createNode(null, .{ .id = "vol", .kind = .custom, .focusable = true, .style = .{ .width = 120, .height = 24 } });
    _ = try mgr.attach(rt.tree.idOf(sl).?, "volume", .{ .slider = .{ .value = 0, .range = .{ .min = 0, .max = 100 } } });
    try mgr.applyAssistiveSlider(&rt.tree, rt.tree.idOf(sl).?, "40");
    try testing.expectApproxEqAbs(@as(f64, 40), mgr.findByNode(rt.tree.idOf(sl).?).?.behavior.slider.value, 0.001);
}
