const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const world_mod = engine.world;

const HookObservation = struct {
    kind: world_mod.ComponentHookKind,
    value: u32,
};

var hook_observations: [16]HookObservation = undefined;
var hook_observation_count: usize = 0;

const HookedComponent = struct {
    value: u32 = 0,

    fn record(ctx: *world_mod.ComponentHookContext) void {
        const value: *const HookedComponent = @ptrCast(@alignCast(ctx.value.ptr));
        hook_observations[hook_observation_count] = .{ .kind = ctx.kind, .value = value.value };
        hook_observation_count += 1;
    }

    pub fn onAdd(ctx: *world_mod.ComponentHookContext) void {
        record(ctx);
    }

    pub fn onInsert(ctx: *world_mod.ComponentHookContext) void {
        record(ctx);
    }

    pub fn onReplace(ctx: *world_mod.ComponentHookContext) void {
        record(ctx);
    }

    pub fn onRemove(ctx: *world_mod.ComponentHookContext) void {
        record(ctx);
    }

    pub fn onDespawn(ctx: *world_mod.ComponentHookContext) void {
        record(ctx);
    }
};

test "component hooks report ordered lifecycle events and the expected value" {
    hook_observation_count = 0;
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();

    try world.set(entity, HookedComponent, .{ .value = 1 });
    try world.set(entity, HookedComponent, .{ .value = 2 });
    try testing.expect(try world.remove(entity, HookedComponent));
    try world.set(entity, HookedComponent, .{ .value = 3 });
    try testing.expect(try world.despawn(entity));

    const expected = [_]HookObservation{
        .{ .kind = .add, .value = 1 },
        .{ .kind = .insert, .value = 1 },
        .{ .kind = .replace, .value = 1 },
        .{ .kind = .insert, .value = 2 },
        .{ .kind = .remove, .value = 2 },
        .{ .kind = .add, .value = 3 },
        .{ .kind = .insert, .value = 3 },
        .{ .kind = .remove, .value = 3 },
        .{ .kind = .despawn, .value = 3 },
    };
    try testing.expectEqual(expected.len, hook_observation_count);
    for (expected, 0..) |event, i| {
        try testing.expectEqual(event.kind, hook_observations[i].kind);
        try testing.expectEqual(event.value, hook_observations[i].value);
    }
}

test "world destruction runs removal and despawn hooks for live components" {
    hook_observation_count = 0;
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    const entity = try world.spawn();
    try world.set(entity, HookedComponent, .{ .value = 44 });
    world.deinit();

    try testing.expectEqual(@as(usize, 4), hook_observation_count);
    try testing.expectEqual(world_mod.ComponentHookKind.remove, hook_observations[2].kind);
    try testing.expectEqual(world_mod.ComponentHookKind.despawn, hook_observations[3].kind);
    try testing.expectEqual(@as(u32, 44), hook_observations[3].value);
}

test "raw component registration composes with typed hooks and command-buffer sets" {
    hook_observation_count = 0;
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const tid = try world.registerComponentDesc(.{
        .name = @typeName(HookedComponent),
        .size = @sizeOf(HookedComponent),
        .alignment = @alignOf(HookedComponent),
        .schema_version = 1,
    });
    try testing.expectEqual(tid, try world.registerComponent(HookedComponent));

    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    const entity = try world.spawn();
    try commands.set(entity, HookedComponent, .{ .value = 13 });
    try commands.apply(&world, &events);

    try testing.expectEqual(@as(usize, 2), hook_observation_count);
    try testing.expectEqual(world_mod.ComponentHookKind.add, hook_observations[0].kind);
    try testing.expectEqual(world_mod.ComponentHookKind.insert, hook_observations[1].kind);
    try testing.expectEqual(@as(u32, 13), world.getConst(entity, HookedComponent).?.value);
}

test "first deferred component registration installs its typed lifecycle hooks" {
    hook_observation_count = 0;
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    const entity = try world.spawn();
    try commands.set(entity, HookedComponent, .{ .value = 13 });
    try commands.apply(&world, &events);

    try testing.expectEqual(@as(usize, 2), hook_observation_count);
    try testing.expectEqual(world_mod.ComponentHookKind.add, hook_observations[0].kind);
    try testing.expectEqual(world_mod.ComponentHookKind.insert, hook_observations[1].kind);
    try testing.expectEqual(@as(u32, 13), world.getConst(entity, HookedComponent).?.value);
}

const RequiredStats = struct { toughness: u32 = 7 };
const RequiredLabel = struct { label: u32 = 11 };
const NestedRequirement = struct {
    pub const required_components = .{RequiredLabel};
};
const EquippedItem = struct {
    charge: u32 = 3,
    pub const required_components = .{ RequiredStats, NestedRequirement };
};

test "required components insert recursively and preserve preexisting values" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try world.set(entity, RequiredStats, .{ .toughness = 91 });

    try world.set(entity, EquippedItem, .{ .charge = 42 });
    try testing.expectEqual(@as(u32, 91), world.getConst(entity, RequiredStats).?.toughness);
    try testing.expectEqual(@as(u32, 11), world.getConst(entity, RequiredLabel).?.label);
    try testing.expectEqual(@as(u32, 42), world.getConst(entity, EquippedItem).?.charge);

    const Bundle = struct {
        item: EquippedItem,
        stats: RequiredStats,
        label: RequiredLabel,
    };
    try world.setBundle(entity, Bundle{
        .item = .{ .charge = 9 },
        .stats = .{ .toughness = 8 },
        .label = .{ .label = 6 },
    });
    try testing.expectEqual(@as(u32, 8), world.getConst(entity, RequiredStats).?.toughness);
    try testing.expectEqual(@as(u32, 6), world.getConst(entity, RequiredLabel).?.label);
    try testing.expectEqual(@as(u32, 9), world.getConst(entity, EquippedItem).?.charge);
}

