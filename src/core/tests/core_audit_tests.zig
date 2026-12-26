//! Regression tests of the 0.5 core audit: removal history, parallel batch width, scheduler mutation during a run,
//! relation unload in transactional sub-apps, `parIter` inside a pool task, and the paths that must stay linear.
const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

const World = engine.World;
const EntityHandle = engine.EntityHandle;
const CommandBuffer = engine.commands.CommandBuffer;

const Tracked = struct { value: u32 = 0 };
const Extra = struct { value: u32 = 7 };
const Needy = struct {
    value: u32 = 0,
    pub const required_components = .{Extra};
};
const Link = struct {
    pub const relationship = .{};
};
const PluginLink = struct {
    pub const relationship = .{};
};

fn testWorld() World {
    return World.init(testing.allocator, .{ .index = 1, .generation = 1 });
}

fn noop(_: *engine.SystemContext) !void {}

// ---- removal history -----------------------------------------------------------------------------------------------

const churn_per_frame = 600;

/// Removes `churn_per_frame` tracked components per frame.
fn churnSystem(ctx: *engine.SystemContext) !void {
    {
        var query = try ctx.query(.{ .read = .{Tracked} });
        defer query.deinit();
        while (query.next()) |row| try ctx.commands.despawn(row.entity);
    }
    for (0..churn_per_frame) |_| try ctx.commands.set(try ctx.commands.spawn(), Tracked, .{});
}

var removals_seen: usize = 0;
fn countRemovals(ctx: *engine.SystemContext) !void {
    removals_seen = 0;
    var it = ctx.removedSince(Tracked);
    while (it.next()) |_| removals_seen += 1;
}

fn removalLogLength(world: *World) usize {
    return world.pools.get(World.comptimeTypeId(Tracked)).?.removed_log.items.len;
}

test "a manual schedule that is not run does not keep the removal history growing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(Tracked);
    try app.addSystem(.{ .name = "audit.churn", .run = churnSystem });
    const tool = try app.registerSchedule(.{ .name = "audit.tool", .execution = .manual });
    try app.addSystemToSchedule(tool, .{ .name = "audit.count", .run = countRemovals });

    // Never run: nothing waits for the records, so only the last frame's stay.
    for (0..20) |_| try app.tick(1.0 / 60.0);
    try testing.expect(removalLogLength(&app.world) <= 2 * churn_per_frame);

    // Run once: the schedule then sees every removal between its runs.
    try app.runSchedule(tool, .{});
    for (0..10) |_| try app.tick(1.0 / 60.0);
    try app.runSchedule(tool, .{});
    try testing.expectEqual(@as(usize, 10 * churn_per_frame), removals_seen);

    // Idle for long: the history stops at the limit and holds the latest removals.
    const limit = engine.scheduler.Scheduler.manual_removed_record_limit;
    for (0..60) |_| {
        try app.tick(1.0 / 60.0);
        try testing.expect(removalLogLength(&app.world) <= limit + 2 * churn_per_frame);
    }
    try app.runSchedule(tool, .{});
    try testing.expect(removals_seen >= limit / 2 and removals_seen <= limit + 2 * churn_per_frame);
}

test "pruneRemovedKeeping keeps required records and bounds the held ones" {
    var world = testWorld();
    defer world.deinit();
    try world.enableChangeTracking(Tracked);
    for (0..10) |_| {
        const entity = try world.spawn();
        try world.set(entity, Tracked, .{});
        world.advanceTick();
        _ = try world.despawn(entity);
    }
    const last = world.tick;
    // Two records are required and eight are held, which fits the limit.
    world.pruneRemovedKeeping(last - 2, 0, 8);
    try testing.expectEqual(@as(usize, 10), removalLogLength(&world));
    // Over the limit: half of it stays next to the required ones.
    world.pruneRemovedKeeping(last - 2, 0, 4);
    try testing.expectEqual(@as(usize, 4), removalLogLength(&world));
    var newest = world.removedSinceFrom(Tracked, last - 1);
    try testing.expect(newest.next() != null);
    try testing.expect(newest.next() == null);
    world.pruneRemoved(last);
    try testing.expectEqual(@as(usize, 0), removalLogLength(&world));
}

// ---- scheduler -----------------------------------------------------------------------------------------------------

