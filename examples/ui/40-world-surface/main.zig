//! Example 40: World-space planar UI surface raycasting and UV-to-local pointer mapping.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 400);
    defer ctx.deinit();

    const btn = try ctx.addButton(null, "kiosk_btn", "Activate", "activate", .{
        .position = .absolute,
        .left = 340,
        .top = 170,
        .width = 120,
        .height = 60,
    });

    var reg = ui_core.surface.UiSurfaceRegistry.init(allocator);
    defer reg.deinit();

    const surf = try reg.createWithConfig(.{
        .mode = .world_planar,
        .width = 800,
        .height = 400,
        .tree = &ctx.rt.tree,
        .world_origin = .{ 0, 1, 0 },
        .world_right = .{ 1, 0, 0 },
        .world_up = .{ 0, 1, 0 },
        .world_width = 4.0,
        .world_height = 2.0,
    });

    const hit = reg.raycastWorldPlanar(surf, .{ 0, 1, 4 }, .{ 0, 0, -1 }).?;
    ctx.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(?usize, btn), ctx.rt.tree.hitTest(hit.local_x, hit.local_y));

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
