//! Example 28: Eased property transitions, ping-pong repeat, and SpringSpec convergence.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const card = try ctx.addPanel(null, "animated_card", .{ .width = 160, .height = 80 });
    const card_id = ctx.rt.tree.idOf(card).?;

    try ctx.rt.transitions.start(.{
        .node = card_id,
        .duration_s = 0.5,
        .repeat_count = 1,
        .ping_pong = true,
        .easing = .ease_in_out_cubic,
        .from_alpha = 0.2,
        .to_alpha = 1.0,
    });

    ctx.step(0.25);
    try std.testing.expect(ctx.rt.tree.nodes.items[card].style.opacity > 0.3);

    var spring = ui_core.transitions.SpringSpec{ .stiffness = 180, .damping = 20, .target = 100 };
    for (0..30) |_| _ = spring.step(1.0 / 60.0);
    try std.testing.expect(spring.value > 50.0);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
