//! Example 53: Headless stress test creating, stepping, painting, and destroying 1,000+ nodes.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 1280, 720);
    defer ctx.deinit();

    const root = try ctx.addPanel(null, "stress_root", .{
        .layout_mode = .grid,
        .grid = .{ .columns = 20 },
        .width = 1200,
        .height = 700,
        .gap = 2,
    });

    for (0..1000) |i| {
        var buf: [20]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "cell_{d}", .{i});
        _ = try ctx.addLabel(root, id, "x", .{ .width = 24, .height = 14 });
    }
    try std.testing.expectEqual(@as(usize, 1001), ctx.rt.tree.nodeCount());

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try std.testing.expect(cmds.len >= 1000);

    ctx.rt.destroySubtree(root);
    try std.testing.expectEqual(@as(usize, 0), ctx.rt.tree.nodeCount());
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