var parallel_calls: std.atomic.Value(u32) = .init(0);
fn countCall(ctx: *engine.SystemContext) !void {
    _ = parallel_calls.fetchAdd(1, .monotonic);
    try ctx.events.post(.{ .name = "audit.call", .payload = "" });
}

test "a parallel batch over the event budget is split instead of running serially" {
    // Capacity 4096 leaves room for a few systems at once with the default budget, so ten systems need several groups.
    inline for (.{ .{ 40, 1024 }, .{ 10, 4096 } }) |case| {
        const system_count, const capacity = case;
        var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
        defer threaded.deinit();
        var app = engine.App.init(testing.allocator, .{ .event_queue_capacity = capacity });
        defer app.deinit();
        var name: [32]u8 = undefined;
        for (0..system_count) |i| {
            try app.addSystem(.{ .name = try std.fmt.bufPrint(&name, "audit.par{d}", .{i}), .run = countCall, .thread_affinity = .any });
        }
        app.scheduler.setParallel(threaded.io());
        parallel_calls.store(0, .monotonic);
        try app.tick(1.0 / 60.0);
        try testing.expectEqual(@as(u32, system_count), parallel_calls.load(.monotonic));
        try testing.expectEqual(@as(u64, system_count), app.events.total_posted);
        try testing.expect(app.scheduler.stats.parallel_runs >= 2);
        // Groups are even, so no system is left to run alone.
        try testing.expectEqual(@as(u64, 0), app.scheduler.stats.serial_systems);
    }
}

var running_scheduler: ?*engine.scheduler.Scheduler = null;
fn mutateScheduler(_: *engine.SystemContext) !void {
    const scheduler = running_scheduler.?;
    const late: engine.scheduler.SystemDescriptor = .{ .name = "audit.late", .run = noop };
    try testing.expectError(error.ScheduleMutationDuringRun, scheduler.addSystem(late));
    try testing.expectError(error.ScheduleMutationDuringRun, scheduler.replaceSystem(.{ .name = "audit.mutate", .run = noop }));
    try testing.expectError(error.ScheduleMutationDuringRun, scheduler.replaceSystemCallback("audit.mutate", noop));
    try testing.expect(!scheduler.removeSystem("audit.mutate"));
    try testing.expectEqual(@as(usize, 0), scheduler.removeSystemsByOwner(9));
}

test "the scheduler refuses to change its system lists while a schedule runs" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    running_scheduler = &app.scheduler;
    defer running_scheduler = null;
    try app.addSystem(.{ .name = "audit.mutate", .run = mutateScheduler });
    try app.scheduler.addSystem(.{ .name = "audit.owned", .owner_id = 9, .run = noop, .after = &.{"audit.mutate"} });
    for (0..2) |_| try app.tick(1.0 / 60.0);
    try testing.expect(app.scheduler.hasSystem("audit.mutate"));
    try testing.expect(app.scheduler.hasSystem("audit.owned"));
    // Between runs the same calls work.
    try testing.expectEqual(@as(usize, 1), app.scheduler.removeSystemsByOwner(9));
    try testing.expect(app.scheduler.removeSystem("audit.mutate"));
}

// ---- transactional sub-app -----------------------------------------------------------------------------------------

var child_fails = false;
var child_source: EntityHandle = undefined;
var child_target: EntityHandle = undefined;
fn connectThenMaybeFail(ctx: *engine.SystemContext) !void {
    _ = try ctx.world.relations.connect(Link, child_source, child_target);
    if (child_fails) return error.AuditProbe;
}