test "deferred typed sets apply transitive required components without overwriting existing values" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 8, .drop_newest);
    defer events.deinit();
    var commands = engine.CommandBuffer.init(testing.allocator);
    defer commands.deinit();
    const entity = try world.spawn();
    try world.set(entity, RequiredStats, .{ .toughness = 91 });
    try commands.set(entity, EquippedItem, .{ .charge = 12 });
    try commands.apply(&world, &events);

    try testing.expectEqual(@as(u32, 91), world.getConst(entity, RequiredStats).?.toughness);
    try testing.expectEqual(@as(u32, 11), world.getConst(entity, RequiredLabel).?.label);
    try testing.expectEqual(@as(u32, 12), world.getConst(entity, EquippedItem).?.charge);
}

test "raw writes to registered typed components preserve defaults and requirements" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try world.set(entity, RequiredStats, .{ .toughness = 73 });
    const item = EquippedItem{ .charge = 28 };
    const type_id = try world.registerComponent(EquippedItem);
    try world.setRaw(entity, type_id, std.mem.asBytes(&item));
    try testing.expectEqual(@as(u32, 73), world.getConst(entity, RequiredStats).?.toughness);
    try testing.expectEqual(@as(u32, 11), world.getConst(entity, RequiredLabel).?.label);
    try testing.expectEqual(@as(u32, 28), world.getConst(entity, EquippedItem).?.charge);
}

const CycleA = struct {
    pub const required_components = .{CycleB};
};
const CycleB = struct {
    pub const required_components = .{CycleA};
};

test "required-component cycles are rejected without adding components" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const entity = try world.spawn();
    try testing.expectError(error.RequiredComponentCycle, world.set(entity, CycleA, .{}));
    try testing.expect(!world.has(entity, CycleA));
    try testing.expect(!world.has(entity, CycleB));
}

test "required-component allocation failure leaves the entity unchanged" {
    var saw_oom = false;
    var saw_success = false;
    for (0..48) |offset| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
        defer world.deinit();
        const entity = try world.spawn();
        failing.fail_index = failing.alloc_index + offset;

        world.set(entity, EquippedItem, .{ .charge = 5 }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            try testing.expect(!world.has(entity, EquippedItem));
            try testing.expect(!world.has(entity, RequiredStats));
            try testing.expect(!world.has(entity, RequiredLabel));
            continue;
        };
        saw_success = true;
        try testing.expect(world.has(entity, EquippedItem));
        break;
    }
    try testing.expect(saw_oom);
    try testing.expect(saw_success);
}

const BatchPosition = struct { x: i32 = 0 };
const BatchName = struct { value: u8 = 0 };
const BatchBundle = struct { position: BatchPosition, name: BatchName };

test "bundle spawn and batch spawn return caller-owned handles with stored values" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();

    const single = try world.spawnBundle(.{
        .position = BatchPosition{ .x = 17 },
        .name = BatchName{ .value = 4 },
    });
    try testing.expectEqual(@as(i32, 17), world.getConst(single, BatchPosition).?.x);

    const bundles = [_]BatchBundle{
        .{ .position = .{ .x = 21 }, .name = .{ .value = 5 } },
        .{ .position = .{ .x = 22 }, .name = .{ .value = 6 } },
    };
    const entities = try world.spawnBatch(BatchBundle, &bundles);
    defer world.allocator.free(entities);
    try testing.expectEqual(@as(usize, 2), entities.len);
    try testing.expectEqual(@as(i32, 21), world.getConst(entities[0], BatchPosition).?.x);
    try testing.expectEqual(@as(i32, 22), world.getConst(entities[1], BatchPosition).?.x);
    try testing.expectEqual(@as(u8, 5), world.getConst(entities[0], BatchName).?.value);
    try testing.expectEqual(@as(u8, 6), world.getConst(entities[1], BatchName).?.value);
}

test "batch spawn allocation failure rolls back all entities" {
    const bundles = [_]BatchBundle{
        .{ .position = .{ .x = 1 }, .name = .{ .value = 1 } },
        .{ .position = .{ .x = 2 }, .name = .{ .value = 2 } },
    };
    var saw_oom = false;
    var saw_success = false;
    for (0..64) |offset| {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
        var world = engine.World.init(failing.allocator(), .{ .index = 0, .generation = 1 });
        defer world.deinit();
        failing.fail_index = failing.alloc_index + offset;

        const entities = world.spawnBatch(BatchBundle, &bundles) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            try testing.expectEqual(@as(usize, 0), world.entity_count);
            continue;
        };
        saw_success = true;
        try testing.expectEqual(@as(usize, 2), world.entity_count);
        world.allocator.free(entities);
        break;
    }
    try testing.expect(saw_oom);
    try testing.expect(saw_success);
}
