//! Headless RTS composition proof built from independently reusable gameplay plugins.

const std = @import("std");
const engine = @import("engine");
const gameplay = @import("gameplay_plugins");

/// State used by an RTS selection workflow.
pub const Selection = struct {
    selected: bool = false,
    group: u8 = 0,
};

/// Plugin defining selection data independently from order and navigation systems.
pub const SelectionPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.rts.selection";

    /// Registers the selection component.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(Selection);
    }
};

/// Deterministic grid offset for a formation member.
pub const FormationSlot = struct {
    index: u8 = 0,

    /// Maps a slot to a simple two-column grid around a leader's grid location.
    pub fn destination(self: FormationSlot, leader_x: i32, leader_y: i32) struct { x: i32, y: i32 } {
        const column: i32 = @intCast(self.index % 2);
        const row: i32 = @intCast(self.index / 2);
        return .{ .x = leader_x + column, .y = leader_y - row };
    }
};

/// Plugin defining reusable formation slot data.
pub const FormationPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.rts.formation";

    /// Registers formation slot data.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(FormationSlot);
    }
};

/// A queued grid move order for one entity.
pub const MoveOrder = struct {
    goal_x: i32 = 0,
    goal_y: i32 = 0,
    pending: bool = false,
};

/// Plugin owning the initial order-resolution system.
pub const OrdersPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.rts.orders";
    /// Navigation component is required to apply movement orders.
    pub const dependencies = .{gameplay.NavigationPlugin};

    /// Registers move orders and their default pre-update resolver.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(MoveOrder);
        try app.addSystem(.{
            .name = "rts.orders.resolve",
            .stage = .pre_update,
            .writes = engine.access.components(.{ MoveOrder, gameplay.NavAgent }),
            .run = resolveOrders,
        });
    }
};

/// Game-level RTS composition replacing the default order resolver before startup.
pub const RtsFoundation = struct {
    /// Stable plugin identity.
    pub const id = "examples.rts.foundation";
    /// Compose gameplay and RTS feature plugins through the engine module graph.
    pub const dependencies = .{ gameplay.GameplayFoundation, SelectionPlugin, FormationPlugin, OrdersPlugin };

    /// Replaces the resolver callback while preserving the system descriptor and scheduler edges.
    pub fn build(app: *engine.App) !void {
        try app.replaceSystemCallback("rts.orders.resolve", resolveRtsOrders);
    }

    /// Queues a target for selected members of a group using stable formation slots.
    pub fn issueGroupMove(
        app: *engine.App,
        group_id: u8,
        target_x: i32,
        target_y: i32,
    ) !usize {
        var query = try app.world.query(.{ .read = .{ Selection, FormationSlot }, .write = .{MoveOrder} });
        defer query.deinit();
        var issued: usize = 0;
        while (query.next()) |row| {
            const selection = row.read(Selection);
            if (!selection.selected or selection.group != group_id) continue;
            const target = row.read(FormationSlot).destination(target_x, target_y);
            row.write(MoveOrder).* = .{ .goal_x = target.x, .goal_y = target.y, .pending = true };
            issued += 1;
        }
        return issued;
    }
};

fn resolveOrders(ctx: *engine.SystemContext) !void {
    try applyOrders(ctx, false);
}

fn resolveRtsOrders(ctx: *engine.SystemContext) !void {
    try applyOrders(ctx, true);
}

fn applyOrders(ctx: *engine.SystemContext, count_as_framework_order: bool) !void {
    var query = try ctx.query(.{ .write = .{ MoveOrder, gameplay.NavAgent } });
    defer query.deinit();
    while (query.next()) |row| {
        const order = row.write(MoveOrder);
        if (!order.pending) continue;
        const agent = row.write(gameplay.NavAgent);
        agent.goal_x = order.goal_x;
        agent.goal_y = order.goal_y;
        order.pending = false;
        if (count_as_framework_order) applied_rts_orders += 1;
    }
}

var applied_rts_orders: u32 = 0;

