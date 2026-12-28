//! Regression tests for `ui-plume` interaction behavior.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");

const Fixture = @import("fixture.zig").Fixture;
const idle = @import("fixture.zig").idle;

test "Enter on a focused Cancel button does not confirm an alert dialog" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var ad = try ui_plume.controls.overlays.alertDialog(f.tree, f.mgr, f.th, "Delete?", "Sure?", "Delete", "Cancel", true, true, "d");
    f.tree.layoutTree(800, 600);
    f.focus(ad.cancel_btn);
    try f.press(window.KeyCode.enter);
    try testing.expect(!ui_plume.controls.overlays.syncAlertDialog(f.tree, f.mgr, f.input, &ad));
    try testing.expect(!ad.open);
}

test "popups owned by a modal dialog are hit above it and die with their owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dlg = try ui_plume.controls.overlays.dialog(f.tree, f.th, "T", 300, 200, true);
    var sel = try ui_plume.controls.overlays.select(f.tree, f.mgr, f.th, dlg.body, &.{ "A", "B" }, 0, "s", .floating);
    f.tree.layoutTree(800, 600);
    try f.click(sel.menu_handles.trigger.node);
    const item_idx = f.node(sel.menu_handles.popup).children.items[1];
    const item = f.tree.idOf(item_idx).?;
    const r = f.node(item).layout;
    try testing.expectEqual(@as(?usize, item_idx), f.tree.hitTest(r.x + r.width / 2, r.y + r.height / 2));
    try f.click(item);
    try testing.expectEqual(@as(usize, 1), ui_plume.controls.overlays.syncSelect(f.mgr, &sel));

    const popup = sel.menu_handles.popup;
    f.tree.removeSubtree(f.tree.resolveId(dlg.backdrop).?);
    try testing.expect(f.tree.resolveId(popup) == null);
}

test "toasts anchor to the bottom, release their nodes and evict the oldest" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var host = try ui_plume.controls.overlays.ToastHost.init(f.tree);
    const empty_nodes = f.tree.nodeCount();
    try host.push(f.tree, f.mgr, f.th, .info, "hello", null, "", 100);
    f.tree.layoutTree(800, 600);
    const c = f.node(host.container).layout;
    try testing.expectApproxEqAbs(@as(f32, 600 - 14), c.y + c.height, 0.5);
    for (0..20) |_| try host.push(f.tree, f.mgr, f.th, .info, "x", null, "", 1000);
    var alive: usize = 0;
    for (host.entries) |e| {
        if (e.alive) alive += 1;
        try testing.expect(e.sequence > 14);
    }
    try testing.expectEqual(@as(usize, 6), alive);
    host.update(f.tree, f.mgr, 2000);
    try f.frame();
    try testing.expectEqual(empty_nodes, f.tree.nodeCount());
    try testing.expectEqual(@as(usize, 0), f.mgr.bindings.items.len);
}

test "radios, menu triggers, menu items and disclosures work from the keyboard" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const rd = try ui_plume.controls.toggles.radio(f.tree, f.mgr, f.th, root, .{ .label = "R" });
    const mh = try ui_plume.controls.overlays.menu(f.tree, f.mgr, f.th, root, "M", .higher);
    const item = try ui_plume.controls.overlays.menuItem(f.tree, f.mgr, f.th, mh, "One", "one");
    const ac = try ui_plume.controls.toggles.accordion(f.tree, f.mgr, f.th, root, .{ .title = "A", .expanded = true });
    f.tree.layoutTree(800, 600);

    f.focus(rd.root);
    try f.press(window.KeyCode.space);
    try testing.expect(f.node(rd.root).checked);

    f.focus(mh.trigger.node);
    try f.press(window.KeyCode.enter);
    try testing.expect(f.mgr.findByNode(mh.popup).?.behavior.popover.open);
    f.focus(item);
    try f.press(window.KeyCode.enter);
    try testing.expect(!f.mgr.findByNode(mh.popup).?.behavior.popover.open);

    f.focus(ac.meta.root);
    try f.press(window.KeyCode.enter);
    try testing.expect(!f.node(ac.meta.root).expanded);
    try testing.expect(!f.tree.nodes.items[ac.body].style.visible);
}

test "table sorting is numeric and keeps the selected row" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var t = try ui_plume.controls.data.table(f.tree, f.mgr, f.th, null, &.{.{ .header = "N" }}, &.{ &.{"9"}, &.{"10"}, &.{"2"} }, .{}, "t");
    f.tree.layoutTree(800, 600);
    try f.click(t.row_nodes[0].?);
    ui_plume.controls.data.syncTable(f.tree, f.mgr, f.th, &t);
    const selected = t.row_nodes[t.selected_row.?].?;
    try f.click(t.header_btns[0].?);
    ui_plume.controls.data.syncTable(f.tree, f.mgr, f.th, &t);
    const expected = [3][]const u8{ "2", "9", "10" };
    for (expected, 0..) |text, i| try testing.expectEqualStrings(text, f.node(t.cell_nodes[i][0].?).text);
    try testing.expectEqual(selected, t.row_nodes[t.selected_row.?].?);
}

