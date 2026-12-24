//! Example 46: ui_plume styled widget gallery (pane, subpane, group, buttons, toggles, slider).
const std = @import("std");
const ui_core = @import("ui_core");
const ui_plume = @import("ui_plume");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const th = ui_plume.UiTheme.initDark();
    const p = try ui_plume.containers.pane(&ctx.rt.tree, null, &th, "Widget Gallery");
    const sp = try ui_plume.containers.subpane(&ctx.rt.tree, p.body, &th, "Controls");
    const grp = try ui_plume.containers.group(&ctx.rt.tree, sp.body, &th, "Actions");

    _ = try ui_plume.controls.button.button(&ctx.rt.tree, &ctx.widgets, &th, grp.body, .{ .label = "Primary", .variant = .primary });
    _ = try ui_plume.controls.toggles.checkbox(&ctx.rt.tree, &ctx.widgets, &th, grp.body, .{ .label = "Enable Grid", .checked = true });
    _ = try ui_plume.controls.inputs.slider(&ctx.rt.tree, &ctx.widgets, &th, grp.body, .{ .value = 40, .min = 0, .max = 100 });
    _ = try ui_plume.display.label(&ctx.rt.tree, grp.body, &th, .highest, "Ready", .dim);

    const Mode = enum { move, rotate, scale };
    _ = try ui_plume.controls.editor.enumSelector(Mode, &ctx.rt.tree, &ctx.widgets, &th, grp.body, .move, "mode", .highest);
    var tabs = try ui_plume.controls.layout.tabView(&ctx.rt.tree, &ctx.widgets, &th, grp.body, &.{ "Scene", "Game" }, 0, "view", .highest);
    _ = try ui_plume.controls.layout.addTabCloseButton(&ctx.rt.tree, &ctx.widgets, &th, &tabs, 1);
    try ui_plume.controls.layout.enableTabReorder(&ctx.widgets, &tabs);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
