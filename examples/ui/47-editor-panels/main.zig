//! Example 47: Multi-pane editor layout built with ui_plume containers, tabs, and inspector property rows.
const std = @import("std");
const ui_core = @import("ui_core");
const ui_plume = @import("ui_plume");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 1024, 640);
    defer ctx.deinit();

    const th = ui_plume.UiTheme.initDark();
    const shell = try ctx.addPanel(null, "editor_shell", .{
        .direction = .row,
        .width = 1024,
        .height = 640,
        .gap = 8,
        .padding = 8,
        .bg_color = th.color(.window_bg, .base),
    });

    const left_pane = try ui_plume.containers.pane(&ctx.rt.tree, shell, &th, "Hierarchy");
    _ = try ui_plume.display.label(&ctx.rt.tree, left_pane.body, &th, .base, "RootNode", .main);

    const right_pane = try ui_plume.containers.pane(&ctx.rt.tree, shell, &th, "Inspector");
    const tabs = try ui_plume.controls.layout.tabView(&ctx.rt.tree, &ctx.widgets, &th, right_pane.body, &.{ "Transform", "Material" }, 0, "tab", .higher);
    const transform = tabs.panels[0];
    const position = try ui_plume.controls.editor.propertyRow(&ctx.rt.tree, &ctx.widgets, &th, transform, "Position", .higher);
    _ = try ui_plume.controls.editor.vectorInput(3, &ctx.rt.tree, &ctx.widgets, &th, position.value, .{ 0, 1, 0 }, "position", .higher);
    _ = try ui_plume.controls.editor.numberProperty(&ctx.rt.tree, &ctx.widgets, &th, transform, "Mass", 4, 1, "mass", .higher);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