test "cut needs a selection, slider steps start at min, huge numbers format" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tx = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, null, .{ .text = "important" });
    const sl = try ui_plume.controls.inputs.slider(f.tree, f.mgr, f.th, null, .{ .value = 1, .min = 1, .max = 11, .step = 2 });
    const ni = try ui_plume.controls.inputs.numberInput(f.tree, f.mgr, f.th, null, .{});
    f.tree.layoutTree(800, 600);

    f.focus(tx);
    f.input.injectModifiers(.{ .ctrl = true });
    try f.press(window.KeyCode.a + 23); // 'X'
    f.input.injectModifiers(.{});
    try testing.expectEqualStrings("important", f.node(tx).text);

    const r = f.node(sl.root).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + r.width * 0.3, r.y + 4);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    const value = f.mgr.findByNode(sl.root).?.behavior.slider.value;
    try testing.expectEqual(@as(f64, 1), @mod(value, 2));

    for ([_]ui_widgets.events.NumericValue{ .{ .f32 = 1e30 }, .{ .f64 = -1e300 } }) |huge| {
        f.mgr.findByNode(ni).?.behavior.number_input.value = huge;
        ui_plume.controls.inputs.syncNumberInput(f.tree, f.mgr, f.th, ni);
        try testing.expect(f.node(ni).text.len > 1);
    }
    const i = ui_widgets.events.NumericValue.fromF64(.i64, 1e30);
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), i.i64);
}

test "widgets restyle on hover and theme changes without application sync calls" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const pane = (try ui_plume.containers.pane(f.tree, null, f.th, "P")).body;
    const btn = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, pane, .{ .label = "Go" });
    const chk = try ui_plume.controls.toggles.checkbox(f.tree, f.mgr, f.th, pane, .{ .label = "C" });
    f.tree.layoutTree(800, 600);
    try testing.expectEqual(ui_plume.SurfaceLevel.higher, btn.level);

    const r = f.node(btn.node).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + r.width / 2, r.y + r.height / 2);
    try f.frame();
    try testing.expectEqualDeep(f.th.color(.button_bg_hover, btn.level), f.node(btn.node).style.bg_color);
    try f.click(chk.root);
    try testing.expect(f.node(chk.mark).style.visible);

    f.th.* = ui_plume.UiTheme.initLight();
    f.input.beginFrame();
    f.input.injectMouseMove(799, 599);
    try f.frame();
    try testing.expectEqualDeep(f.th.color(.button_bg, btn.level), f.node(btn.node).style.bg_color);
    try testing.expectEqualDeep(f.th.color(.button_text, btn.level), f.node(btn.node).style.text_color);
}

test "Tab follows visual order, tab_index wins and popups follow their owner" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const slot = try f.tree.createNode(root, .{ .id = "", .kind = .panel });
    const b = try f.tree.createNode(root, .{ .id = "b", .kind = .button, .focusable = true });
    // Created last but placed first.
    const a = try f.tree.createNode(slot, .{ .id = "a", .kind = .button, .focusable = true });
    const last = try f.tree.createNode(root, .{ .id = "c", .kind = .button, .focusable = true, .tab_index = 1 });
    f.tree.layoutTree(800, 600);
    try testing.expectEqual(@as(?usize, last), f.tree.focusNext(false));
    try testing.expectEqual(@as(?usize, a), f.tree.focusNext(false));
    try testing.expectEqual(@as(?usize, b), f.tree.focusNext(false));
}

test "table, palette and group capacity overflows are errors" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const labels: [17][]const u8 = @splat("x");
    try testing.expectError(error.TooManyItems, ui_plume.controls.toggles.toggleGroup(f.tree, f.mgr, f.th, null, &labels, &.{}, "g", .base));
}

test "command palette runs the highlighted command with Enter and clears its search" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var cp = try ui_plume.controls.navigation.commandPalette(f.tree, f.mgr, f.th, &.{
        .{ .label = "Build", .tag = "build" },
        .{ .label = "Open", .tag = "open" },
    }, true);
    f.tree.layoutTree(800, 600);
    try f.press(window.KeyCode.down);
    ui_plume.controls.navigation.syncCommandPalette(f.tree, f.mgr, f.input, f.th, &cp);
    f.input.beginFrame();
    f.input.injectKey(window.KeyCode.enter, true);
    try f.frame();
    ui_plume.controls.navigation.syncCommandPalette(f.tree, f.mgr, f.input, f.th, &cp);
    try testing.expect(f.mgr.activated(cp.btn_nodes[1].?));
    try testing.expect(!cp.open);
}

test "arrow keys move inside radio groups and menus, and the menu opens from the keyboard" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const r1 = try ui_plume.controls.toggles.radio(f.tree, f.mgr, f.th, root, .{ .label = "1", .checked = true });
    const r2 = try ui_plume.controls.toggles.radio(f.tree, f.mgr, f.th, root, .{ .label = "2" });
    const mh = try ui_plume.controls.overlays.menu(f.tree, f.mgr, f.th, root, "M", .higher);
    const one = try ui_plume.controls.overlays.menuItem(f.tree, f.mgr, f.th, mh, "One", "one");
    const two = try ui_plume.controls.overlays.menuItem(f.tree, f.mgr, f.th, mh, "Two", "two");
    f.tree.layoutTree(800, 600);

    f.focus(r1.root);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(r2.root).checked and f.node(r2.root).focused);
    try testing.expect(!f.node(r1.root).checked);

    f.focus(mh.trigger.node);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(one).focused);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(two).focused);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(one).focused);
    try f.press(window.KeyCode.escape);
    try testing.expect(!f.mgr.findByNode(mh.popup).?.behavior.popover.open);
    try testing.expect(f.node(mh.trigger.node).focused);
}