/// Runs a short selection, grouping, order, and system-replacement scenario.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{ .fixed_dt = 1.0 });
    defer app.deinit();
    try app.addPlugin(RtsFoundation);
    try app.initialize();

    const unit = try app.world.spawn();
    try app.world.set(unit, Selection, .{ .selected = true, .group = 1 });
    try app.world.set(unit, FormationSlot, .{ .index = 0 });
    try app.world.set(unit, gameplay.NavAgent, .{});
    try app.world.set(unit, MoveOrder, .{});
    _ = try RtsFoundation.issueGroupMove(&app, 1, 2, 1);
    applied_rts_orders = 0;
    try app.tick(1.0);
    const agent = app.world.get(unit, gameplay.NavAgent).?;
    std.debug.print("RTS foundation order reached target ({d}, {d}); selected={any}\n", .{
        agent.goal_x,
        agent.goal_y,
        app.world.get(unit, Selection).?.selected,
    });
}

test "RTS foundation composes gameplay plugins and replaces the order system" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 });
    defer app.deinit();
    try app.addPlugin(RtsFoundation);
    try std.testing.expect(app.hasPlugin(gameplay.AttributesPlugin));
    try std.testing.expect(app.hasPlugin(gameplay.InventoryPlugin));
    try std.testing.expect(app.hasPlugin(gameplay.NavigationPlugin));
    try std.testing.expect(app.hasPlugin(OrdersPlugin));
    try std.testing.expect(app.hasPlugin(SelectionPlugin));
    try std.testing.expect(app.hasPlugin(FormationPlugin));
    applied_rts_orders = 0;
    try app.initialize();
    try std.testing.expect(app.scheduler.hasSystem("rts.orders.resolve"));

    const first_unit = try app.world.spawn();
    try app.world.set(first_unit, Selection, .{ .selected = true, .group = 4 });
    try app.world.set(first_unit, FormationSlot, .{ .index = 0 });
    try app.world.set(first_unit, gameplay.NavAgent, .{});
    try app.world.set(first_unit, MoveOrder, .{});
    const second_unit = try app.world.spawn();
    try app.world.set(second_unit, Selection, .{ .selected = true, .group = 4 });
    try app.world.set(second_unit, FormationSlot, .{ .index = 1 });
    try app.world.set(second_unit, gameplay.NavAgent, .{});
    try app.world.set(second_unit, MoveOrder, .{});
    const unrelated_unit = try app.world.spawn();
    try app.world.set(unrelated_unit, Selection, .{ .selected = true, .group = 9 });
    try app.world.set(unrelated_unit, FormationSlot, .{ .index = 0 });
    try app.world.set(unrelated_unit, gameplay.NavAgent, .{});
    try app.world.set(unrelated_unit, MoveOrder, .{});
    try std.testing.expectEqual(@as(usize, 2), try RtsFoundation.issueGroupMove(&app, 4, 1, 2));
    try app.tick(1.0);

    try std.testing.expectEqual(@as(u32, 2), applied_rts_orders);
    try std.testing.expectEqual(@as(i32, 1), app.world.get(first_unit, gameplay.NavAgent).?.goal_x);
    try std.testing.expectEqual(@as(i32, 2), app.world.get(first_unit, gameplay.NavAgent).?.goal_y);
    try std.testing.expectEqual(@as(i32, 2), app.world.get(second_unit, gameplay.NavAgent).?.goal_x);
    try std.testing.expectEqual(@as(i32, 2), app.world.get(second_unit, gameplay.NavAgent).?.goal_y);
    try std.testing.expect(!app.world.get(first_unit, MoveOrder).?.pending);
    try std.testing.expect(!app.world.get(second_unit, MoveOrder).?.pending);
    try std.testing.expect(!app.world.get(unrelated_unit, MoveOrder).?.pending);
    const slot_destination = (FormationSlot{ .index = 2 }).destination(1, 0);
    try std.testing.expectEqual(@as(i32, 1), slot_destination.x);
    try std.testing.expectEqual(@as(i32, -1), slot_destination.y);
}
