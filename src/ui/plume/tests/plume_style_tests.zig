//! Tests for the styling layers of `ui-plume`: themes, widget styles and style sheets.

const std = @import("std");
const testing = std.testing;
const graphics = @import("graphics");
const window = @import("window");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const fixture = @import("fixture.zig");
const Fixture = fixture.Fixture;
const idle = fixture.idle;
const c = ui_plume.controls;
const skin = ui_plume.skin;

const magenta: graphics.Color = .{ .r = 1, .g = 0, .b = 1, .a = 1 };
const green: graphics.Color = .{ .r = 0, .g = 1, .b = 0, .a = 1 };

/// An empty page with the pointer away from the widgets.
fn page(f: *Fixture) !usize {
    f.input.injectMouseMove(790, 595);
    return f.tree.createNode(null, .{ .id = "page", .kind = .panel, .style = .{ .width = 780, .height = 590, .direction = .column, .padding = 0, .gap = 2 } });
}

fn paintUser(f: *Fixture, id: ui_core.UiNodeId) void {
    const s = &f.node(id).style;
    s.bg_color = magenta;
    s.text_color = magenta;
    s.border_color = magenta;
    s.border_widths = @splat(3);
    s.corner_radii = @splat(7);
    s.padding_edges = ui_core.Edges.all(9);
    s.font_scale = 3.5;
}

fn expectUserPaint(f: *Fixture, name: []const u8, id: ui_core.UiNodeId, focused: bool) !void {
    const s = f.node(id).style;
    errdefer std.debug.print("style lost on {s}\n", .{name});
    try testing.expectEqual(magenta, s.bg_color);
    try testing.expectEqual(magenta, s.text_color);
    // Focus is allowed to recolour the border: it must stay visible.
    if (!focused) try testing.expectEqual(magenta, s.border_color);
    try testing.expectEqual([4]f32{ 3, 3, 3, 3 }, s.border_widths);
    try testing.expectEqual([4]f32{ 7, 7, 7, 7 }, s.corner_radii);
    try testing.expectEqual(@as(f32, 3.5), s.font_scale);
}

const Piece = struct { name: []const u8, node: ui_core.UiNodeId, input: ui_core.UiNodeId };

fn pieces(f: *Fixture, root: usize, out: *std.ArrayList(Piece)) !void {
    const a = testing.allocator;
    const b = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "b" });
    try out.append(a, .{ .name = "button", .node = b.node, .input = b.node });
    const ti = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .text = "t" });
    try out.append(a, .{ .name = "textInput", .node = ti, .input = ti });
    const sl = try c.inputs.slider(f.tree, f.mgr, f.th, root, .{ .value = 50 });
    try out.append(a, .{ .name = "slider.root", .node = sl.root, .input = sl.root });
    try out.append(a, .{ .name = "slider.fill", .node = sl.fill_bar, .input = sl.root });
    try out.append(a, .{ .name = "slider.label", .node = sl.label, .input = sl.root });
    const ni = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{});
    try out.append(a, .{ .name = "numberInput.value", .node = ni, .input = ni });
    try out.append(a, .{ .name = "numberInput.frame", .node = f.tree.idOf(f.node(ni).parent.?).?, .input = ni });
    const cb = try c.toggles.checkbox(f.tree, f.mgr, f.th, root, .{ .label = "c" });
    try out.append(a, .{ .name = "checkbox.box", .node = cb.box, .input = cb.root });
    try out.append(a, .{ .name = "checkbox.mark", .node = cb.mark, .input = cb.root });
    const sw = try c.toggles.toggleSwitch(f.tree, f.mgr, f.th, root, .{});
    try out.append(a, .{ .name = "switch.track", .node = sw.box, .input = sw.root });
    try out.append(a, .{ .name = "switch.knob", .node = sw.mark, .input = sw.root });
    const sel = try c.overlays.select(f.tree, f.mgr, f.th, root, &.{ "x", "y" }, 0, "s", .base);
    try out.append(a, .{ .name = "select.trigger", .node = sel.menu_handles.trigger.node, .input = sel.menu_handles.trigger.node });
    const tv = try c.tooling.treeView(f.tree, f.th, root, .base);
    const row = f.tree.idOf((try c.tooling.treeItem(f.tree, f.mgr, f.th, tv, "n", false, "n", .base)).row).?;
    try out.append(a, .{ .name = "treeItem.row", .node = row, .input = row });
    const se = try c.layout.searchInput(f.tree, f.mgr, f.th, root, "find", "s", .base);
    try out.append(a, .{ .name = "searchInput", .node = se.input, .input = se.input });
}