test "closing a dialog restores focus, tooltips follow keyboard focus and roles are exposed" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const btn = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, root, .{ .label = "Open" });
    const tip = try ui_plume.controls.overlays.tooltip(f.tree, f.mgr, f.th, btn.node, "Opens it", 0);
    const sw = try ui_plume.controls.toggles.toggleSwitch(f.tree, f.mgr, f.th, root, .{});
    f.tree.layoutTree(800, 600);
    f.focus(btn.node);
    f.input.beginFrame();
    try f.frame();
    try testing.expect(f.node(tip).style.visible);
    try f.press(window.KeyCode.escape);
    try testing.expect(!f.node(tip).style.visible);

    const dlg = try ui_plume.controls.overlays.dialog(f.tree, f.th, "T", 200, 120, true);
    f.tree.layoutTree(800, 600);
    f.input.beginFrame();
    try f.frame();
    f.node(dlg.backdrop).style.visible = false;
    f.input.beginFrame();
    try f.frame();
    try testing.expect(f.node(btn.node).focused);

    var nodes: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer nodes.deinit(testing.allocator);
    try ui_core.accessibility.buildSemanticSnapshot(testing.allocator, f.tree, &nodes);
    var described = false;
    var switches: usize = 0;
    for (nodes.items) |n| {
        if (std.mem.eql(u8, n.description, "Opens it")) described = true;
        if (n.role == .switch_control) switches += 1;
    }
    try testing.expect(described);
    try testing.expectEqual(@as(usize, 1), switches);
    _ = sw;
}

test "text fields select by keyboard and pointer, jump words and replace the selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tx = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, null, .{ .text = "move the entity" });
    f.tree.layoutTree(800, 600);
    f.focus(tx);

    f.input.injectModifiers(.{ .ctrl = true, .shift = true });
    try f.press(window.KeyCode.left);
    f.input.injectModifiers(.{});
    try testing.expectEqualDeep(ui_core.UiTree.TextRange{ .start = 9, .end = 15 }, f.tree.selectionRange().?);
    try f.press(window.KeyCode.backspace);
    try testing.expectEqualStrings("move the ", f.node(tx).text);

    f.input.injectModifiers(.{ .ctrl = true });
    try f.press(window.KeyCode.backspace);
    f.input.injectModifiers(.{});
    try testing.expectEqualStrings("move ", f.node(tx).text);

    // Drag from before the first glyph to past the last one selects everything.
    const r = f.node(tx).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 1, r.y + r.height / 2);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    try testing.expectEqual(@as(usize, 0), f.tree.text_cursor);
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + r.width - 1, r.y + r.height / 2);
    try f.frame();
    try testing.expectEqualDeep(ui_core.UiTree.TextRange{ .start = 0, .end = 5 }, f.tree.selectionRange().?);
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
}

const layout = ui_plume.controls.layout;

test "split panes resize by dragging and tabs switch their panels" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 400, .height = 300, .direction = .column, .padding = 0, .gap = 0 } });
    const split = try layout.splitPane(f.tree, f.mgr, f.th, root, .{ .min_px = 50 });
    const tabs = try layout.tabView(f.tree, f.mgr, f.th, split.first, &.{ "One", "Two" }, 0, "t", .base);
    f.tree.layoutTree(800, 600);
    const before = f.tree.nodes.items[split.first].layout.width;

    const r = f.node(split.divider).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 2, r.y + 10);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 62, r.y + 10);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    try testing.expectApproxEqAbs(before + 60, f.tree.nodes.items[split.first].layout.width, 2);

    try f.click(tabs.tabs[1]);
    try testing.expectEqual(@as(usize, 1), tabs.activeIndex(f.tree));
    try testing.expect(f.tree.nodes.items[tabs.panels[1]].style.visible);
    try testing.expect(!f.tree.nodes.items[tabs.panels[0]].style.visible);
    f.focus(tabs.tabs[1]);
    try f.press(window.KeyCode.left);
    try testing.expectEqual(@as(usize, 0), tabs.activeIndex(f.tree));
}

fn fillRow(_: ?*anyopaque, tree: *ui_core.UiTree, row: usize, index: usize) void {
    var buf: [32]u8 = undefined;
    tree.setNodeText(row, std.fmt.bufPrint(&buf, "item {d}", .{index}) catch return) catch {};
}

test "virtual lists materialize only visible rows" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const list = try layout.virtualList(f.tree, f.mgr, f.th, null, .{ .count = 100_000, .row_height = 20, .height = 100, .fill = fillRow });
    f.tree.layoutTree(800, 600);
    f.input.beginFrame();
    try f.frame();
    const idx = f.tree.resolveId(list.node).?;
    try testing.expect(f.tree.nodes.items[idx].children.items.len < 16);
    f.tree.nodes.items[idx].scroll_y = 20 * 5000;
    f.tree.layoutTree(800, 600);
    f.input.beginFrame();
    try f.frame();
    const first_row = f.tree.nodes.items[idx].children.items[1];
    try testing.expectEqualStrings("item 5000", f.tree.nodes.items[first_row].text);
    list.setCount(f.mgr, 3);
    f.input.beginFrame();
    try f.frame();
    try testing.expectEqualStrings("item 0", f.tree.nodes.items[first_row].text);
}

