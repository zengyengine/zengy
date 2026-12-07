//! Example 38: Projecting 3D world positions to 2D UI indicator coordinates with edge clamping.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const identity = [16]f32{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    };
    const center = ui_core.world_anchor.projectWorldAnchor(.{ 0.0, 0.0, 0.5 }, identity, 800, 600, false);
    try std.testing.expect(center.visible);
    try std.testing.expectApproxEqAbs(@as(f32, 400.0), center.x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 300.0), center.y, 1e-3);

    const clamped = ui_core.world_anchor.projectWorldAnchorClamped(identity, .{ 2.5, 0.0, 0.5 }, 800, 600, 24.0);
    try std.testing.expect(clamped.x <= 800.0 - 24.0 + 1e-3);

    _ = try ctx.addPanel(null, "marker_pin", .{
        .position = .absolute,
        .left = center.x - 16,
        .top = center.y - 16,
        .width = 32,
        .height = 32,
    });
    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
