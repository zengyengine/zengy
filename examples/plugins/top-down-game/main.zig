//! Small top-down sample reusing gameplay plugins without the RTS framework.

const std = @import("std");
const engine = @import("engine");
const gameplay = @import("gameplay_plugins");

/// Runs the app-owned composition and prints its deterministic scenario result.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{ .fixed_dt = 1.0 });
    defer app.deinit();

    try app.addPlugin(gameplay.AttributesPlugin);
    try app.addPlugin(gameplay.InventoryPlugin);
    try app.addPlugin(gameplay.NavigationPlugin);
    try app.initialize();

    const player = try app.world.spawn();
    try app.world.set(player, gameplay.Attributes, .{ .health = 80, .max_health = 100, .power = 12 });
    try app.world.set(player, gameplay.Inventory, .{});
    try app.world.set(player, gameplay.NavAgent, .{ .goal_x = 3, .goal_y = -1 });

    try gameplay.AttributesPlugin.applyDamage(&app, player, 25);
    const inventory = app.world.get(player, gameplay.Inventory).?;
    if (!gameplay.InventoryPlugin.addItem(inventory, 3, 1)) return error.InventoryFull;
    for (0..4) |_| try app.tickFixed();

    const attributes = app.world.get(player, gameplay.Attributes).?;
    const agent = app.world.get(player, gameplay.NavAgent).?;
    std.debug.print(
        "Top-down sample reused gameplay plugins: health={d}, item={d}, position=({d}, {d})\n",
        .{ attributes.health, inventory.slots[0].item_id, agent.x, agent.y },
    );
}

test "top-down composition reuses attributes, inventory, and navigation independently" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 });
    defer app.deinit();
    try app.addPlugin(gameplay.AttributesPlugin);
    try app.addPlugin(gameplay.InventoryPlugin);
    try app.addPlugin(gameplay.NavigationPlugin);
    try app.initialize();

    const player = try app.world.spawn();
    try app.world.set(player, gameplay.Attributes, .{ .health = 80, .max_health = 100 });
    try app.world.set(player, gameplay.Inventory, .{});
    try app.world.set(player, gameplay.NavAgent, .{ .goal_x = 1, .goal_y = 1 });

    try gameplay.AttributesPlugin.applyDamage(&app, player, 20);
    try std.testing.expect(gameplay.InventoryPlugin.addItem(app.world.get(player, gameplay.Inventory).?, 3, 2));
    try app.tickFixed();
    try app.tickFixed();

    try std.testing.expectEqual(@as(i32, 60), app.world.get(player, gameplay.Attributes).?.health);
    try std.testing.expectEqual(@as(u32, 3), app.world.get(player, gameplay.Inventory).?.slots[0].item_id);
    try std.testing.expectEqual(@as(i32, 1), app.world.get(player, gameplay.NavAgent).?.x);
    try std.testing.expectEqual(@as(i32, 1), app.world.get(player, gameplay.NavAgent).?.y);
}