test "values the application writes on any widget part survive idle, hover and focus" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var parts: std.ArrayList(Piece) = .empty;
    defer parts.deinit(testing.allocator);
    try pieces(&f, root, &parts);
    f.tree.layoutTree(800, 600);
    try idle(&f, 2);
    for (parts.items) |p| paintUser(&f, p.node);
    for (parts.items) |p| {
        try idle(&f, 2);
        try expectUserPaint(&f, p.name, p.node, false);
        try f.click(p.input);
        try idle(&f, 1);
        try expectUserPaint(&f, p.name, p.node, true);
        f.input.injectMouseMove(790, 595);
        try f.press(window.KeyCode.escape);
        f.tree.setFocus(null, false);
        try idle(&f, 1);
    }
}

test "keyboard focus shows on an input whose border the application coloured" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{});
    f.node(input).style.border_color = magenta;
    try idle(&f, 2);
    try testing.expectEqual(magenta, f.node(input).style.border_color);
    f.focus(input);
    try idle(&f, 2);
    try testing.expectEqual(f.th.color(.field_border_focus, .base), f.node(input).style.border_color);
    f.tree.setFocus(null, false);
    try idle(&f, 2);
    try testing.expectEqual(magenta, f.node(input).style.border_color);
}

test "a token swapped on one input stays and follows the theme" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{});
    f.node(input).style.bg_ref = ui_plume.theme.ref(.button_primary_bg, .base);
    f.node(input).style.bg_color = f.th.color(.button_primary_bg, .base);
    try idle(&f, 2);
    try testing.expectEqual(f.th.color(.button_primary_bg, .base), f.node(input).style.bg_color);
    f.th.* = ui_plume.UiTheme.initLight();
    try idle(&f, 2);
    try testing.expectEqual(f.th.color(.button_primary_bg, .base), f.node(input).style.bg_color);
}

test "a number input keeps its first-frame colours" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const input = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{});
    const frame = f.node(input).parent.?;
    const before = f.tree.nodes.items[frame].style;
    try idle(&f, 2);
    try testing.expectEqual(before.bg_color, f.tree.nodes.items[frame].style.bg_color);
    try testing.expectEqual(before.border_color, f.tree.nodes.items[frame].style.border_color);
}

test "widgets of a local theme ignore changes of the global theme" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var other = ui_plume.UiTheme.initLight();
    const b = try c.button.button(f.tree, f.mgr, &other, root, .{ .label = "b" });
    const label = try ui_plume.display.label(f.tree, root, &other, .base, "x", .main);
    try idle(&f, 2);
    f.th.setToken(.button_bg, green);
    f.th.setSemantic(.text_default, green);
    try idle(&f, 2);
    try testing.expectEqual(other.color(.button_bg, b.level), f.node(b.node).style.bg_color);
    try testing.expectEqual(other.color(.button_text, b.level), f.node(b.node).style.text_color);
    try testing.expectEqual(other.color(.text_main, .base), f.tree.nodes.items[label].style.text_color);
}

const Swatch = struct { name: []const u8, first: usize, last: usize };