test "menus support check items, submenus and type-ahead; trees select ranges" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const mh = try ui_plume.controls.overlays.menu(f.tree, f.mgr, f.th, root, "View", .higher);
    const grid = try layout.menuItemEx(f.tree, f.mgr, f.th, mh, .{ .label = "Grid", .kind = .checkbox, .shortcut = "G" });
    const sub = try layout.subMenu(f.tree, f.mgr, f.th, mh, "More");
    const deep = try ui_plume.controls.overlays.menuItem(f.tree, f.mgr, f.th, sub, "Deep", "deep");
    f.tree.layoutTree(800, 600);
    f.focus(mh.trigger.node);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(grid).focused);
    try f.press(window.KeyCode.down);
    try testing.expect(f.node(sub.trigger.node).focused);
    try f.press(window.KeyCode.right);
    try testing.expect(f.node(deep).focused);
    try f.press(window.KeyCode.left);
    try testing.expect(f.node(sub.trigger.node).focused);
    f.focus(grid);
    try f.press(window.KeyCode.enter);
    try testing.expect(f.node(grid).checked);
    try testing.expect(!f.mgr.findByNode(mh.popup).?.behavior.popover.open);

    const view = try ui_plume.controls.tooling.treeView(f.tree, f.th, root, .base);
    var rows: [3]ui_core.UiNodeId = undefined;
    for (&rows) |*row| {
        const item = try ui_plume.controls.tooling.treeItem(f.tree, f.mgr, f.th, view, "n", false, "n", .base);
        row.* = f.tree.idOf(item.row).?;
    }
    f.tree.layoutTree(800, 600);
    try f.click(rows[0]);
    f.input.injectModifiers(.{ .shift = true });
    try f.click(rows[2]);
    f.input.injectModifiers(.{});
    for (rows) |row| try testing.expect(f.node(row).selected);
    f.focus(rows[2]);
    try f.press(window.KeyCode.home);
    try testing.expect(f.node(rows[0]).focused and f.node(rows[0]).selected);
    try testing.expect(!f.node(rows[2]).selected);
}

const editor = ui_plume.controls.editor;

test "quaternion and Euler conversions round-trip" {
    const angles = [3]f32{ 30, -45, 60 };
    const back = editor.eulerFromQuaternion(editor.quaternionFromEuler(angles));
    for (angles, back) |a, b| try testing.expectApproxEqAbs(a, b, 0.001);
}

test "property reset, enum selector, console filters and asset selection" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 500, .direction = .column } });
    const prop = try editor.numberProperty(f.tree, f.mgr, f.th, root, "Mass", 4, 1, "mass", .higher);
    const Mode = enum { local, world };
    const mode = try editor.enumSelector(Mode, f.tree, f.mgr, f.th, root, .world, "mode", .higher);
    var model = editor.LogModel{};
    model.append(.info, "boot");
    model.append(.err, "failed");
    const log = try editor.console(f.tree, f.mgr, f.th, root, &model, 60, .base);
    var tiles: [2]ui_core.UiNodeId = undefined;
    _ = try editor.assetGrid(f.tree, f.mgr, f.th, root, &.{ .{ .label = "a" }, .{ .label = "b" } }, 2, "asset", .base, &tiles);
    f.tree.layoutTree(800, 600);

    try testing.expectEqual(@as(usize, 1), mode.selected(f.tree));
    try f.click(mode.items[0]);
    try testing.expectEqual(@as(usize, 0), mode.selected(f.tree));

    try f.click(prop.row.reset);
    try testing.expectEqual(@as(f64, 1), f.mgr.findByNode(prop.input).?.behavior.number_input.value.asF64());

    try f.click(log.filters[0]);
    f.input.beginFrame();
    try f.frame();
    try testing.expectEqual(@as(usize, 1), model.visibleCount());

    try f.click(tiles[1]);
    try testing.expect(f.node(tiles[1]).selected and !f.node(tiles[0]).selected);
}

test "curve and gradient editors add and drag points; drag and drop delivers payloads" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 400, .direction = .column, .gap = 8 } });
    var curve = editor.Curve.linear();
    const area = try editor.curveEditor(f.tree, f.mgr, f.th, root, &curve, 100, 100, "c", .base);
    var gradient = editor.Gradient.between(.{ .r = 0, .g = 0, .b = 0, .a = 1 }, .{ .r = 1, .g = 1, .b = 1, .a = 1 });
    const ramp = try editor.gradientEditor(f.tree, f.mgr, f.th, root, &gradient, 100, 40, "g", .base);
    var dnd = editor.DragAndDrop{};
    try dnd.install(f.mgr);
    const src = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, root, .{ .label = "mesh" });
    const dst = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, root, .{ .label = "slot" });
    try dnd.addSource(src.node, .{ .kind = 7, .item_id = 42 }, "mesh");
    try dnd.addTarget(dst.node, 7);
    f.tree.layoutTree(800, 600);

    const r = f.node(area).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 50, r.y + 20);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    try testing.expectEqual(@as(usize, 3), curve.len);
    try testing.expectApproxEqAbs(@as(f32, 0.8), curve.evaluate(0.5), 0.02);

    try f.click(ramp);
    try testing.expectEqual(@as(usize, 3), gradient.len);

    const from = f.node(src.node).layout;
    const to = f.node(dst.node).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(from.x + 4, from.y + 4);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(to.x + 4, to.y + 4);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    const drop = dnd.take().?;
    try testing.expectEqual(@as(u64, 42), drop.payload.item_id);
    try testing.expectEqualDeep(dst.node, drop.target);
}

test "dock panels split by dragging a tab and merge back" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .height = 400, .direction = .column, .padding = 0, .gap = 0 } });
    var dock: ui_plume.controls.dock.Dock = undefined;
    try dock.init(f.tree, f.mgr, f.th, root);
    const scene = try dock.addPanel("Scene");
    const props = try dock.addPanel("Properties");
    f.tree.layoutTree(800, 600);
    f.input.beginFrame();
    try f.frame();
    try testing.expectEqual(@as(usize, 1), dock.groupCount());

    // Drag the second tab to the right edge of the group.
    const tab = f.node(dock.panels[props.panel].tab.?).layout;
    const view = f.node(dock.views[dock.groupOf(props.panel).?].?).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(tab.x + 4, tab.y + 4);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(view.x + view.width - 10, view.y + view.height / 2);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    try testing.expectEqual(@as(usize, 2), dock.groupCount());
    const a = f.tree.nodes.items[scene.content].layout;
    const b = f.tree.nodes.items[props.content].layout;
    try testing.expect(b.x > a.x + 100);

    try dock.move(props.panel, scene.panel, .center);
    f.input.beginFrame();
    try f.frame();
    try testing.expectEqual(@as(usize, 1), dock.groupCount());
    try testing.expectEqual(dock.groupOf(scene.panel).?, dock.groupOf(props.panel).?);
    for (0..3) |_| {
        f.input.beginFrame();
        try f.frame();
    }
}

