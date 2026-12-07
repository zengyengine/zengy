//! Example 39: Offscreen render-to-texture UI surface configured via UiSurfaceRegistry.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 512, 256);
    defer ctx.deinit();

    _ = try ctx.addPanel(null, "rtt_card", .{ .width = 512, .height = 256, .padding = 16 });

    var reg = ui_core.surface.UiSurfaceRegistry.init(allocator);
    defer reg.deinit();

    const rtt = try reg.createWithConfig(.{
        .mode = .offscreen,
        .width = 512,
        .height = 256,
        .tree = &ctx.rt.tree,
        .render_target_texture_id = 700,
    });
    const resolved = reg.resolve(rtt).?;
    try std.testing.expectEqual(@as(u64, 700), resolved.render_target_texture_id);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