fn buildAll(f: *Fixture, out: *std.ArrayList(Swatch)) !void {
    const t = f.tree;
    const m = f.mgr;
    const th = f.th;
    const d = ui_plume.display;
    const a = testing.allocator;
    const root = try t.createNode(null, .{ .id = "r", .kind = .panel, .style = .{ .width = 780, .height = 4000, .direction = .column } });
    inline for (0..34) |i| {
        const first = t.nodes.items.len;
        const name: []const u8 = switch (i) {
            0 => blk: {
                _ = try d.label(t, root, th, .base, "x", .main);
                break :blk "label";
            },
            1 => blk: {
                _ = try d.icon(t, root, th, .base, .check, 14);
                break :blk "icon";
            },
            2 => blk: {
                _ = try d.badge(t, root, th, .base, "x", .success);
                break :blk "badge";
            },
            3 => blk: {
                _ = try d.chip(t, m, th, root, .base, "x", .accent, "c");
                break :blk "chip";
            },
            4 => blk: {
                _ = try d.alert(t, root, th, .base, .danger, "a", "b");
                break :blk "alert";
            },
            5 => blk: {
                _ = try d.separator(t, root, th, .base, .horizontal, "s");
                break :blk "separator";
            },
            6 => blk: {
                _ = try d.progressBar(t, root, th, .base, 0.5);
                break :blk "progressBar";
            },
            7 => blk: {
                _ = try d.spinner(t, root, th, .base, 20);
                break :blk "spinner";
            },
            8 => blk: {
                _ = try ui_plume.containers.pane(t, root, th, "p");
                break :blk "pane";
            },
            9 => blk: {
                _ = try ui_plume.containers.subpane(t, root, th, "p");
                break :blk "subpane";
            },
            10 => blk: {
                _ = try ui_plume.containers.group(t, root, th, "p");
                break :blk "group";
            },
            11 => blk: {
                _ = try ui_plume.containers.card(t, root, th, .base, "p", "q");
                break :blk "card";
            },
            12 => blk: {
                _ = try c.button.button(t, m, th, root, .{ .label = "b", .icon = .check });
                break :blk "button";
            },
            13 => blk: {
                _ = try c.inputs.textInput(t, m, th, root, .{ .text = "t" });
                break :blk "textInput";
            },
            14 => blk: {
                _ = try c.inputs.slider(t, m, th, root, .{ .value = 50 });
                break :blk "slider";
            },
            15 => blk: {
                _ = try c.inputs.numberInput(t, m, th, root, .{});
                break :blk "numberInput";
            },
            16 => blk: {
                _ = try c.inputs.vec3Input(t, m, th, root, .{ 1, 2, 3 }, "x", "y", "z", .base);
                break :blk "vec3Input";
            },
            17 => blk: {
                _ = try c.inputs.textarea(t, m, th, root, "x", 60, 100, "t", .base);
                break :blk "textarea";
            },
            18 => blk: {
                _ = try c.inputs.combobox(t, m, th, root, &.{ "a", "b" }, 0, "t", .base);
                break :blk "combobox";
            },
            19 => blk: {
                _ = try c.inputs.rangeSlider(t, m, th, root, 2, 5, 0, 10, "t", .base);
                break :blk "rangeSlider";
            },
            20 => blk: {
                _ = try c.toggles.checkbox(t, m, th, root, .{ .label = "c", .checked = true });
                break :blk "checkbox";
            },
            21 => blk: {
                _ = try c.toggles.radio(t, m, th, root, .{ .label = "c" });
                break :blk "radio";
            },
            22 => blk: {
                _ = try c.toggles.toggleSwitch(t, m, th, root, .{});
                break :blk "switch";
            },
            23 => blk: {
                _ = try c.toggles.accordion(t, m, th, root, .{ .title = "t" });
                break :blk "accordion";
            },
            24 => blk: {
                _ = try c.overlays.select(t, m, th, root, &.{ "x", "y" }, 0, "s", .base);
                break :blk "select";
            },
            25 => blk: {
                const lv = try c.overlays.listView(t, m, th, root, 60, "l", .base);
                _ = try c.overlays.listRow(t, m, th, lv, 0, "row", true);
                break :blk "listView";
            },
            26 => blk: {
                _ = try c.overlays.alertDialog(t, m, th, "T", "M", "OK", "No", true, true, "d");
                break :blk "alertDialog";
            },
            27 => blk: {
                _ = try c.tooling.tabStrip(t, m, th, root, &.{ "a", "b" }, 0, "t", .base);
                break :blk "tabStrip";
            },
            28 => blk: {
                const tv = try c.tooling.treeView(t, th, root, .base);
                _ = try c.tooling.treeItem(t, m, th, tv, "n", true, "n", .base);
                break :blk "treeView";
            },
            29 => blk: {
                _ = try c.data.table(t, m, th, root, &.{.{ .header = "v" }}, &.{&.{"1"}}, .{}, "t");
                break :blk "table";
            },
            30 => blk: {
                _ = try c.navigation.breadcrumb(t, m, th, root, &.{ "a", "b" }, "t", .base);
                break :blk "breadcrumb";
            },
            31 => blk: {
                _ = try c.editor.segmented(t, m, th, root, &.{ "a", "b" }, 0, "t", .base);
                break :blk "segmented";
            },
            32 => blk: {
                _ = try c.editor.numberProperty(t, m, th, root, "Mass", 4, 1, "mass", .higher);
                break :blk "numberProperty";
            },
            else => blk: {
                _ = try c.layout.searchInput(t, m, th, root, "find", "s", .base);
                break :blk "searchInput";
            },
        };
        try out.append(a, .{ .name = name, .first = first, .last = t.nodes.items.len });
    }
}

