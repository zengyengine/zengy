//! Example 44: Transactional declarative markup hot-reload preserving live UI state.
const std = @import("std");
const ui_core = @import("ui_core");
const ui_markup = @import("ui_markup");
const harness = @import("../common/ui_example_harness.zig");

fn transactionalReload(
    allocator: std.mem.Allocator,
    tree: *ui_core.UiTree,
    new_markup: []const u8,
) !void {
    // Stage and validate the new document in a fresh tree before touching the live tree.
    var staged = ui_core.UiTree.init(allocator);
    defer staged.deinit();
    try ui_markup.parseIntoTree(allocator, new_markup, &staged);

    // Snapshot transient UI state (scroll offsets and counter text) from the live tree.
    var saved_scroll_y: f32 = 0.0;
    if (tree.findById("feed_scroll")) |si| {
        saved_scroll_y = tree.nodes.items[si].scroll_y;
    }
    var counter_buf: [64]u8 = undefined;
    var saved_counter: ?[]const u8 = null;
    if (tree.findById("counter_lbl")) |ci| {
        const txt = tree.nodes.items[ci].text;
        if (txt.len <= counter_buf.len) {
            @memcpy(counter_buf[0..txt.len], txt);
            saved_counter = counter_buf[0..txt.len];
        }
    }

    // Swap live tree contents once staging succeeded, then restore preserved state.
    tree.clear();
    try ui_markup.parseIntoTree(allocator, new_markup, tree);
    if (tree.findById("feed_scroll")) |si| {
        tree.nodes.items[si].scroll_y = saved_scroll_y;
    }
    if (saved_counter) |txt| {
        if (tree.findById("counter_lbl")) |ci| {
            try tree.setText(ci, txt);
        }
    }
}

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const doc_v1 =
        \\<ui-document>
        \\  <panel id="hud_root">
        \\    <label id="title">Version 1</label>
        \\    <label id="counter_lbl">Clicks: 7</label>
        \\    <panel id="feed_scroll"></panel>
        \\  </panel>
        \\</ui-document>
    ;
    try ui_markup.parseIntoTree(allocator, doc_v1, &ctx.rt.tree);
    ctx.rt.tree.nodes.items[ctx.rt.tree.findById("feed_scroll").?].scroll_y = 142.0;

    // Invalid markup must fail during staging without clearing the live v1 tree.
    const broken_doc = "<ui-document><panel id=\"hud_root\"><unclosed></ui-document>";
    try std.testing.expectError(error.MismatchedClosingTag, transactionalReload(allocator, &ctx.rt.tree, broken_doc));
    try std.testing.expectEqualStrings("Version 1", ctx.rt.tree.nodes.items[ctx.rt.tree.findById("title").?].text);
    try std.testing.expectApproxEqAbs(@as(f32, 142.0), ctx.rt.tree.nodes.items[ctx.rt.tree.findById("feed_scroll").?].scroll_y, 1e-5);

    // Valid v2 markup commits cleanly and preserves counter + scroll state.
    const doc_v2 =
        \\<ui-document>
        \\  <panel id="hud_root">
        \\    <label id="title">Version 2</label>
        \\    <label id="counter_lbl">Clicks: 0</label>
        \\    <panel id="feed_scroll"></panel>
        \\    <button id="refresh" action="ui.refresh">Refresh</button>
        \\  </panel>
        \\</ui-document>
    ;
    try transactionalReload(allocator, &ctx.rt.tree, doc_v2);
    try std.testing.expectEqualStrings("Version 2", ctx.rt.tree.nodes.items[ctx.rt.tree.findById("title").?].text);
    try std.testing.expectEqualStrings("Clicks: 7", ctx.rt.tree.nodes.items[ctx.rt.tree.findById("counter_lbl").?].text);
    try std.testing.expectApproxEqAbs(@as(f32, 142.0), ctx.rt.tree.nodes.items[ctx.rt.tree.findById("feed_scroll").?].scroll_y, 1e-5);
    try std.testing.expect(ctx.rt.tree.findById("refresh") != null);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