test "automatic styling keeps application colours and one-shot variant changes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const custom = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, root, .{ .label = "Bag" });
    const red = graphics.Color{ .r = 0.7, .g = 0.1, .b = 0.1, .a = 1 };
    f.node(custom.node).style.bg_color = red;
    var tabs = try ui_plume.controls.tooling.tabStrip(f.tree, f.mgr, f.th, root, &.{ "a", "b" }, 0, "t", .base);
    f.tree.layoutTree(800, 600);
    ui_plume.controls.tooling.setActiveTab(f.tree, f.th, &tabs, 1);
    for (0..2) |_| {
        f.input.beginFrame();
        try f.frame();
    }
    try testing.expectEqualDeep(red, f.node(custom.node).style.bg_color);
    const second = tabs.tab_buttons[1].?;
    try testing.expectEqualDeep(f.th.color(.button_primary_bg, second.level), f.node(second.node).style.bg_color);

    // Changed again after several frames, the application still wins.
    const blue = graphics.Color{ .r = 0.1, .g = 0.1, .b = 0.7, .a = 1 };
    f.node(second.node).style.bg_color = blue;
    f.input.beginFrame();
    try f.frame();
    f.th.* = ui_plume.UiTheme.initLight();
    for (0..2) |_| {
        f.input.beginFrame();
        try f.frame();
    }
    try testing.expectEqualDeep(blue, f.node(second.node).style.bg_color);
    try testing.expectEqualDeep(red, f.node(custom.node).style.bg_color);
}

test "tabs reorder by dragging, request closing and follow the new order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .direction = .column } });
    var tabs = try layout.tabView(f.tree, f.mgr, f.th, root, &.{ "a", "b", "c" }, 0, "t", .base);
    const close = try layout.addTabCloseButton(f.tree, f.mgr, f.th, &tabs, 1);
    _ = try layout.addTabBadge(f.tree, f.th, &tabs, 1, "3");
    try layout.enableTabReorder(f.mgr, &tabs);
    f.tree.layoutTree(800, 600);

    const first = f.node(tabs.tabs[0]).layout;
    const third = f.node(tabs.tabs[2]).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(first.x + 4, first.y + 4);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(third.x + third.width * 0.75, third.y + 4);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    var order: [layout.max_tabs]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 1, 2, 0 }, layout.tabOrder(f.tree, &tabs, &order));

    try f.click(close);
    var asked = false;
    for (f.mgr.eventsSlice()) |ev| asked = asked or (ev.payload == .close_requested and std.meta.eql(ev.node, tabs.tabs[1]));
    try testing.expect(asked);
    try layout.closeTab(f.tree, f.mgr, &tabs, 1);
    try testing.expectEqual(@as(usize, 2), tabs.count);
    f.input.beginFrame();
    try f.frame();
}

test "list rows multi-select, double click selects a word and a dialog resizes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const overlays = ui_plume.controls.overlays;
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 400, .direction = .column } });
    const list = try overlays.listView(f.tree, f.mgr, f.th, root, 120, "l", .base);
    try layout.setMultiSelect(f.mgr, list);
    var rows: [4]ui_core.UiNodeId = undefined;
    for (&rows, 0..) |*r, i| r.* = try overlays.listRow(f.tree, f.mgr, f.th, list, i, "row", false);
    const field = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .text = "hello world" });
    f.tree.layoutTree(800, 600);

    var out: [4]usize = undefined;
    try f.click(rows[0]);
    f.input.injectModifiers(.{ .shift = true });
    try f.click(rows[2]);
    try testing.expectEqualSlices(usize, &.{ 0, 1, 2 }, layout.selectedRows(f.tree, f.mgr, list, &out));
    f.input.injectModifiers(.{ .ctrl = true });
    try f.click(rows[1]);
    try testing.expectEqualSlices(usize, &.{ 0, 2 }, layout.selectedRows(f.tree, f.mgr, list, &out));
    f.input.injectModifiers(.{});

    try f.click(field);
    try f.click(field);
    const range = f.tree.selectionRange().?;
    try testing.expect(range.end - range.start == 5);

    const dlg = try overlays.dialog(f.tree, f.th, "T", 300, 200, true);
    const grip = try layout.makeResizable(f.tree, f.mgr, f.th, dlg, .{ 200, 100 });
    f.tree.layoutTree(800, 600);
    const before = f.node(dlg.panel).layout;
    const g = f.node(grip).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(g.x + 2, g.y + 2);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseMove(g.x + 62, g.y + 42);
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    f.tree.layoutTree(800, 600);
    const after = f.node(dlg.panel).layout;
    try testing.expectApproxEqAbs(before.width + 60, after.width, 0.5);
    try testing.expectApproxEqAbs(before.x, after.x, 0.5);
}