test "changing the theme repaints every part of every widget" {
    var dark: Fixture = undefined;
    try dark.init();
    defer dark.deinit();
    var light: Fixture = undefined;
    try light.init();
    defer light.deinit();
    light.th.* = ui_plume.UiTheme.initLight();
    var a: std.ArrayList(Swatch) = .empty;
    defer a.deinit(testing.allocator);
    var b: std.ArrayList(Swatch) = .empty;
    defer b.deinit(testing.allocator);
    try buildAll(&dark, &a);
    try buildAll(&light, &b);
    try idle(&dark, 3);
    dark.th.* = ui_plume.UiTheme.initLight();
    try idle(&dark, 4);
    try idle(&light, 7);
    for (a.items, b.items) |x, y| {
        for (x.first..x.last, y.first..) |i, j| {
            const p = &dark.tree.nodes.items[i];
            const q = &light.tree.nodes.items[j];
            errdefer std.debug.print("stale colour in {s}, node {d}\n", .{ x.name, i - x.first });
            try testing.expectEqual(q.style.bg_color, p.style.bg_color);
            if (p.text.len > 0) try testing.expectEqual(q.style.text_color, p.style.text_color);
            try testing.expectEqual(q.style.border_color, p.style.border_color);
            if (p.paint_extra == .icon) try testing.expectEqual(q.paint_extra.icon.color, p.paint_extra.icon.color);
        }
    }
}

test "metrics, fonts and borders of the theme change at run time" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const button = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "b" });
    const input = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{});
    const box = try c.toggles.checkbox(f.tree, f.mgr, f.th, root, .{ .label = "c" });
    try idle(&f, 2);
    const font_before = f.node(button.node).style.font_scale;
    f.th.metrics.row_height = 40;
    f.th.metrics.corner_radius = 11;
    f.th.metrics.border_width = 3;
    f.th.metrics.checkbox_size = 30;
    f.th.metrics.font_medium *= 2;
    f.th.font = .{ .id = 9 };
    try idle(&f, 2);
    try testing.expectEqual(@as(f32, 40), f.node(button.node).layout.height);
    try testing.expectEqual(@as(f32, 40), f.node(input).layout.height);
    try testing.expectEqual(@as(f32, 11), f.node(button.node).style.corner_radii[0]);
    try testing.expectEqual(@as(f32, 3), f.node(input).style.border_widths[0]);
    try testing.expectEqual(@as(f32, 30), f.node(box.box).layout.width);
    try testing.expectEqual(font_before * 2, f.node(button.node).style.font_scale);
    try testing.expectEqual(@as(u32, 9), f.node(button.node).style.font_id);
}

test "a widget style applies per part and per state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const look: ui_plume.PartStyle = .{
        .normal = .{ .bg = .rgb(0.1, 0.2, 0.3), .radius = 12, .font_size = 22, .border_width = 2 },
        .hover = .{ .bg = .{ .token = .button_primary_bg } },
        .pressed = .{ .bg = .{ .color = magenta } },
        .focus = .{ .border = .{ .color = green } },
        .disabled = .{ .text = .{ .color = green }, .opacity = 0.5 },
    };
    const b = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "b", .style = &look });
    const plain = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "p" });
    try idle(&f, 2);
    const s = &f.node(b.node).style;
    try testing.expectEqual(ui_plume.Paint.rgb(0.1, 0.2, 0.3).color, s.bg_color);
    try testing.expectEqual([4]f32{ 12, 12, 12, 12 }, s.corner_radii);
    try testing.expectEqual(@as(f32, 2), s.border_widths[0]);
    const r = f.node(b.node).layout;
    f.input.beginFrame();
    f.input.injectMouseMove(r.x + 4, r.y + 4);
    try f.frame();
    try idle(&f, 1);
    try testing.expectEqual(f.th.color(.button_primary_bg, b.level), f.node(b.node).style.bg_color);
    f.input.beginFrame();
    f.input.injectMouseButton(.left, true);
    try f.frame();
    try idle(&f, 1);
    try testing.expectEqual(magenta, f.node(b.node).style.bg_color);
    f.input.beginFrame();
    f.input.injectMouseButton(.left, false);
    f.input.injectMouseMove(790, 595);
    try f.frame();
    f.focus(b.node);
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(b.node).style.border_color);
    f.node(b.node).disabled = true;
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(b.node).style.text_color);
    try testing.expectEqual(@as(f32, 0.5), f.node(b.node).style.opacity);
    // The other button is untouched.
    try testing.expectEqual(f.th.color(.button_bg, plain.level), f.node(plain.node).style.bg_color);
}

