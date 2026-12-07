//! Example 45: HTML-like ui_markup frontend parsing into UiTree IR.
const std = @import("std");
const ui_core = @import("ui_core");
const ui_markup = @import("ui_markup");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const markup =
        \\<ui-document>
        \\  <panel id="control_deck" direction="column">
        \\    <label id="heading">Control Deck</label>
        \\    <text-input id="filter_box" text="" />
        \\    <button id="apply_btn" focusable="true" action="deck.apply">Apply</button>
        \\  </panel>
        \\</ui-document>
    ;

    try ui_markup.parseIntoTree(allocator, markup, &ctx.rt.tree);
    try std.testing.expectEqual(@as(usize, 4), ctx.rt.tree.nodeCount());
    try std.testing.expectEqual(ui_core.NodeKind.textbox, ctx.rt.tree.nodes.items[ctx.rt.tree.findById("filter_box").?].kind);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