test "a transactional sub-app keeps ticking after a relation of its world is unloaded" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "audit.child", .run_mode = .manual, .transactional = true });
    const child = app.subApp(id).?;
    try child.world.relations.register(Link, &child.world);
    try child.world.relations.registerOwned(PluginLink, &child.world, 7);
    try child.addSystem(.{ .name = "audit.connect", .run = connectThenMaybeFail });
    child_source = try child.world.spawn();
    child_target = try child.world.spawn();
    _ = try child.world.relations.connect(PluginLink, child_source, child_target);

    child_fails = true;
    defer child_fails = false;
    try testing.expectError(error.AuditProbe, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectEqual(@as(usize, 1), try child.world.relations.unloadOwner(7));

    // The next capture has one relation less; the failing tick must still take back the edge it added.
    try testing.expectError(error.AuditProbe, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectEqual(@as(usize, 0), try child.world.relations.count(Link));
    child_fails = false;
    try app.tickSubApp(id, 1.0 / 60.0);
    try testing.expectEqual(@as(usize, 1), try child.world.relations.count(Link));
}

// ---- parIter -------------------------------------------------------------------------------------------------------

const TrackedQuery = engine.world.Query(.{ .write = .{Tracked} });
const NestedIteration = struct {
    world: *World,
    pool: *engine.tasks.TaskPool,
    result: ?anyerror = null,
    cancel_after: ?u32 = null,
    handle: ?engine.tasks.TaskHandle(void) = null,
    rows: u32 = 0,

    fn visit(self: *NestedIteration, row: TrackedQuery.Row) anyerror!void {
        row.write(Tracked).value += 1;
        self.rows += 1;
        if (self.cancel_after) |limit| {
            if (self.rows == limit) _ = self.handle.?.cancel();
        }
    }

    fn run(self: *NestedIteration, _: engine.tasks.CancellationToken, _: std.Io) anyerror!void {
        var query = try self.world.query(.{ .write = .{Tracked} });
        defer query.deinit();
        query.parIter(self.pool, testing.allocator, 4, self, visit) catch |err| {
            self.result = err;
        };
    }
};

test "parIter inside a task of its pool visits every row and leaves no task behind" {
    var world = testWorld();
    defer world.deinit();
    for (0..50) |_| try world.set(try world.spawn(), Tracked, .{});
    for ([_]usize{ 0, 2 }) |workers| {
        var pool = try engine.tasks.TaskPool.init(testing.allocator, testing.io, .{ .worker_count = workers });
        defer pool.deinit();
        try pool.startWorkers();
        for (0..3) |_| {
            var nested = NestedIteration{ .world = &world, .pool = &pool };
            var handle = try pool.submit(void, &nested, NestedIteration.run, .{}, null);
            try handle.wait();
            try handle.deinit();
            try testing.expectEqual(@as(?anyerror, null), nested.result);
            try testing.expectEqual(@as(u32, 50), nested.rows);
            try testing.expectEqual(@as(usize, 0), pool.all_tasks.items.len);
        }
    }
    var query = try world.query(.{ .read = .{Tracked} });
    defer query.deinit();
    while (query.next()) |row| try testing.expectEqual(@as(u32, 6), row.read(Tracked).value);
}

test "parIter inside a task stops when that task is cancelled" {
    var world = testWorld();
    defer world.deinit();
    for (0..50) |_| try world.set(try world.spawn(), Tracked, .{});
    var pool = try engine.tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var nested = NestedIteration{ .world = &world, .pool = &pool, .cancel_after = 10 };
    nested.handle = try pool.submit(void, &nested, NestedIteration.run, .{}, null);
    _ = try pool.runOne();
    try testing.expectEqual(@as(?anyerror, error.Canceled), nested.result);
    try testing.expectEqual(@as(u32, 10), nested.rows);
    try nested.handle.?.deinit();
}

// ---- command buffers -----------------------------------------------------------------------------------------------

test "a failed append leaves the target command buffer usable" {
    const Big = struct { bytes: [8192]u8 = @splat(1) };
    var source = CommandBuffer.init(testing.allocator);
    defer source.deinit();
    for (0..40) |_| _ = try source.spawn();
    try source.set(try source.spawn(), Big, .{});

    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        // Growing in place is not an allocation and depends on the platform, so it is ruled out.
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .resize_fail_index = 0 });
        var target = CommandBuffer.init(failing.allocator());
        defer target.deinit();
        _ = try target.spawn();
        failing.fail_index = failing.alloc_index + fail_index;
        const failed = if (target.append(&source)) |_| false else |err| blk: {
            try testing.expectEqual(error.OutOfMemory, err);
            break :blk true;
        };
        failing.fail_index = std.math.maxInt(usize);
        var world = testWorld();
        defer world.deinit();
        var events = engine.EventBus.init(testing.allocator, 4, .drop_newest);
        defer events.deinit();
        try target.apply(&world, &events);
        try testing.expectEqual(@as(usize, if (failed) 1 else 42), world.entity_count);
        if (!failed) break;
    }
    try testing.expect(fail_index >= 2);
}

fn valueBuffer(value: u32) !CommandBuffer {
    var result = CommandBuffer.init(testing.allocator);
    errdefer result.deinit();
    try result.set(try result.spawn(), Tracked, .{ .value = value });
    return result;
}