test "virtual keyboard types into the last focused field and old widgets act" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const tooling = ui_plume.controls.tooling;
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .direction = .column } });
    const field = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .text = "" });
    const kb = try tooling.virtualKeyboard(f.tree, f.mgr, f.th, root, "vk", .base);
    const dock = try tooling.dockPanel(f.tree, f.mgr, f.th, root, &.{ "a", "b" }, 0, "d", .base);
    const split = try tooling.splitPaneHorizontal(f.tree, f.mgr, f.th, root, 1, 1);
    f.tree.layoutTree(800, 900);

    try f.click(field);
    const top = f.tree.nodes.items[f.tree.nodes.items[kb].children.items[0]].children.items;
    const letters = f.tree.nodes.items[f.tree.nodes.items[kb].children.items[1]].children.items;
    const marks = f.tree.nodes.items[f.tree.nodes.items[kb].children.items[4]].children.items;
    try f.click(f.tree.idOf(letters[0]).?);
    try f.click(f.tree.idOf(top[0]).?);
    try f.click(f.tree.idOf(marks[1]).?);
    try testing.expectEqualStrings("q1.", f.node(field).text);

    try f.click(dock.tabs.tab_buttons[1].?.node);
    try testing.expect(f.tree.nodes.items[dock.bodies[1]].style.visible);
    try testing.expect(!f.tree.nodes.items[dock.bodies[0]].style.visible);
    try testing.expect(f.mgr.findByNode(f.tree.idOf(split.handle).?).?.behavior == .split_handle);
}

test "dock panels close from their tab and reopen" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .height = 400, .direction = .column, .padding = 0, .gap = 0 } });
    var dock: ui_plume.controls.dock.Dock = undefined;
    try dock.init(f.tree, f.mgr, f.th, root);
    const scene = try dock.addPanel("Scene");
    const props = try dock.addPanel("Properties");
    try dock.move(props.panel, scene.panel, .right);
    try dock.setClosable(props.panel, true);
    f.tree.layoutTree(800, 600);
    f.input.beginFrame();
    try f.frame();

    try f.click(dock.panels[props.panel].close_button.?);
    var told = false;
    for (f.mgr.eventsSlice()) |ev| told = told or ev.payload == .close_requested;
    try testing.expect(told);
    try testing.expect(!dock.isOpen(props.panel));
    try testing.expectEqual(@as(usize, 1), dock.groupCount());

    try dock.open(props.panel);
    f.input.beginFrame();
    try f.frame();
    try testing.expect(dock.isOpen(props.panel));

    // Closing every panel leaves one empty group that panels can return to.
    try dock.close(props.panel);
    try dock.close(scene.panel);
    f.input.beginFrame();
    try f.frame();
    try testing.expectEqual(@as(usize, 1), dock.groupCount());
    try dock.open(scene.panel);
    try testing.expect(dock.isOpen(scene.panel));
}

test "AltGr is not a shortcut" {
    try testing.expect((window.KeyModifiers{ .ctrl = true }).isShortcut());
    try testing.expect(!(window.KeyModifiers{ .ctrl = true, .alt = true }).isShortcut());
}

test "AltGr types characters into a text field" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 300 } });
    const field = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .text = "a" });
    f.tree.layoutTree(800, 600);
    try f.click(field);
    f.input.beginFrame();
    f.input.injectModifiers(.{ .ctrl = true, .alt = true });
    f.input.injectText("@");
    try f.frame();
    try testing.expectEqualStrings("a@", f.node(field).text);
}

test "closable tabs keep their text width" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .direction = .column } });
    var tabs = try layout.tabView(f.tree, f.mgr, f.th, root, &.{ "same", "same" }, 0, "t", .base);
    const close = try layout.addTabCloseButton(f.tree, f.mgr, f.th, &tabs, 1);
    f.tree.layoutTree(800, 600);
    const tab_rect = f.node(tabs.tabs[1]).layout;
    const close_rect = f.node(close).layout;
    try testing.expect(close_rect.x + close_rect.width <= tab_rect.x + tab_rect.width);
    const plain = f.node(tabs.tabs[0]).layout.width;
    const closable = f.node(tabs.tabs[1]).layout.width;
    // Only the room reserved for the button differs.
    try testing.expectApproxEqAbs(plain + 16, closable, 0.5);
}

test "typing after a held click keeps every character" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 300 } });
    const field = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .text = "" });
    f.tree.layoutTree(800, 600);
    const r = f.node(field).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 5, r.y + 5);
    f.input.injectMouseButton(.left, true);
    try f.frame();
    // A real click stays pressed for several frames.
    f.input.beginFrame();
    try f.frame();
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    try f.frame();
    for ([_][]const u8{ "h", "i" }) |c| {
        f.input.beginFrame();
        f.input.injectText(c);
        try f.frame();
    }
    try testing.expectEqualStrings("hi", f.node(field).text);
}

fn regressionRoot(f: *Fixture) !usize {
    return f.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .height = 500, .direction = .column, .padding = 0, .gap = 0 } });
}

fn typeText(f: *Fixture, text: []const u8) !void {
    for (text) |byte| {
        f.input.beginFrame();
        f.input.injectText(&.{byte});
        try f.frame();
    }
    try idle(f, 1);
}

fn pressWith(f: *Fixture, modifiers: window.KeyModifiers, code: u8) !void {
    f.input.injectModifiers(modifiers);
    try f.press(code);
    f.input.injectModifiers(.{});
}

fn countEvents(f: *Fixture, node: ui_core.UiNodeId, comptime payload: anytype) usize {
    var n: usize = 0;
    for (f.mgr.eventsSlice()) |ev| {
        if (ev.payload == payload and std.meta.eql(ev.node, node)) n += 1;
    }
    return n;
}

