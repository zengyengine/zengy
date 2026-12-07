//! Example 23: Semantic UiTheme presets (dark, light, highContrast) applied to panels and buttons.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const dark = ui_core.theme.UiTheme.dark();
    const hc = ui_core.theme.UiTheme.highContrast();

    var panel_style = ui_core.UiStyle{ .width = 260, .height = 120, .padding = 12 };
    dark.applyPanelStyle(&panel_style);
    const panel = try ctx.addPanel(null, "themed_panel", panel_style);

    var btn_style = ui_core.UiStyle{ .width = 140, .height = 36 };
    hc.applyButtonStyle(&btn_style);
    _ = try ctx.addButton(panel, "hc_btn", "High Contrast", "hc", btn_style);

    try std.testing.expect(hc.text_primary.r >= dark.text_primary.r);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
