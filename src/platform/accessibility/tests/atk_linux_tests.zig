//! Linux AT-SPI bridge: publish a button and a slider, then receive actions back.

const std = @import("std");
const testing = std.testing;
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const a11y = @import("a11y_linux");

test "AT-SPI client activates a button and sets a slider through the OS bridge" {
    a11y.start() catch return error.SkipZigTest;
    defer a11y.stop();

    var rt = ui_core.runtime.UiRuntime.init(testing.allocator);
    defer rt.deinit();
    var mgr = ui_widgets.WidgetManager.init(testing.allocator);
    defer mgr.deinit();

    const button = try rt.tree.createNode(null, .{
        .id = "play",
        .kind = .button,
        .text = "Play",
        .focusable = true,
        .style = .{ .width = 80, .height = 24 },
    });
    _ = try mgr.attach(rt.tree.idOf(button).?, "play", .{ .button = .{} });

    const slider = try rt.tree.createNode(null, .{
        .id = "vol",
        .kind = .custom,
        .text = "Volume",
        .focusable = true,
        .style = .{ .width = 120, .height = 24 },
    });
    rt.tree.nodes.items[slider].role = .slider;
    const slider_id = rt.tree.idOf(slider).?;
    _ = try mgr.attach(slider_id, "volume", .{ .slider = .{ .value = 0, .range = .{ .min = 0, .max = 100 } } });

    var snapshot: std.ArrayList(ui_core.accessibility.SemanticNode) = .empty;
    defer snapshot.deinit(testing.allocator);
    try ui_core.accessibility.buildSemanticSnapshot(testing.allocator, &rt.tree, &snapshot);

    var published: [8]a11y.PublishedNode = undefined;
    var count: usize = 0;
    for (snapshot.items) |node| {
        if (count >= published.len) break;
        published[count] = .{
            .index = node.id.index,
            .generation = node.id.generation,
            .role = @intFromEnum(node.role),
            .disabled = node.disabled,
            .focused = node.focused,
            .name = node.label,
            .value = if (node.role == .slider) mgr.findByNode(node.id).?.behavior.slider.value else 0,
            .has_value = node.role == .slider,
        };
        count += 1;
    }
    a11y.publish(published[0..count]);

    try a11y.clientActivate("Play");
    var activated = false;
    var spins: usize = 0;
    while (spins < 20) : (spins += 1) {
        if (a11y.poll()) |action| {
            try testing.expectEqual(@as(i32, 1), action.kind);
            const id = ui_core.UiNodeId{ .index = action.index, .generation = action.generation };
            try ui_core.accessibility.applyAssistiveAction(&rt.tree, id, .activate, "");
            activated = true;
            break;
        }
        a11y.pump();
    }
    try testing.expect(activated);
    try testing.expect(rt.tree.nodes.items[button].focused);

    try a11y.clientSetValue("Volume", 40);
    var adjusted = false;
    spins = 0;
    while (spins < 20) : (spins += 1) {
        if (a11y.poll()) |action| {
            try testing.expectEqual(@as(i32, 2), action.kind);
            const id = ui_core.UiNodeId{ .index = action.index, .generation = action.generation };
            var buf: [32]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{d}", .{action.value});
            try mgr.applyAssistiveSlider(&rt.tree, id, text);
            adjusted = true;
            break;
        }
        a11y.pump();
    }
    try testing.expect(adjusted);
    try testing.expectApproxEqAbs(@as(f64, 40), mgr.findByNode(slider_id).?.behavior.slider.value, 0.001);
}
