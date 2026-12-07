//! Example 11: Input consumption checks, PointerEvents.none passthrough, and preventDefault.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const bg = try ctx.addButton(null, "bg_btn", "Background", "bg", .{ .width = 240, .height = 120 });
    _ = try ctx.addPanel(bg, "passthrough_overlay", .{
        .position = .absolute,
        .width = 240,
        .height = 120,
        .pointer_events = .none,
    });
    const tb = try ctx.addTextbox(null, "search_box", "", .{ .width = 240, .height = 36 });

    ctx.step(1.0 / 60.0);
    // Pointer passes through .pointer_events = .none overlay to hit bg_btn.
    try std.testing.expectEqual(@as(?usize, bg), ctx.rt.tree.hitTest(40, 40));
    try std.testing.expect(!ui_core.focus.inputConsumed(&ctx.rt.tree));

    // Focusing a textbox signals that UI is consuming keyboard input.
    ctx.rt.tree.focused_node = tb;
    try std.testing.expect(ui_core.focus.inputConsumed(&ctx.rt.tree));

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