test "a style sheet styles parts and classes, and can be edited while widgets are shown" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var sheet = ui_plume.StyleSheet.init(testing.allocator);
    defer sheet.deinit();
    f.th.sheet = &sheet;
    defer f.th.sheet = null;
    const root = try page(&f);
    const plain = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{});
    const named = try c.inputs.textInput(f.tree, f.mgr, f.th, root, .{ .class = "danger" });
    const slider = try c.inputs.slider(f.tree, f.mgr, f.th, root, .{ .value = 50 });
    const box = try c.toggles.checkbox(f.tree, f.mgr, f.th, root, .{ .label = "c" });
    try idle(&f, 2);
    try sheet.set(.text_input, .{ .normal = .{ .radius = 9, .bg = .{ .color = green } } });
    try sheet.set(.slider_fill, .{ .normal = .{ .bg = .{ .color = magenta } } });
    try sheet.set(.checkbox_box, .{ .checked = .{ .bg = .{ .color = green } } });
    try sheet.defineToken("brand", magenta);
    try sheet.setClass("danger", .text_input, .{ .normal = .{ .bg = .named("brand") } });
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(plain).style.bg_color);
    try testing.expectEqual(magenta, f.node(named).style.bg_color);
    // The class rule changes only what it names.
    try testing.expectEqual(@as(f32, 9), f.node(named).style.corner_radii[0]);
    try testing.expectEqual(magenta, f.node(slider.fill_bar).style.bg_color);
    try testing.expect(!std.meta.eql(green, f.node(box.box).style.bg_color));
    try f.click(box.root);
    f.input.injectMouseMove(790, 595);
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(box.box).style.bg_color);
    try sheet.defineToken("brand", green);
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(named).style.bg_color);
    sheet.remove(null, .text_input);
    sheet.remove("danger", .text_input);
    try idle(&f, 2);
    try testing.expectEqual(f.th.color(.field_bg, .base), f.node(plain).style.bg_color);
    try testing.expectEqual(f.th.color(.field_bg, .base), f.node(named).style.bg_color);
}

test "a subtree can switch to another theme" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const left = try f.tree.createNode(root, .{ .id = "l", .kind = .panel, .style = .{ .direction = .column } });
    const right = try f.tree.createNode(root, .{ .id = "r", .kind = .panel, .style = .{ .direction = .column } });
    const a = try c.button.button(f.tree, f.mgr, f.th, left, .{ .label = "a" });
    const b = try c.button.button(f.tree, f.mgr, f.th, right, .{ .label = "b" });
    const field = try c.inputs.numberInput(f.tree, f.mgr, f.th, right, .{});
    var light = ui_plume.UiTheme.initLight();
    try ui_plume.sync.watchTheme(f.mgr, &light);
    defer ui_plume.sync.unwatchTheme(f.mgr, &light);
    try skin.setTheme(f.tree, right, &light);
    try idle(&f, 2);
    try testing.expectEqual(f.th.color(.button_bg, a.level), f.node(a.node).style.bg_color);
    try testing.expectEqual(light.color(.button_bg, b.level), f.node(b.node).style.bg_color);
    const frame = f.node(field).parent.?;
    const level = skin.levelOf(f.tree, frame);
    try testing.expectEqual(light.color(.field_bg, level), f.tree.nodes.items[frame].style.bg_color);
    light.setToken(.button_bg, green);
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(b.node).style.bg_color);
}

test "parts of widgets without style properties can be styled by part" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    const card = try ui_plume.containers.card(f.tree, root, f.th, .base, "p", "q");
    const count = try skin.setPartStyle(f.tree, root, .card, .{ .normal = .{ .bg = .{ .color = magenta } } });
    try testing.expect(count > 0);
    try idle(&f, 2);
    _ = card;
    const idx = skin.findPart(f.tree, root, .card).?;
    try testing.expectEqual(magenta, f.node(idx).style.bg_color);
}