test "delayed commands apply in order, keep later entries and count only waiting ones" {
    var world = testWorld();
    defer world.deinit();
    var events = engine.EventBus.init(testing.allocator, 4, .drop_newest);
    defer events.deinit();
    var delayed = engine.commands.DelayedCommands.init(testing.allocator);
    defer delayed.deinit();
    // Entry `i` applies on call `1 + i % 3`.
    for (0..30) |i| try delayed.schedule(@intCast(1 + i % 3), try valueBuffer(@intCast(i)));
    var expected: std.ArrayList(u32) = .empty;
    defer expected.deinit(testing.allocator);
    for (0..3) |frame| {
        try testing.expectEqual(30 - 10 * frame, delayed.pendingCount());
        try delayed.advance(&world, &events);
        for (0..30) |i| if (i % 3 == frame) try expected.append(testing.allocator, @intCast(i));
        // Entities are created in apply order, so slot order is apply order.
        try testing.expectEqual(expected.items.len, world.entity_count);
        for (expected.items, 0..) |value, slot| {
            const entity = EntityHandle{ .index = @intCast(slot), .generation = world.generations.items[slot] };
            try testing.expectEqual(value, world.getConst(entity, Tracked).?.value);
        }
    }
    try testing.expectEqual(@as(usize, 0), delayed.pendingCount());
    try testing.expectEqual(@as(usize, 0), delayed.entries.items.len);
}

const Reentrant = struct {
    value: u32 = 0,

    var delayed: *engine.commands.DelayedCommands = undefined;
    var events: *engine.EventBus = undefined;
    var other_world: *World = undefined;
    var added: u32 = 0;

    pub fn onAdd(ctx: *engine.world.ComponentHookContext) void {
        added += 1;
        const value: *const Reentrant = @ptrCast(@alignCast(ctx.value.ptr));
        if (value.value != 1) return;
        // Grows the list that the outer `advance` is walking, then walks it again for another world.
        for (0..32) |_| delayed.schedule(2, CommandBuffer.init(testing.allocator)) catch unreachable;
        delayed.advance(other_world, events) catch unreachable;
    }
};

test "a hook can schedule and advance delayed commands during an apply" {
    var world = testWorld();
    defer world.deinit();
    var other_world = World.init(testing.allocator, .{ .index = 2, .generation = 1 });
    defer other_world.deinit();
    Reentrant.other_world = &other_world;
    var events = engine.EventBus.init(testing.allocator, 4, .drop_newest);
    defer events.deinit();
    var delayed = engine.commands.DelayedCommands.init(testing.allocator);
    defer delayed.deinit();
    // The bus of the running apply is busy with that batch.
    var other_events = engine.EventBus.init(testing.allocator, 4, .drop_newest);
    defer other_events.deinit();
    Reentrant.delayed = &delayed;
    Reentrant.events = &other_events;
    Reentrant.added = 0;
    for ([_]u32{ 1, 2, 3 }) |value| {
        var buffer = CommandBuffer.init(testing.allocator);
        try buffer.set(try buffer.spawn(), Reentrant, .{ .value = value });
        try delayed.schedule(1, buffer);
    }
    try delayed.advance(&world, &events);
    try testing.expectEqual(@as(u32, 3), Reentrant.added);
    try testing.expectEqual(@as(usize, 1), world.entity_count);
    try testing.expectEqual(@as(usize, 2), other_world.entity_count);
    try testing.expectEqual(@as(usize, 0), delayed.pendingCount());
    try testing.expectEqual(@as(usize, 0), delayed.entries.items.len);
}

// ---- pending entity references -------------------------------------------------------------------------------------

