//! Example 37: Managing multiple independent UI surfaces via UiSurfaceRegistry.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    var reg = ui_core.surface.UiSurfaceRegistry.init(allocator);
    defer reg.deinit();

    const main_surf = try reg.create(.screen, 1280, 720, 1.0);
    const aux_surf = try reg.create(.offscreen, 512, 256, 1.0);
    try std.testing.expect(reg.resize(aux_surf, 640, 320, 1.5));

    try std.testing.expectEqual(ui_core.surface.UiSurfaceMode.screen, reg.resolve(main_surf).?.mode);
    try std.testing.expectApproxEqAbs(@as(f32, 640.0), reg.resolve(aux_surf).?.width, 1e-5);

    _ = try ctx.addLabel(null, "surface_info", "Multi-surface active", .{ .width = 240, .height = 32 });
    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