const sample_theme =
    \\{
    \\  "version": 1,
    \\  "base": "light",
    \\  "accent": "#d96c2c",
    \\  "tokens": { "button_bg": "$brand", "field_bg": "semantic.fill_accent_default" },
    \\  "semantic": { "text_default": [0.123, 0.2, 0.3] },
    \\  "levels": { "floating": { "text_default": "#abc" } },
    \\  "metrics": { "row_height": 31, "corner_radius": 4.5 },
    \\  "font": 7,
    \\  "custom": { "brand": "#ff7a00cc" },
    \\  "styles": {
    \\    "button": {
    \\      "radius": 8, "padding": [1, 2, 3, 4], "width": "50%",
    \\      "hover": { "bg": "token.button_primary_bg", "shadow": { "offset_y": -2, "color": "$brand" } },
    \\      "disabled": { "opacity": 0.4, "width": "1.5rem" }
    \\    }
    \\  },
    \\  "classes": { "danger": { "text_input": { "border": "$brand", "width": { "grow": 2 } } } }
    \\}
;

fn expectSameTheme(a: *const ui_plume.UiTheme, b: *const ui_plume.UiTheme) !void {
    try testing.expectEqualDeep(a.props, b.props);
    try testing.expectEqualDeep(a.metrics, b.metrics);
    try testing.expectEqualDeep(a.font, b.font);
    try testing.expectEqualDeep(a.sheet.?.custom.values(), b.sheet.?.custom.values());
    try testing.expectEqual(a.sheet.?.rules.count(), b.sheet.?.rules.count());
    for (a.sheet.?.rules.keys(), a.sheet.?.rules.values()) |key, rule| {
        try testing.expectEqualDeep(rule.*, b.sheet.?.rule(key.class, key.part).?.*);
    }
}

test "a theme file sets every section and survives saving and loading" {
    var sheet = ui_plume.StyleSheet.init(testing.allocator);
    defer sheet.deinit();
    var th = ui_plume.UiTheme.initDark();
    try ui_plume.theme_file.load(testing.allocator, sample_theme, &th, &sheet, null);
    const brand = try ui_plume.style.parseHex("#ff7a00cc");
    try testing.expect(th.isLight());
    try testing.expectEqual(brand, th.color(.button_bg, .base));
    try testing.expectEqual(th.semantic(.fill_accent_default, .base), th.color(.field_bg, .base));
    try testing.expectEqual(try ui_plume.style.parseHex("#abc"), th.color(.text_main, .floating));
    try testing.expectEqual(@as(f32, 0.123), th.color(.text_main, .base).r);
    try testing.expectEqual(@as(f32, 31), th.metrics.row_height);
    const rule = sheet.rule(0, .button).?;
    try testing.expectEqual(@as(?f32, 8), rule.normal.radius);
    try testing.expectEqual(@as(f32, 4), rule.normal.padding.?.left);
    try testing.expectEqual(brand, rule.hover.shadow.?.color);
    try testing.expectEqual(@as(?ui_core.SizeSpec, .{ .rem = 1.5 }), rule.disabled.width);
    try testing.expect(sheet.rule(ui_plume.style.nameHash("danger"), .text_input) != null);

    var text: std.Io.Writer.Allocating = .init(testing.allocator);
    defer text.deinit();
    try ui_plume.theme_file.save(&th, &text.writer);
    var again_sheet = ui_plume.StyleSheet.init(testing.allocator);
    defer again_sheet.deinit();
    var again = ui_plume.UiTheme.initDark();
    var diag: ui_plume.theme_file.Diagnostic = .{};
    errdefer std.debug.print("{s}\n{s}\n", .{ diag.message(), text.written() });
    try ui_plume.theme_file.load(testing.allocator, text.written(), &again, &again_sheet, &diag);
    try expectSameTheme(&th, &again);
}

test "a broken theme file changes nothing and says where the mistake is" {
    var sheet = ui_plume.StyleSheet.init(testing.allocator);
    defer sheet.deinit();
    try sheet.defineToken("mine", green);
    var th = ui_plume.UiTheme.initDark();
    const before = th.fingerprint();
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "{\n \"version\": 1,\n oops }", "line 3" },
        .{ "{\"base\": \"dark\"}", "version" },
        .{ "{\"version\": 1, \"colours\": {}}", "colours" },
        .{ "{\"version\": 1, \"tokens\": {\"button_bgg\": \"#fff\"}}", "button_bgg" },
        .{ "{\"version\": 1, \"tokens\": {\"button_bg\": \"$nope\"}}", "$nope" },
        .{ "{\"version\": 1, \"metrics\": {\"row_height\": -4}}", "row_height" },
        .{ "{\"version\": 1, \"styles\": {\"button\": {\"hover\": {\"bg\": \"red\"}}}}", "red" },
        .{ "{\"version\": 1, \"styles\": {\"button\": {\"width\": \"wide\"}}}", "width" },
        .{ "[]", "object" },
    };
    for (cases) |case| {
        var diag: ui_plume.theme_file.Diagnostic = .{};
        try testing.expectError(error.InvalidTheme, ui_plume.theme_file.load(testing.allocator, case[0], &th, &sheet, &diag));
        errdefer std.debug.print("{s} -> {s}\n", .{ case[0], diag.message() });
        try testing.expect(std.mem.indexOf(u8, diag.message(), case[1]) != null);
    }
    try testing.expectError(error.UnsupportedVersion, ui_plume.theme_file.load(testing.allocator, "{\"version\": 2}", &th, &sheet, null));
    try testing.expectEqual(before, th.fingerprint());
    try testing.expectEqual(@as(?graphics.Color, green), sheet.token(ui_plume.style.nameHash("mine")));
}