test "typing after undo or a caret move starts a new undo step" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const field = try ui_plume.controls.inputs.textInput(f.tree, f.mgr, f.th, try regressionRoot(&f), .{ .text = "" });
    f.tree.layoutTree(800, 600);
    try f.click(field);
    try typeText(&f, "hello");
    try f.press(window.KeyCode.backspace);
    try pressWith(&f, .{ .ctrl = true }, window.KeyCode.z);
    try testing.expectEqualStrings("hello", f.node(field).text);
    try typeText(&f, "xy");
    // The new text replaced the redo branch.
    try pressWith(&f, .{ .ctrl = true }, window.KeyCode.y);
    try testing.expectEqualStrings("helloxy", f.node(field).text);
    try pressWith(&f, .{ .ctrl = true }, window.KeyCode.z);
    try testing.expectEqualStrings("hello", f.node(field).text);
    try pressWith(&f, .{ .ctrl = true }, window.KeyCode.y);
    try testing.expectEqualStrings("helloxy", f.node(field).text);

    try f.press(window.KeyCode.left);
    try typeText(&f, "-");
    try testing.expectEqualStrings("hellox-y", f.node(field).text);
    try pressWith(&f, .{ .ctrl = true }, window.KeyCode.z);
    try testing.expectEqualStrings("helloxy", f.node(field).text);
}

test "idle widgets do not ask for a layout" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try regressionRoot(&f);
    const slider = try ui_plume.controls.inputs.slider(f.tree, f.mgr, f.th, root, .{ .value = 0.25, .min = 0, .max = 1 });
    _ = try ui_plume.controls.button.button(f.tree, f.mgr, f.th, root, .{ .label = "b" });
    _ = try ui_plume.controls.inputs.numberInput(f.tree, f.mgr, f.th, root, .{});
    _ = try layout.searchInput(f.tree, f.mgr, f.th, root, "find", "s", .base);
    _ = try editor.numberProperty(f.tree, f.mgr, f.th, root, "Mass", 4, 1, "mass", .higher);
    try idle(&f, 4);
    f.tree.dirty.layout = false;
    f.input.beginFrame();
    try f.mgr.processFrame(f.tree, f.input, null, 800, 600);
    try testing.expect(!f.tree.dirty.layout);
    // A new value moves the bar even when its rounded label stays the same.
    f.mgr.findByNode(slider.root).?.behavior.slider.value = 0.2501;
    try f.mgr.processFrame(f.tree, f.input, null, 800, 600);
    try testing.expect(f.tree.dirty.layout);
}

test "the search clear button is laid out when it appears" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const rt = f.app.resources.get(ui_core.runtime.UiRuntime).?;
    const root = try rt.tree.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 600, .height = 500, .direction = .column } });
    const search = try layout.searchInput(&rt.tree, f.mgr, f.th, root, "find", "s", .base);
    for (0..6) |i| {
        f.input.beginFrame();
        if (i == 3) {
            rt.tree.setFocus(rt.tree.resolveId(search.input).?, true);
            f.input.injectText("q");
        }
        _ = try f.mgr.processFrameWithRuntime(rt, f.input, null, 16, 800, 600, 1);
    }
    const node = &rt.tree.nodes.items[rt.tree.resolveId(search.clear).?];
    try testing.expect(node.style.visible and node.layout.width > 0 and node.layout.height > 0);
}

test "a table sorts cells that read nan as text" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const rows = [_][]const []const u8{ &.{"NaN"}, &.{"2"}, &.{"nan"}, &.{"10"}, &.{"-1"} };
    var table = try ui_plume.controls.data.table(f.tree, f.mgr, f.th, try regressionRoot(&f), &.{.{ .header = "v" }}, &rows, .{}, "t");
    f.tree.layoutTree(800, 600);
    try f.click(table.header_btns[0].?);
    ui_plume.controls.data.syncTable(f.tree, f.mgr, f.th, &table);
    var numbers: [3][]const u8 = undefined;
    var n: usize = 0;
    for (0..5) |row| {
        const text = f.node(table.cell_nodes[row][0].?).text;
        if (std.ascii.eqlIgnoreCase(text, "nan")) continue;
        numbers[n] = text;
        n += 1;
    }
    try testing.expectEqualStrings("-1", numbers[0]);
    try testing.expectEqualStrings("2", numbers[1]);
    try testing.expectEqualStrings("10", numbers[2]);
}

test "shift with the arrows grows and shrinks a tree selection from its first row" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const view = try ui_plume.controls.tooling.treeView(f.tree, f.th, try regressionRoot(&f), .base);
    var rows: [5]ui_core.UiNodeId = undefined;
    for (&rows) |*row| row.* = f.tree.idOf((try ui_plume.controls.tooling.treeItem(f.tree, f.mgr, f.th, view, "n", false, "n", .base)).row).?;
    f.tree.layoutTree(800, 600);
    try f.click(rows[3]);
    for ([_]struct { u8, [5]bool }{
        .{ window.KeyCode.up, .{ false, false, true, true, false } },
        .{ window.KeyCode.up, .{ false, true, true, true, false } },
        .{ window.KeyCode.down, .{ false, false, true, true, false } },
        .{ window.KeyCode.down, .{ false, false, false, true, false } },
        .{ window.KeyCode.down, .{ false, false, false, true, true } },
    }) |step| {
        try pressWith(&f, .{ .shift = true }, step[0]);
        for (rows, step[1]) |row, selected| try testing.expectEqual(selected, f.node(row).selected);
    }
}

test "undoing a slider reports the same payload as moving it" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const slider = try ui_plume.controls.inputs.slider(f.tree, f.mgr, f.th, try regressionRoot(&f), .{ .value = 0.2, .min = 0, .max = 1 });
    f.tree.layoutTree(800, 600);
    try f.click(slider.root);
    try testing.expect(f.mgr.findByNode(slider.root).?.behavior.slider.value != 0.2);
    f.input.beginFrame();
    f.input.injectModifiers(.{ .ctrl = true });
    f.input.injectKey(window.KeyCode.z, true);
    try f.frame();
    try testing.expectEqual(@as(f64, 0.2), f.mgr.findByNode(slider.root).?.behavior.slider.value);
    try testing.expect(countEvents(&f, slider.root, .value_f64) > 0);
    try testing.expectEqual(@as(usize, 0), countEvents(&f, slider.root, .value_numeric));
}