test "forgetting pending references matches a plain list under random despawns and appends" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var world = testWorld();
    defer world.deinit();
    const Reference = World.PendingEntityReference;
    var model: std.ArrayList(Reference) = .empty;
    defer model.deinit(testing.allocator);
    var owners: std.ArrayList(EntityHandle) = .empty;
    defer owners.deinit(testing.allocator);
    for (0..200) |_| try owners.append(testing.allocator, try world.spawn());

    const type_id = World.comptimeTypeId(Tracked);
    for (0..3000) |step| {
        if (owners.items.len > 0 and random.uintLessThan(u8, 8) == 0) {
            const owner = owners.swapRemove(random.uintLessThan(usize, owners.items.len));
            const guid = world.getGuid(owner).?;
            _ = try world.despawn(owner);
            var kept: usize = 0;
            for (model.items) |reference| {
                if (reference.owner_guid == guid) continue;
                model.items[kept] = reference;
                kept += 1;
            }
            model.shrinkRetainingCapacity(kept);
            try owners.append(testing.allocator, try world.spawn());
        } else {
            const reference = Reference{
                .owner_guid = world.getGuid(owners.items[random.uintLessThan(usize, owners.items.len)]).?,
                .target_guid = (@as(u128, 1) << 100) + step,
                .component_type_id = type_id,
                .field_offset = random.uintLessThan(usize, 4),
            };
            try world.appendPendingEntityReferences(&.{reference});
            try model.append(testing.allocator, reference);
        }
        try testing.expectEqual(model.items.len, world.pendingEntityReferenceCount());
        if (step % 100 != 0) continue;
        var index: usize = 0;
        for (world.pending_entity_references.items) |reference| {
            if (reference.owner_guid == 0) continue;
            try testing.expectEqual(model.items[index], reference);
            index += 1;
        }
        for (model.items) |reference| {
            const first = for (model.items) |candidate| {
                if (candidate.owner_guid == reference.owner_guid and candidate.field_offset == reference.field_offset) break candidate;
            } else unreachable;
            try testing.expectEqual(first.target_guid, world.pendingEntityReference(reference.owner_guid, type_id, reference.field_offset).?);
        }
    }
    const mark = world.pending_entity_references.items.len;
    const live = world.pendingEntityReferenceCount();
    const extra = Reference{ .owner_guid = 1 << 101, .target_guid = 1, .component_type_id = type_id, .field_offset = 0 };
    try world.appendPendingEntityReferences(&.{ extra, extra });
    world.rollbackPendingEntityReferences(mark);
    try testing.expectEqual(live, world.pendingEntityReferenceCount());
    try testing.expectEqual(@as(?u128, null), world.pendingEntityReference(1 << 101, type_id, 0));
}

// ---- observers -----------------------------------------------------------------------------------------------------

var observed: std.ArrayList(usize) = .empty;
fn recordObserver(ctx: *engine.observers.ObserverContext, _: *const Tracked) !void {
    try observed.append(testing.allocator, @intFromPtr(ctx.user_data));
}

test "removing observers in any order keeps the dispatch order of the others" {
    defer {
        observed.deinit(testing.allocator);
        observed = .empty;
    }
    var prng = std.Random.DefaultPrng.init(0xab5);
    const random = prng.random();
    var registry = engine.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    const Entry = struct { id: engine.observers.ObserverId, owner: u64, tag: usize };
    var model: std.ArrayList(Entry) = .empty;
    defer model.deinit(testing.allocator);
    for (0..400) |step| {
        if (model.items.len > 0 and random.uintLessThan(u8, 3) == 0) {
            const entry = model.orderedRemove(random.uintLessThan(usize, model.items.len));
            try testing.expect(registry.unsubscribe(entry.id));
            try testing.expect(!registry.unsubscribe(entry.id));
        } else {
            const owner = 1 + random.uintLessThan(u64, 4);
            const id = try registry.subscribe(Tracked, owner, recordObserver, @ptrFromInt(step + 1));
            try model.append(testing.allocator, .{ .id = id, .owner = owner, .tag = step + 1 });
            // Another type shares the record list but not the dispatch order.
            _ = try registry.subscribe(Extra, owner, struct {
                fn ignore(_: *engine.observers.ObserverContext, _: *const Extra) !void {}
            }.ignore, null);
        }
        if (step == 200) {
            var expected: usize = 0;
            var kept: usize = 0;
            for (registry.records.items) |record| expected += @intFromBool(record.owner_id == 2);
            for (model.items) |entry| {
                if (entry.owner == 2) continue;
                model.items[kept] = entry;
                kept += 1;
            }
            model.shrinkRetainingCapacity(kept);
            try testing.expectEqual(expected, registry.unsubscribeByOwner(2));
        }
        observed.clearRetainingCapacity();
        try testing.expectEqual(model.items.len, try registry.trigger(Tracked, &.{}));
        try testing.expectEqual(model.items.len, observed.items.len);
        for (model.items, observed.items) |entry, tag| try testing.expectEqual(entry.tag, tag);
    }
}

// ---- relationships -------------------------------------------------------------------------------------------------