fn loadUnderFailure(allocator: std.mem.Allocator) !void {
    var sheet = ui_plume.StyleSheet.init(allocator);
    defer sheet.deinit();
    var th = ui_plume.UiTheme.initDark();
    try ui_plume.theme_file.load(allocator, sample_theme, &th, &sheet, null);
}

test "loading a theme releases everything when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, loadUnderFailure, .{});
}

test "a watched theme file repaints widgets, and a broken save keeps the last look" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const path = try std.fmt.allocPrint(testing.allocator, ".zig-cache/tmp/{s}/t.json", .{&tmp.sub_path});
    defer testing.allocator.free(path);
    var sheet = ui_plume.StyleSheet.init(testing.allocator);
    defer sheet.deinit();
    defer f.th.sheet = null;
    var watcher: ui_plume.ThemeWatcher = .init(io, testing.allocator, path, f.th, &sheet);
    try testing.expectEqual(.failed, watcher.poll());
    try testing.expectEqual(.unchanged, watcher.poll());

    const root = try page(&f);
    const b = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "t.json", .data = "{\"version\":1,\"tokens\":{\"button_bg\":\"#00ff00\"}}" });
    try testing.expectEqual(.reloaded, watcher.poll());
    try testing.expectEqual(.unchanged, watcher.poll());
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(b.node).style.bg_color);

    try tmp.dir.writeFile(io, .{ .sub_path = "t.json", .data = "{\"version\":1," });
    try testing.expectEqual(.failed, watcher.poll());
    try testing.expect(watcher.diagnostic.message().len > 0);
    try idle(&f, 2);
    try testing.expectEqual(green, f.node(b.node).style.bg_color);

    f.th.setToken(.button_bg, magenta);
    try ui_plume.theme_file.saveFile(io, testing.allocator, f.th, path);
    f.th.setToken(.button_bg, green);
    try testing.expectEqual(.reloaded, watcher.poll());
    try testing.expectEqual(magenta, f.th.color(.button_bg, .base));
}

test "a widget with nothing to repaint still follows an unwatched theme and direct edits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var other = ui_plume.UiTheme.initLight();
    const b = try c.button.button(f.tree, f.mgr, &other, root, .{ .label = "b" });
    const own = try c.button.button(f.tree, f.mgr, f.th, root, .{ .label = "c" });
    try idle(&f, 3);
    other.setToken(.button_bg, green);
    try idle(&f, 1);
    try testing.expectEqual(green, f.node(b.node).style.bg_color);
    // Watched, then no longer watched: changes must not be missed in between.
    try ui_plume.sync.watchTheme(f.mgr, &other);
    try idle(&f, 2);
    ui_plume.sync.unwatchTheme(f.mgr, &other);
    try idle(&f, 1);
    other.setToken(.button_bg, magenta);
    try idle(&f, 1);
    try testing.expectEqual(magenta, f.node(b.node).style.bg_color);

    c.button.syncButtonStyle(f.tree, f.th, .{ .node = own.node, .variant = .primary, .level = own.level });
    try idle(&f, 3);
    try testing.expectEqual(f.th.color(.button_primary_bg, own.level), f.node(own.node).style.bg_color);
    f.node(own.node).disabled = true;
    try idle(&f, 1);
    try testing.expectEqual(f.th.color(.button_primary_bg_disabled, own.level), f.node(own.node).style.bg_color);
}

