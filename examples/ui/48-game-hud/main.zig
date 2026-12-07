//! Example 48: Custom overlay HUD built purely with ui_core and graphics (without importing ui_plume).
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 1280, 720);
    defer ctx.deinit();

    const hud_root = try ctx.addPanel(null, "overlay_hud", .{
        .width_spec = .{ .percent = 1.0 },
        .height_spec = .{ .percent = 1.0 },
        .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        .pointer_events = .none,
    });

    const status_card = try ctx.addPanel(hud_root, "status_card", .{
        .position = .absolute,
        .anchor = .top_left,
        .left = 16,
        .top = 16,
        .width = 220,
        .height = 68,
        .bg_color = .{ .r = 0.08, .g = 0.11, .b = 0.16, .a = 0.88 },
        .corner_radii = .{ 8, 8, 8, 8 },
    });
    _ = try ctx.addLabel(status_card, "energy_lbl", "Energy: 92%", .{ .height = 24 });

    const quick_bar = try ctx.addPanel(hud_root, "quick_bar", .{
        .position = .absolute,
        .anchor = .bottom_center,
        .bottom = 16,
        .direction = .row,
        .gap = 8,
        .width = 280,
        .height = 56,
        .pointer_events = .auto,
    });
    _ = try ctx.addButton(quick_bar, "slot_1", "1", "slot.1", .{ .width = 52, .height = 40 });
    _ = try ctx.addButton(quick_bar, "slot_2", "2", "slot.2", .{ .width = 52, .height = 40 });

    ctx.step(1.0 / 60.0);
    try std.testing.expect(!ui_core.focus.inputConsumed(&ctx.rt.tree));
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