test "relationship lists keep attach order under random connects, disconnects and despawns" {
    var prng = std.Random.DefaultPrng.init(0x11e);
    const random = prng.random();
    var world = testWorld();
    defer world.deinit();
    const Set = engine.RelationshipSet(Link);
    var set = Set.init(testing.allocator);
    defer set.deinit();
    try set.attach(&world);
    var entities: [24]EntityHandle = undefined;
    for (&entities) |*entity| entity.* = try world.spawn();
    var model: std.ArrayList([2]EntityHandle) = .empty;
    defer model.deinit(testing.allocator);

    for (0..6000) |step| {
        const a = random.uintLessThan(usize, entities.len);
        const b = random.uintLessThan(usize, entities.len);
        const source = entities[a];
        const target = entities[b];
        const existing = for (model.items, 0..) |edge, index| {
            if (std.meta.eql(edge, .{ source, target })) break index;
        } else null;
        try testing.expectEqual(existing != null, set.contains(source, target));
        switch (random.uintLessThan(u8, 40)) {
            0 => {
                _ = try world.despawn(source);
                var kept: usize = 0;
                for (model.items) |edge| {
                    if (std.meta.eql(edge[0], source) or std.meta.eql(edge[1], source)) continue;
                    model.items[kept] = edge;
                    kept += 1;
                }
                model.shrinkRetainingCapacity(kept);
                entities[a] = try world.spawn();
            },
            1...12 => {
                try testing.expectEqual(existing != null, set.disconnect(source, target));
                if (existing) |index| _ = model.orderedRemove(index);
            },
            else => {
                try testing.expectEqual(existing == null, try set.connect(source, target));
                if (existing == null) try model.append(testing.allocator, .{ source, target });
            },
        }
        try testing.expectEqual(model.items.len, set.count());
        if (step % 20 != 0) continue;
        for (entities) |entity| {
            var targets = set.relatedTo(entity);
            var sources = set.relatedFrom(entity);
            for (model.items) |edge| {
                if (std.meta.eql(edge[0], entity)) try testing.expectEqual(edge[1], targets.next().?);
                if (std.meta.eql(edge[1], entity)) try testing.expectEqual(edge[0], sources.next().?);
            }
            try testing.expect(targets.next() == null);
            try testing.expect(sources.next() == null);
        }
    }
}

// ---- batch spawn ---------------------------------------------------------------------------------------------------

test "spawnBatch writes each value and allocates the same for any batch size" {
    const Bundle = struct { needy: Needy, tracked: Tracked };
    var values: [64]Bundle = undefined;
    for (&values, 0..) |*value, i| value.* = .{ .needy = .{ .value = @intCast(i) }, .tracked = .{ .value = @intCast(1000 + i) } };

    var allocations: [2]usize = undefined;
    for ([_]usize{ 2, 64 }, &allocations) |count, *used| {
        var counting = testing.FailingAllocator.init(testing.allocator, .{});
        var world = World.init(counting.allocator(), .{ .index = 1, .generation = 1 });
        defer world.deinit();
        // Storage for the whole test exists before the measured call.
        const warm = try world.spawnBatch(Bundle, &values);
        for (warm) |entity| _ = try world.despawn(entity);
        world.allocator.free(warm);

        const before = counting.allocations;
        const entities = try world.spawnBatch(Bundle, values[0..count]);
        used.* = counting.allocations - before;
        defer world.allocator.free(entities);
        for (entities, 0..) |entity, i| {
            try testing.expectEqual(@as(u32, @intCast(i)), world.getConst(entity, Needy).?.value);
            try testing.expectEqual(@as(u32, 7), world.getConst(entity, Extra).?.value);
            try testing.expectEqual(@as(u32, @intCast(1000 + i)), world.getConst(entity, Tracked).?.value);
        }

        // A single bundle needs no heap once its storage exists.
        const single = counting.allocations;
        _ = try world.despawn(entities[0]);
        const entity = try world.spawnBundle(.{ .extra = Extra{ .value = 3 }, .needy = Needy{ .value = 5 } });
        try testing.expectEqual(single, counting.allocations);
        try testing.expectEqual(@as(u32, 3), world.getConst(entity, Extra).?.value);
    }
    // The handle list, plus the reused-GUID list when it outgrows the stack scratch.
    try testing.expectEqual(@as(usize, 1), allocations[0]);
    try testing.expect(allocations[1] <= 2);
}
