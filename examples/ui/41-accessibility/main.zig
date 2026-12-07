//! Example 41: Semantic accessibility snapshot extraction from a retained UiTree.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const root = try ctx.addPanel(null, "settings_panel", .{ .width = 300, .height = 200 });
    const btn = try ctx.addButton(root, "save_btn", "Save Changes", "save", .{ .height = 36 });
    ctx.rt.tree.nodes.items[btn].focused = true;

    var snapshot: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer snapshot.deinit(allocator);
    try ui_core.accessibility.buildSemanticSnapshot(allocator, &ctx.rt.tree, &snapshot);

    try std.testing.expectEqual(@as(usize, 2), snapshot.items.len);
    try std.testing.expectEqual(ui_core.accessibility.SemanticRole.button, snapshot.items[1].role);
    try std.testing.expectEqualStrings("Save Changes", snapshot.items[1].label);
    try std.testing.expect(snapshot.items[1].focused);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