/// Every field of a widget style, filled with a background that differs per field.
fn Looks(comptime T: type) type {
    return struct {
        const names = std.meta.fieldNames(T);
        parts: [names.len]ui_plume.PartStyle = undefined,

        fn color(i: usize) graphics.Color {
            return .{ .r = 1, .g = @as(f32, @floatFromInt(i + 1)) / 16.0, .b = 0.25, .a = 1 };
        }

        fn style(self: *@This()) T {
            var out: T = .{};
            inline for (names, 0..) |name, i| {
                self.parts[i] = .{ .normal = .{ .bg = .{ .color = color(i) } }, .checked = .{ .bg = .{ .color = color(i) } } };
                @field(out, name) = &self.parts[i];
            }
            return out;
        }

        /// Checks that some node of `parts[i]` shows the background of field `i`.
        fn expect(f: *Fixture, parts: [names.len]ui_plume.Part) !void {
            for (parts, 0..) |part, i| {
                errdefer std.debug.print("{s}.{s} is not styled\n", .{ @typeName(T), names[i] });
                var found = false;
                for (f.tree.nodes.items, 0..) |*n, idx| {
                    const own = skin.of(f.tree, idx) orelse continue;
                    if (own.spec.part == part and std.meta.eql(n.style.bg_color, color(i))) found = true;
                }
                try testing.expect(found);
            }
        }
    };
}

test "every style field reaches the part it names" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const root = try page(&f);
    var slider: Looks(c.inputs.SliderStyle) = .{};
    var number: Looks(c.inputs.NumberInputStyle) = .{};
    var combo: Looks(c.inputs.ComboboxStyle) = .{};
    var toggle: Looks(c.toggles.ToggleStyle) = .{};
    var track: Looks(c.toggles.SwitchStyle) = .{};
    var accordion: Looks(c.toggles.AccordionStyle) = .{};
    var item: Looks(c.tooling.TreeItemStyle) = .{};
    var table: Looks(c.data.TableStyle) = .{};
    var entry: Looks(c.layout.MenuItemStyle) = .{};
    _ = try c.inputs.slider(f.tree, f.mgr, f.th, root, .{ .value = 50, .style = slider.style() });
    _ = try c.inputs.numberInput(f.tree, f.mgr, f.th, root, .{ .sigil_color = .button_primary_bg, .axis_label = "X", .style = number.style() });
    _ = try c.inputs.comboboxEx(f.tree, f.mgr, f.th, root, &.{ "a", "b" }, 0, .{ .style = combo.style() }, "t", .base);
    _ = try c.toggles.checkbox(f.tree, f.mgr, f.th, root, .{ .label = "c", .checked = true, .style = toggle.style() });
    _ = try c.toggles.toggleSwitch(f.tree, f.mgr, f.th, root, .{ .style = track.style() });
    _ = try c.toggles.accordion(f.tree, f.mgr, f.th, root, .{ .title = "t", .style = accordion.style() });
    const view = try c.tooling.treeView(f.tree, f.th, root, .base);
    _ = try c.tooling.treeItemEx(f.tree, f.mgr, f.th, view, "n", .{ .style = item.style() }, "n");
    _ = try c.data.table(f.tree, f.mgr, f.th, root, &.{.{ .header = "v" }}, &.{&.{"1"}}, .{ .style = table.style() }, "t");
    const menu = try c.overlays.menu(f.tree, f.mgr, f.th, root, "File", .base);
    _ = try c.layout.menuItemEx(f.tree, f.mgr, f.th, menu, .{ .label = "x", .kind = .checkbox, .checked = true, .shortcut = "Ctrl+S", .style = entry.style() });
    try idle(&f, 3);
    try @TypeOf(slider).expect(&f, .{ .slider_track, .slider_fill, .slider_label });
    try @TypeOf(number).expect(&f, .{ .number_frame, .number_sigil, .number_label, .number_value, .number_stepper });
    try @TypeOf(combo).expect(&f, .{ .combobox, .combobox_popup, .text_input, .combobox_option });
    try @TypeOf(toggle).expect(&f, .{ .checkbox, .checkbox_box, .checkbox_mark, .checkbox_label });
    try @TypeOf(track).expect(&f, .{ .switch_track, .switch_knob });
    try @TypeOf(accordion).expect(&f, .{ .accordion, .disclosure, .disclosure_icon, .disclosure_label, .accordion_body });
    try @TypeOf(item).expect(&f, .{ .tree_row, .tree_chevron, .tree_icon, .tree_label });
    try @TypeOf(table).expect(&f, .{ .table, .table_header, .table_header_cell, .table_row, .table_cell });
    try @TypeOf(entry).expect(&f, .{ .menu_item, .menu_mark, .menu_shortcut });
}