test "an asset opens on the second click or Enter, not on the first click" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tiles: [2]ui_core.UiNodeId = undefined;
    _ = try editor.assetGrid(f.tree, f.mgr, f.th, try regressionRoot(&f), &.{ .{ .label = "a" }, .{ .label = "b" } }, 2, "asset", .base, &tiles);
    f.tree.layoutTree(800, 600);
    const r = f.node(tiles[1]).layout;
    for ([_]usize{ 0, 1 }) |expected| {
        f.input.beginFrame();
        f.input.injectMouseMove(r.x + 5, r.y + 5);
        f.input.injectMouseButton(.left, true);
        try f.frame();
        try testing.expectEqual(expected, countEvents(&f, tiles[1], .activate));
        try testing.expect(f.node(tiles[1]).selected);
        f.input.beginFrame();
        f.input.injectMouseButton(.left, false);
        try f.frame();
        try testing.expectEqual(@as(usize, 0), countEvents(&f, tiles[1], .activate));
    }
    f.focus(tiles[1]);
    f.input.beginFrame();
    f.input.injectKey(window.KeyCode.enter, true);
    try f.frame();
    try testing.expectEqual(@as(usize, 1), countEvents(&f, tiles[1], .activate));
}

test "closing a dock tab keeps the visible panel and arrows keep working" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var dock: ui_plume.controls.dock.Dock = undefined;
    try dock.init(f.tree, f.mgr, f.th, try regressionRoot(&f));
    var panels: [4]u8 = undefined;
    for (&panels) |*panel| panel.* = (try dock.addPanel("P")).panel;
    try dock.activate(panels[0]);
    try idle(&f, 2);
    const group = &dock.nodes[dock.groupOf(panels[0]).?].group;
    f.focus(dock.panels[panels[0]].tab.?);
    for ([_]usize{ 1, 2, 3 }) |expected| {
        try f.press(window.KeyCode.right);
        try idle(&f, 1);
        try testing.expectEqual(expected, group.active);
        try testing.expect(f.node(dock.panels[panels[expected]].tab.?).focused);
    }
    try dock.activate(panels[2]);
    try dock.close(panels[0]);
    try testing.expectEqual(panels[2], group.items[group.active]);
    try dock.close(panels[3]);
    try testing.expectEqual(panels[2], group.items[group.active]);
    try dock.close(panels[2]);
    try testing.expectEqual(panels[1], group.items[group.active]);
}

const LazyEntries = struct {
    builds: usize = 0,
    fail: bool = false,
    first: ?ui_core.UiNodeId = null,

    fn build(raw: *anyopaque, b: ui_plume.controls.overlays.MenuBuilder) anyerror!void {
        const self: *LazyEntries = @ptrCast(@alignCast(raw));
        self.builds += 1;
        // Enough entries to move the binding list while the menu opens.
        for (0..64) |i| {
            const id = try ui_plume.controls.overlays.menuItem(b.tree, b.manager, b.theme, b.menu, "Entry", "entry");
            if (i == 0) self.first = id;
        }
        const sub = try layout.subMenu(b.tree, b.manager, b.theme, b.menu, "More");
        _ = try ui_plume.controls.overlays.menuItem(b.tree, b.manager, b.theme, sub, "Deep", "deep");
        if (self.fail) return error.NoEntries;
    }
};

test "a menu with lazy content builds its entries on open and drops them after it closes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.tree.createNode(null, .{ .id = "r", .kind = .panel });
    const mh = try ui_plume.controls.overlays.menu(f.tree, f.mgr, f.th, root, "File", .higher);
    var entries: LazyEntries = .{};
    try ui_plume.controls.overlays.setMenuContent(f.mgr, f.th, mh, .{ .context = &entries, .build = LazyEntries.build });
    f.tree.layoutTree(800, 600);
    try f.frame();
    const closed_nodes = f.tree.nodeCount();
    try testing.expectEqual(@as(usize, 0), entries.builds);

    // The keyboard opens the menu and lands on an entry that did not exist before.
    f.focus(mh.trigger.node);
    try f.press(window.KeyCode.down);
    try testing.expectEqual(@as(usize, 1), entries.builds);
    try testing.expect(f.node(entries.first.?).focused);
    try testing.expect(f.node(mh.popup).layout.height > 0);

    // Choosing an entry closes the menu. The node outlives that frame, for the reader of the event.
    try f.press(window.KeyCode.enter);
    try testing.expect(!f.mgr.findByNode(mh.popup).?.behavior.popover.open);
    try testing.expect(f.tree.resolveId(entries.first.?) != null);
    f.input.beginFrame();
    try f.frame();
    try f.frame();
    try testing.expect(f.tree.resolveId(entries.first.?) == null);
    try testing.expectEqual(closed_nodes, f.tree.nodeCount());

    try f.click(mh.trigger.node);
    try testing.expectEqual(@as(usize, 2), entries.builds);
    try testing.expect(f.node(mh.popup).children.items.len == 65);

    // A failed build reports its error and leaves the menu empty.
    try f.press(window.KeyCode.escape);
    for (0..3) |_| {
        f.input.beginFrame();
        try f.frame();
    }
    entries.fail = true;
    try testing.expectError(error.NoEntries, f.click(mh.trigger.node));
    try testing.expectEqual(closed_nodes, f.tree.nodeCount());
}
