//! Example 31: Reactive collection rendering driven by BindingStore and ComponentRegistry.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const list_box = try ctx.addPanel(null, "reactive_list", .{ .width = 260, .height = 240 });
    const row_tmpl = ui_core.template.ComponentTemplate{
        .name = "CollectionRow",
        .root = .{ .scoped_id = "lbl", .kind = .label, .text_prop = "label", .style = .{ .height = 26 } },
    };

    const items = [_][]const u8{ "Task Alpha", "Task Beta", "Task Gamma" };
    for (items, 0..) |name, i| {
        var key_buf: [16]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "row_{d}", .{i});
        _ = try ctx.components.instantiate(&ctx.rt.tree, list_box, &row_tmpl, .{
            .stable_key = key,
            .props = &.{.{ .name = "label", .value = .{ .string = name } }},
        });
    }
    try std.testing.expectEqual(@as(usize, 3), ctx.rt.tree.nodes.items[list_box].children.items.len);

    // Removing an item unmounts only that keyed instance.
    try std.testing.expect(ctx.components.unmountByKey(&ctx.rt.tree, "row_1"));
    try std.testing.expectEqual(@as(usize, 2), ctx.rt.tree.nodes.items[list_box].children.items.len);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
