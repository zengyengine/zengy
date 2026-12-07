//! Example 13: Reusable ComponentTemplate instantiation, scoped IDs, props, slots, and lifecycle.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const tmpl = ui_core.template.ComponentTemplate{
        .name = "InfoCard",
        .root = .{
            .scoped_id = "card",
            .kind = .panel,
            .style = .{ .width = 240, .padding = 8 },
            .children = &.{
                .{ .scoped_id = "title", .kind = .label, .text_prop = "title" },
                .{ .scoped_id = "slot_host", .kind = .panel, .slot_name = "actions" },
            },
        },
    };

    const host = try ctx.addPanel(null, "card_list", .{ .width = 300, .height = 240 });
    const slot_btn = try ctx.addButton(null, "custom_btn", "Inspect", "inspect", .{ .height = 28 });

    const inst = try ctx.components.instantiate(&ctx.rt.tree, host, &tmpl, .{
        .stable_key = "card_01",
        .props = &.{.{ .name = "title", .value = .{ .string = "System Overview" } }},
        .slots = &.{.{ .name = "actions", .node_idx = slot_btn }},
    });
    const title_id = ctx.components.findInScope(inst.scope.scope_id, "title").?;
    const title_idx = ctx.rt.tree.resolveId(title_id).?;
    try std.testing.expectEqualStrings("System Overview", ctx.rt.tree.nodes.items[title_idx].text);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();

    try std.testing.expect(ctx.components.unmountByKey(&ctx.rt.tree, "card_01"));
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
