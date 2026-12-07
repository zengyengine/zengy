//! Example 25: Nine-slice border scaling and PaintExtra.image with ImageFit modes.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    _ = try ctx.addPanel(null, "nine_slice_frame", .{
        .width = 180,
        .height = 90,
        .nine_slice = .{ .left = 8, .top = 8, .right = 8, .bottom = 8, .tex_w = 32, .tex_h = 32 },
        .texture_region = .{ .texture_id = 101, .u0 = 0, .v0 = 0, .u1 = 1, .v1 = 1 },
    });

    _ = try ctx.rt.tree.createNode(null, .{
        .id = "fitted_preview",
        .kind = .panel,
        .style = .{ .width = 200, .height = 100 },
        .paint_extra = .{ .image = .{
            .texture_id = 102,
            .width = 64,
            .height = 64,
            .fit = .contain,
            .tint = .{ .r = 1, .g = 1, .b = 1, .a = 1 },
        } },
    });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    var image_cmds: usize = 0;
    for (cmds) |cmd| {
        if (cmd == .image) image_cmds += 1;
    }
    try std.testing.expect(image_cmds >= 10);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
