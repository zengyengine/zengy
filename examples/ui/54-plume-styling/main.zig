//! Example 54: every way to change the look of `ui_plume` widgets.
//!
//! From the widest to the narrowest: a theme file, theme values in code, a style sheet with rules
//! and classes, the `style` of one widget, and direct writes to a node. The later ones win.
const std = @import("std");
const ui_plume = @import("ui_plume");
const harness = @import("../common/ui_example_harness.zig");

const controls = ui_plume.controls;

const theme_json = @embedFile("editor.theme.json");
const save_svg = @embedFile("save.svg");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();
    const tree = &ctx.rt.tree;
    const mgr = &ctx.widgets;

    // 1. A theme file. An editor would use `ui_plume.ThemeWatcher`, which reloads it when it
    //    changes on disk.
    var th = ui_plume.UiTheme.initDark();
    var sheet = ui_plume.StyleSheet.init(allocator);
    defer sheet.deinit();
    var problem: ui_plume.theme_file.Diagnostic = .{};
    ui_plume.theme_file.load(allocator, theme_json, &th, &sheet, &problem) catch |err| {
        std.debug.print("{s}\n", .{problem.message()});
        return err;
    };
    try ui_plume.sync.watchTheme(mgr, &th);

    // 2. Theme values can also change in code, at any time.
    th.metrics.row_height = 28;
    th.setSemantic(.focus_ring, ui_plume.Paint.hex("#ffb347").color);

    // 3. Rules for a part of every widget, and for a class.
    try sheet.set(.checkbox_box, .{ .normal = .{ .radius = 4 }, .checked = .{ .bg = .named("brand") } });
    try sheet.setClass("warning", .text_input, .{ .normal = .{ .border = .named("brand"), .border_width = 2 } });

    var save_icon: ui_plume.svg.Icon = try .parse(allocator, save_svg);
    defer save_icon.deinit();

    const pane = try ui_plume.containers.pane(tree, null, &th, "Styling");
    const tabs = try controls.layout.tabViewEx(tree, mgr, &th, pane.body, &.{ "Object", "World" }, 0, "tabs", .base, .{ .vertical = true, .strip_width = 90 });
    const body = tabs.panels[0];

    // 4. The look of one widget, per part and per state.
    _ = try controls.button.button(tree, mgr, &th, body, .{
        .shape = save_icon.shape(),
        .style = &.{
            .normal = .{ .bg = .hex("#24523b"), .radius = 14 },
            .hover = .{ .bg = .hex("#2f6b4d") },
            .disabled = .{ .opacity = 0.4 },
        },
    });
    const speed = try controls.inputs.slider(tree, mgr, &th, body, .{
        .value = 40,
        .style = .{ .fill = &.{ .normal = .{ .bg = .named("brand") } } },
    });
    _ = try controls.toggles.checkbox(tree, mgr, &th, body, .{ .label = "Visible", .checked = true });
    const name = try controls.inputs.textInput(tree, mgr, &th, body, .{ .text = "Player", .class = "warning" });
    _ = try controls.inputs.numberInput(tree, mgr, &th, body, .{
        .value = .{ .f64 = std.math.pi / 2.0 },
        .min = 0,
        .max = 2 * std.math.pi,
        .wrap = true,
        .units = .degrees,
    });

    // 5. A direct write to a node stays, whatever the widget does afterwards.
    tree.nodes.items[tree.resolveId(speed.root).?].style.opacity = 0.9;

    // One part of the window can use another theme.
    var light = ui_plume.UiTheme.initLight();
    try ui_plume.skin.setTheme(tree, tabs.panels[1], &light);
    _ = try controls.button.button(tree, mgr, &th, tabs.panels[1], .{ .label = "Light" });

    ctx.step(1.0 / 60.0);
    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();

    const brand = sheet.token(ui_plume.style.nameHash("brand")).?;
    const field = tree.nodes.items[tree.resolveId(name).?].style;
    try std.testing.expectEqual(brand, field.border_color);
    try std.testing.expectEqual(brand, tree.nodes.items[tree.resolveId(speed.fill_bar).?].style.bg_color);
    try std.testing.expectEqual(@as(f32, 0.9), tree.nodes.items[tree.resolveId(speed.root).?].style.opacity);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
