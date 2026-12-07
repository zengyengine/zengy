//! Example 30: Change-driven typed BindingStore subscriptions and UI synchronization.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const readout = try ctx.addLabel(null, "progress_lbl", "0%", .{ .width = 200, .height = 32 });
    const readout_id = ctx.rt.tree.idOf(readout).?;

    const SubCtx = struct {
        tree: *ui_core.UiTree,
        node: usize,
        updates: usize = 0,
        fn onChange(raw: ?*anyopaque, _: []const u8, val: ui_core.binding.BindingValue) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.updates += 1;
            if (val == .text_) self.tree.setText(self.node, val.text_) catch {};
        }
    };
    var sub = SubCtx{ .tree = &ctx.rt.tree, .node = readout };

    try ctx.rt.bindings.subscribe("upload.status", readout_id, SubCtx.onChange, &sub);
    try ctx.rt.bindings.setAndNotify("upload.status", .{ .text_ = "75% Complete" });
    try ctx.rt.bindings.setAndNotify("upload.status", .{ .text_ = "75% Complete" }); // deduplicated

    try std.testing.expectEqual(@as(usize, 1), sub.updates);
    try std.testing.expectEqualStrings("75% Complete", ctx.rt.tree.nodes.items[readout].text);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
