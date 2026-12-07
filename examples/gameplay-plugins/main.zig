//! Headless composition sample for reusable gameplay plugins.

const std = @import("std");
const engine = @import("engine");
const gameplay = @import("gameplay_plugins");

const Attributes = gameplay.Attributes;
const AttributesPlugin = gameplay.AttributesPlugin;
const ItemStack = gameplay.ItemStack;
const Inventory = gameplay.Inventory;
const InventoryPlugin = gameplay.InventoryPlugin;
const NavAgent = gameplay.NavAgent;
const NavigationPlugin = gameplay.NavigationPlugin;
const GameplayFoundation = gameplay.GameplayFoundation;

/// Runs a short headless composition example.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();

    try app.addPlugin(GameplayFoundation);
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, NavAgent, .{ .goal_x = 2, .goal_y = 1 });
    try app.tickFixed();
    try app.tickFixed();
    try app.tickFixed();
    const agent = app.world.get(entity, NavAgent).?;
    std.debug.print("Gameplay plugins composed; agent reached ({d}, {d})\n", .{ agent.x, agent.y });
}

test "attributes clamp health and publish only actual changes" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(AttributesPlugin);
    observed_attribute_changes = 0;
    _ = try app.events.subscribe(0, "gameplay.attributes.changed", onAttributeChanged, null);
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, Attributes, .{ .health = 5, .max_health = 5 });

    try AttributesPlugin.applyDamage(&app, entity, 3);
    _ = app.events.drain();
    try std.testing.expectEqual(@as(i32, 2), app.world.get(entity, Attributes).?.health);
    try std.testing.expectEqual(@as(u32, 1), observed_attribute_changes);
    try AttributesPlugin.applyDamage(&app, entity, 20);
    _ = app.events.drain();
    try std.testing.expectEqual(@as(i32, 0), app.world.get(entity, Attributes).?.health);
    try std.testing.expectEqual(@as(u32, 2), observed_attribute_changes);
    try AttributesPlugin.applyDamage(&app, entity, 5);
    _ = app.events.drain();
    try std.testing.expectEqual(@as(u32, 2), observed_attribute_changes);
}

var observed_attribute_changes: u32 = 0;

fn onAttributeChanged(_: ?*anyopaque, event: engine.EventEnvelope) void {
    if (std.mem.eql(u8, event.name, "gameplay.attributes.changed")) observed_attribute_changes += 1;
}

test "inventory stacks and fills slots in stable order" {
    var inventory = Inventory{};
    try std.testing.expect(InventoryPlugin.addItem(&inventory, 7, 2));
    try std.testing.expect(InventoryPlugin.addItem(&inventory, 7, 3));
    try std.testing.expect(InventoryPlugin.addItem(&inventory, 9, 1));
    try std.testing.expectEqual(ItemStack{ .item_id = 7, .count = 5 }, inventory.slots[0]);
    try std.testing.expectEqual(ItemStack{ .item_id = 9, .count = 1 }, inventory.slots[1]);
    try std.testing.expect(!InventoryPlugin.addItem(&inventory, 0, 1));
}

test "navigation plugin advances along an unobstructed Manhattan path" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(NavigationPlugin);
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, NavAgent, .{ .goal_x = 2, .goal_y = 1 });

    try app.tickFixed();
    try std.testing.expectEqual(NavAgent{ .x = 1, .y = 0, .goal_x = 2, .goal_y = 1 }, app.world.get(entity, NavAgent).?.*);
    try app.tickFixed();
    try app.tickFixed();
    try std.testing.expectEqual(NavAgent{ .x = 2, .y = 1, .goal_x = 2, .goal_y = 1 }, app.world.get(entity, NavAgent).?.*);
}
