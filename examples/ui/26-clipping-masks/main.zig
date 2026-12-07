//! Example 26: Ancestor clip_children scissor rects and is_portal escaping clip boundaries.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const clipped = try ctx.addPanel(null, "clipped_box", .{
        .width = 160,
        .height = 80,
        .clip_children = true,
    });
    _ = try ctx.addLabel(clipped, "inner_lbl", "Clipped inside box", .{ .height = 24 });
    _ = try ctx.addPanel(clipped, "portal_dropdown", .{
        .position = .absolute,
        .left = 10,
        .top = 75,
        .width = 180,
        .height = 90,
        .layer = .overlay,
        .is_portal = true,
    });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    var has_clip = false;
    for (cmds) |cmd| {
        if (cmd == .clip_push) has_clip = true;
    }
    try std.testing.expect(has_clip);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
