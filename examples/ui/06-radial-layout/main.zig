//! Example 06: Radial layout arranging child nodes around a circular ring.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const ring = try ctx.addPanel(null, "radial_menu", .{
        .layout_mode = .radial,
        .width = 320,
        .height = 320,
    });

    var items: [4]usize = undefined;
    const labels = [_][]const u8{ "North", "East", "South", "West" };
    for (labels, 0..) |lbl, i| {
        items[i] = try ctx.addButton(ring, lbl, lbl, lbl, .{
            .width = 64,
            .height = 32,
        });
    }

    ctx.step(1.0 / 60.0);
    const r0 = ctx.rt.tree.nodes.items[items[0]].layout;
    const r2 = ctx.rt.tree.nodes.items[items[2]].layout;
    try std.testing.expect(@abs(r0.x - r2.x) > 1.0 or @abs(r0.y - r2.y) > 1.0);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
