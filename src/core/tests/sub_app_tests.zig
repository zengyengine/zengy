const std = @import("std");
const engine = @import("engine");
const testing = std.testing;

// Systems take no user data, so the counters and handles below are file-level. Each test resets
// the ones it reads.
var child_runs: u32 = 0;
var reentry_result: anyerror!void = {};
var test_app: ?*engine.App = null;
var self_id: engine.SubAppId = .{ .index = 0, .generation = 0 };
var parent_entity: engine.EntityHandle = .{ .index = 0, .generation = 0 };
var extract_calls: u32 = 0;

const Marker = struct { value: u32 };

fn countingSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    child_runs += 1;
}

// Calls back into the app for the child that is currently running.
fn reentrantTickSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    reentry_result = test_app.?.tickSubApp(self_id, 1.0 / 60.0);
}

fn removeSelfSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    reentry_result = test_app.?.removeSubApp(self_id);
}

fn copyMarker(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    extract_calls += 1;
    const marker = parent.world.getConst(parent_entity, Marker) orelse return error.MissingMarker;
    const pending = try staging.spawn();
    try staging.set(pending, Marker, .{ .value = marker.value });
}

// Stages a spawn and then fails: none of the staged work may reach the child.
fn copyThenFail(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    _ = parent;
    _ = try staging.spawn();
    return error.ExtractRejected;
}

fn liveCount(world: *const engine.world.World) usize {
    var count: usize = 0;
    for (world.alive_flags.items) |alive| {
        if (alive) count += 1;
    }
    return count;
}

test "createSubApp gives each child its own WorldId and GUID namespace" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const a = try app.createSubApp(.{ .name = "a" });
    const b = try app.createSubApp(.{ .name = "b" });
    const child_a = app.subApp(a).?;
    const child_b = app.subApp(b).?;
    try testing.expect(child_a.world.id.index != app.world.id.index);
    try testing.expect(child_b.world.id.index != app.world.id.index);
    try testing.expect(child_a.world.id.index != child_b.world.id.index);

    const handle = try child_b.world.spawn();
    const guid = child_b.world.getGuid(handle).?;
    try testing.expectEqual(@as(u128, child_b.world.id.index), guid >> 64);
    try testing.expectEqual(@as(u128, 0), app.world.guidHighWatermark() >> 64);
}

test "tickSubApp runs child systems, parent frames never do, and systems cannot be added after the first tick" {
    child_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const id = try app.createSubApp(.{ .name = "counter" });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "child.count", .stage = .update, .run = countingSystem });

    try app.tick(1.0 / 60.0);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), child_runs);

    try app.tickSubApp(id, 1.0 / 60.0);
    try app.tickSubApp(id, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 2), child_runs);
    try testing.expectError(error.SubAppAlreadyStarted, child.addSystem(.{ .name = "late", .stage = .update, .run = countingSystem }));
}

test "a successful extract applies staged writes and a failing extract leaves the child unchanged" {
    extract_calls = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    parent_entity = try app.world.spawn();
    try app.world.set(parent_entity, Marker, .{ .value = 7 });
    const id = try app.createSubApp(.{ .name = "mirror" });
    const child = app.subApp(id).?;

    try testing.expectError(error.MissingSubAppExtractor, app.extractSubApp(id));

    try app.setSubAppExtractor(id, copyMarker);
    try app.extractSubApp(id);
    try testing.expectEqual(@as(u32, 1), extract_calls);
    try testing.expectEqual(@as(usize, 1), liveCount(&child.world));
    const copied = engine.EntityHandle{ .index = 0, .generation = child.world.generations.items[0] };
    try testing.expectEqual(@as(u32, 7), child.world.getConst(copied, Marker).?.value);

    try app.setSubAppExtractor(id, copyThenFail);
    try testing.expectError(error.ExtractRejected, app.extractSubApp(id));
    try testing.expectEqual(@as(usize, 1), liveCount(&child.world));
}

test "a child cannot tick or remove itself while it is running" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const ticking = try app.createSubApp(.{ .name = "reentry.tick" });
    try app.subApp(ticking).?.addSystem(.{ .name = "child.reenter", .stage = .update, .run = reentrantTickSystem });
    self_id = ticking;
    reentry_result = {};
    try app.tickSubApp(ticking, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, reentry_result);

    const removing = try app.createSubApp(.{ .name = "reentry.remove" });
    try app.subApp(removing).?.addSystem(.{ .name = "child.remove", .stage = .update, .run = removeSelfSystem });
    self_id = removing;
    reentry_result = {};
    try app.tickSubApp(removing, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, reentry_result);
    try testing.expect(app.subApp(removing) != null);
}

test "removeSubApp retires the id and every entry point rejects it afterwards" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const id = try app.createSubApp(.{ .name = "gone" });
    const old_world_id = app.subApp(id).?.world.id;
    try app.removeSubApp(id);
    try testing.expect(app.subApp(id) == null);
    try testing.expectError(error.StaleSubAppId, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectError(error.StaleSubAppId, app.extractSubApp(id));
    try testing.expectError(error.StaleSubAppId, app.setSubAppExtractor(id, copyMarker));
    try testing.expectError(error.StaleSubAppId, app.removeSubApp(id));

    const next = try app.createSubApp(.{ .name = "next" });
    try testing.expectEqual(id.index, next.index);
    try testing.expect(next.generation != id.generation);
    try testing.expect(app.subApp(next).?.world.id.index != old_world_id.index);
    try testing.expect(app.subApp(id) == null);
}

test "SubApp slots track peak concurrency and never reuse World identities" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    var previous_world_index: ?u32 = null;
    var previous_id: ?engine.SubAppId = null;
    for (0..1_000) |_| {
        const id = try app.createSubApp(.{ .name = "reused" });
        const child = app.subApp(id).?;
        try testing.expectEqual(@as(usize, 1), app.sub_apps.slots.items.len);
        if (previous_id) |stale| {
            try testing.expectEqual(stale.index, id.index);
            try testing.expect(stale.generation != id.generation);
            try testing.expect(app.subApp(stale) == null);
        }
        if (previous_world_index) |world_index| try testing.expect(child.world.id.index > world_index);
        previous_world_index = child.world.id.index;
        previous_id = id;
        try app.removeSubApp(id);
    }
}

test "SubApp generation exhaustion retires a slot instead of aliasing an old id" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "generation.exhaustion" });
    app.sub_apps.slots.items[id.index].generation = std.math.maxInt(u32);
    const last_id: engine.SubAppId = .{ .index = id.index, .generation = std.math.maxInt(u32) };
    try app.removeSubApp(last_id);
    const next = try app.createSubApp(.{ .name = "after.exhaustion" });
    try testing.expect(next.index != id.index);
    try testing.expect(app.subApp(last_id) == null);
}

test "a child whose schedules fail to build reports the error and then stays failed" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const id = try app.createSubApp(.{ .name = "broken" });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "child.orphan", .stage = .update, .run = countingSystem, .after = &.{"missing.system"} });
    try testing.expectError(error.UnknownSystemDependency, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectError(error.SubAppFailed, app.tickSubApp(id, 1.0 / 60.0));
}

var plugin_child: engine.SubAppId = .{ .index = 0, .generation = 0 };

/// A plugin that creates one child while it builds, so the child is owned by this plugin.
const SubPackage = struct {
    pub const id = "test.sub_app.package";
    pub const version = "0.1.0";

    pub fn build(app: *engine.App) !void {
        plugin_child = try app.createSubApp(.{ .name = "package.preview" });
    }
};

/// Built after `SubPackage` and failing, so the rollback runs `SubPackage`'s cleanup.
const FailingSubPlugin = struct {
    pub const id = "test.sub_app.failing";
    pub const dependencies = .{SubPackage};

    pub fn build(app: *engine.App) !void {
        _ = app;
        return error.PluginBuildFailed;
    }
};

test "a child created by a plugin is removed when the plugin's build is rolled back, and app children survive" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SubPackage);
    try app.initialize();
    try testing.expect(app.subApp(plugin_child) != null);

    var failing = engine.App.init(testing.allocator, .{});
    defer failing.deinit();
    const kept = try failing.createSubApp(.{ .name = "app.kept" });
    try failing.addPlugin(FailingSubPlugin);
    try testing.expectError(error.PluginBuildFailed, failing.initialize());
    try testing.expect(failing.subApp(plugin_child) == null);
    try testing.expect(failing.subApp(kept) != null);
}

// ---- A04.3 hardening: transactional extract, refused unload, read-only shared metadata ----------

var replaced_entity: engine.EntityHandle = .{ .index = 0, .generation = 0 };
var seen_replaced_handle: u64 = 0;
var seen_replaced_events: u32 = 0;

// Stages every kind of command at once: a spawn with a Marker, an event that names the pending entity,
// and the despawn of the child's previous entity.
fn replaceMirror(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    const marker = parent.world.getConst(parent_entity, Marker) orelse return error.MissingMarker;
    const pending = try staging.spawn();
    try staging.set(pending, Marker, .{ .value = marker.value + 1 });
    try staging.despawn(replaced_entity);
    try staging.emit(.{ .name = "preview.replaced", .payload = "", .entity_handle = pending.toU64() });
}

fn recordReplaced(user_data: ?*anyopaque, event: engine.events.EventEnvelope) void {
    _ = user_data;
    seen_replaced_events += 1;
    seen_replaced_handle = event.entity_handle;
}

/// Everything that `CommandBuffer.apply` could change in one world, plus the owner's pending event count.
const WorldState = struct {
    allocator: std.mem.Allocator,
    entity_count: usize,
    tick: u64,
    guid_watermark: u128,
    generations: []u32,
    alive: []bool,
    /// Marker value per slot, or `no_marker` for a dead slot or a slot without a Marker.
    markers: []u32,
    pending_events: usize,

    const no_marker = std.math.maxInt(u32);

    fn capture(allocator: std.mem.Allocator, world: *const engine.world.World, pending_events: usize) !WorldState {
        const generations = try allocator.dupe(u32, world.generations.items);
        errdefer allocator.free(generations);
        const alive = try allocator.dupe(bool, world.alive_flags.items);
        errdefer allocator.free(alive);
        const markers = try allocator.alloc(u32, generations.len);
        errdefer allocator.free(markers);
        for (markers, 0..) |*slot, index| {
            slot.* = no_marker;
            if (!alive[index]) continue;
            const handle = engine.EntityHandle{ .index = @intCast(index), .generation = generations[index] };
            if (world.getConst(handle, Marker)) |marker| slot.* = marker.value;
        }
        return .{
            .allocator = allocator,
            .entity_count = world.entity_count,
            .tick = world.tick,
            .guid_watermark = world.guidHighWatermark(),
            .generations = generations,
            .alive = alive,
            .markers = markers,
            .pending_events = pending_events,
        };
    }

    fn deinit(self: *WorldState) void {
        self.allocator.free(self.generations);
        self.allocator.free(self.alive);
        self.allocator.free(self.markers);
    }

    fn expectSame(self: WorldState, other: WorldState) !void {
        try testing.expectEqual(self.entity_count, other.entity_count);
        try testing.expectEqual(self.tick, other.tick);
        try testing.expectEqual(self.guid_watermark, other.guid_watermark);
        try testing.expectEqualSlices(u32, self.generations, other.generations);
        try testing.expectEqualSlices(bool, self.alive, other.alive);
        try testing.expectEqualSlices(u32, self.markers, other.markers);
        try testing.expectEqual(self.pending_events, other.pending_events);
    }
};

test "the extractor signature gives a const parent world and a staging buffer, and nothing else" {
    const fn_info = @typeInfo(@typeInfo(engine.SubAppExtractor).pointer.child).@"fn";
    try testing.expectEqual(@as(usize, 2), fn_info.param_types.len);
    try testing.expect(fn_info.param_types[0].? == engine.SubAppParentView);
    try testing.expect(fn_info.param_types[1].? == *engine.commands.CommandBuffer);
    const view = @typeInfo(engine.SubAppParentView).@"struct";
    try testing.expectEqual(@as(usize, 1), view.field_types.len);
    try testing.expect(view.field_types[0] == *const engine.world.World);
}

test "a failing extract at any allocation leaves the child world, its events and the parent unchanged" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{});
    defer app.deinit();

    parent_entity = try app.world.spawn();
    try app.world.set(parent_entity, Marker, .{ .value = 3 });
    const id = try app.createSubApp(.{ .name = "sweep" });
    const child = app.subApp(id).?;
    // The first extract registers Marker in the child and leaves one entity behind for the sweep to replace.
    try app.setSubAppExtractor(id, copyMarker);
    try app.extractSubApp(id);
    replaced_entity = .{ .index = 0, .generation = child.world.generations.items[0] };
    _ = try child.events.subscribe(0, "preview.replaced", recordReplaced, null);
    try app.setSubAppExtractor(id, replaceMirror);

    var parent_before = try WorldState.capture(testing.allocator, &app.world, app.events.pendingCount());
    defer parent_before.deinit();

    var failures: usize = 0;
    var attempt: usize = 0;
    while (attempt < 256) : (attempt += 1) {
        var before = try WorldState.capture(testing.allocator, &child.world, child.events.pendingCount());
        defer before.deinit();
        // Fails the `attempt`-th allocation from now, so every allocation of the extract is tried once.
        failing.fail_index = failing.alloc_index + attempt;
        if (app.extractSubApp(id)) |_| {
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failures += 1;
            var after = try WorldState.capture(testing.allocator, &child.world, child.events.pendingCount());
            defer after.deinit();
            try before.expectSame(after);
        }
    } else return error.SweepDidNotConverge;
    try testing.expect(failures >= 6);

    // The run that succeeded spawned the replacement in a new slot, then despawned the previous entity.
    const replacement = engine.EntityHandle{ .index = 1, .generation = child.world.generations.items[1] };
    try testing.expect(child.world.isAlive(replacement));
    try testing.expect(!child.world.isAlive(replaced_entity));
    try testing.expectEqual(@as(usize, 1), child.world.entity_count);
    try testing.expectEqual(@as(u32, 4), child.world.getConst(replacement, Marker).?.value);

    // The event of that run names the replacement: the pending handle was rewritten after the spawn.
    try testing.expectEqual(@as(usize, 1), child.events.pendingCount());
    _ = child.events.drain();
    try testing.expectEqual(@as(u32, 1), seen_replaced_events);
    try testing.expectEqual(replacement.toU64(), seen_replaced_handle);

    // Extraction only reads the parent: its state is what it was before the sweep.
    var parent_after = try WorldState.capture(testing.allocator, &app.world, app.events.pendingCount());
    defer parent_after.deinit();
    try parent_before.expectSame(parent_after);
}

var refusal_result: anyerror!void = {};
var owner_result: anyerror!usize = 0;
var test_owner: u64 = 0;
var init_result: anyerror!void = {};
var attach_result: anyerror!void = {};
var attach_target: engine.SubAppSharedMetadataId = .{ .index = 0, .generation = 0 };

// Asks for shutdown from inside the child's own tick. `tryShutdown` reports the refusal, `shutdown` (void)
// only logs it, and an owner-scoped removal is refused as well.
fn shutdownFromChildSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    refusal_result = test_app.?.tryShutdown();
    test_app.?.shutdown();
    owner_result = test_app.?.sub_apps.removeOwnedBy(test_owner, false);
}

fn initializeFromChildSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    init_result = test_app.?.initialize();
}

fn attachFromChildSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    attach_result = test_app.?.attachSharedMetadata(self_id, attach_target);
}

test "shutdown and owner-scoped removal are refused while a plugin-owned child runs, and the child stays usable" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(SubPackage);
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const child = app.subApp(plugin_child).?;
    test_owner = child.owner_id;
    try testing.expect(test_owner != 0);
    try child.addSystem(.{ .name = "package.shutdown", .stage = .update, .run = shutdownFromChildSystem });
    refusal_result = {};
    owner_result = 0;
    try app.tickSubApp(plugin_child, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, refusal_result);
    try testing.expectError(error.SubAppBusy, owner_result);

    // Nothing was unloaded: the child and the app are still there and still run.
    try testing.expect(app.subApp(plugin_child) != null);
    try testing.expect(app.state != .stopped);
    try app.tick(1.0 / 60.0);
    try app.tickSubApp(plugin_child, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, refusal_result);

    // Once nothing runs, shutdown goes through and destroys the plugin's child with the app.
    try app.tryShutdown();
    try testing.expect(app.subApp(plugin_child) == null);
}

test "initialize is refused while a child runs and leaves the app uninitialized" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const id = try app.createSubApp(.{ .name = "init.refused" });
    try app.subApp(id).?.addSystem(.{ .name = "child.initialize", .stage = .update, .run = initializeFromChildSystem });
    init_result = {};
    try app.tickSubApp(id, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, init_result);
    try testing.expect(app.state == .created);
}

test "shared metadata is a read-only view that the parent frees only after every child releases it" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const meta = try app.createSharedMetadata("preview.theme=dark");
    const first = try app.createSubApp(.{ .name = "meta.first" });
    const second = try app.createSubApp(.{ .name = "meta.second" });

    try testing.expect(app.subApp(first).?.sharedMetadata(meta) == null);
    try app.attachSharedMetadata(first, meta);
    try app.attachSharedMetadata(second, meta);
    try testing.expectError(error.SharedMetadataAlreadyAttached, app.attachSharedMetadata(first, meta));
    try testing.expectEqualStrings("preview.theme=dark", app.subApp(first).?.sharedMetadata(meta).?);
    try testing.expectEqualStrings("preview.theme=dark", app.subApp(second).?.sharedMetadata(meta).?);

    // Two views are held, so removal is refused until both are released.
    try testing.expectError(error.SharedMetadataInUse, app.removeSharedMetadata(meta));
    try app.detachSharedMetadata(first, meta);
    try testing.expect(app.subApp(first).?.sharedMetadata(meta) == null);
    try testing.expectError(error.SharedMetadataNotAttached, app.detachSharedMetadata(first, meta));
    try testing.expectError(error.SharedMetadataInUse, app.removeSharedMetadata(meta));

    // Destroying a child releases its view.
    try app.removeSubApp(second);
    try app.removeSharedMetadata(meta);
    try testing.expectError(error.StaleSharedMetadataId, app.removeSharedMetadata(meta));
    try testing.expectError(error.StaleSharedMetadataId, app.attachSharedMetadata(first, meta));
}

test "attaching shared metadata to a running child is refused, and succeeds once it stops" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const meta = try app.createSharedMetadata("label");
    const id = try app.createSubApp(.{ .name = "meta.busy" });
    try app.subApp(id).?.addSystem(.{ .name = "child.attach", .stage = .update, .run = attachFromChildSystem });
    self_id = id;
    attach_target = meta;
    attach_result = {};
    try app.tickSubApp(id, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, attach_result);
    try testing.expect(app.subApp(id).?.sharedMetadata(meta) == null);

    try app.attachSharedMetadata(id, meta);
    try testing.expectEqualStrings("label", app.subApp(id).?.sharedMetadata(meta).?);
}

test "app teardown releases child metadata views before the blobs are freed" {
    var app = engine.App.init(testing.allocator, .{});
    const meta = try app.createSharedMetadata("kept until teardown");
    const id = try app.createSubApp(.{ .name = "meta.teardown" });
    try app.attachSharedMetadata(id, meta);
    // No explicit release: the testing allocator fails the test if the view or the blob leaks.
    app.deinit();
}

// `fixed_with_parent` children (A04.3). The systems below append one letter per call to `frame_log`, so a test
// reads the order of one frame: p = pre_update, f = parent fixed step, c = child fixed tick, u = update,
// o = post_update. Every log and record is bounded, so steady-state frames never overflow them.
const parent_fixed_step: f64 = 0.25; // a power of two, so the accumulator takes whole steps exactly
const Tally = struct { value: u32 = 0 };
var frame_log: [32]u8 = undefined;
var frame_log_len: usize = 0;
var child_fixed_runs: u32 = 0;
var child_deltas: [8]f32 = undefined;
var child_fixed_deltas: [8]f32 = undefined;
var child_delta_count: usize = 0;
var child_fail_next: bool = false;
var child_tally_entity: engine.EntityHandle = .{ .index = 0, .generation = 0 };

fn logMark(mark: u8) void {
    if (frame_log_len == frame_log.len) return;
    frame_log[frame_log_len] = mark;
    frame_log_len += 1;
}

fn resetParentLog() void {
    frame_log_len = 0;
    child_fixed_runs = 0;
    child_delta_count = 0;
}

fn logPreUpdate(ctx: *engine.SystemContext) !void {
    _ = ctx;
    logMark('p');
}

fn logParentFixed(ctx: *engine.SystemContext) !void {
    _ = ctx;
    logMark('f');
}

fn logUpdate(ctx: *engine.SystemContext) !void {
    _ = ctx;
    logMark('u');
}

fn logPostUpdate(ctx: *engine.SystemContext) !void {
    _ = ctx;
    logMark('o');
}

// Child fixed system: records its deltas and bumps the tally in place. When `child_fail_next` is set it first
// stages a write, then fails, so the test can check that the staged write never reaches the child.
fn childFixedSystem(ctx: *engine.SystemContext) !void {
    logMark('c');
    child_fixed_runs += 1;
    if (child_delta_count < child_deltas.len) {
        child_deltas[child_delta_count] = ctx.deltaSeconds();
        child_fixed_deltas[child_delta_count] = ctx.fixedDeltaSeconds();
        child_delta_count += 1;
    }
    if (child_fail_next) {
        try ctx.commands.set(child_tally_entity, Tally, .{ .value = 99 });
        return error.ChildTickFailed;
    }
    const tally = ctx.get(child_tally_entity, Tally) orelse return error.MissingTally;
    tally.value += 1;
}

// Builds a parent with one logging system per default stage and one `fixed_with_parent` child whose fixed
// system uses the `Tally` entity. Returns the child id.
fn setupFixedChild(app: *engine.App) !engine.SubAppId {
    try app.addSystem(.{ .name = "parent.pre", .stage = .pre_update, .run = logPreUpdate });
    try app.addSystem(.{ .name = "parent.fixed", .stage = .fixed_update, .run = logParentFixed });
    try app.addSystem(.{ .name = "parent.update", .stage = .update, .run = logUpdate });
    try app.addSystem(.{ .name = "parent.post", .stage = .post_update, .run = logPostUpdate });
    const id = try app.createSubApp(.{ .name = "physics.preview", .run_mode = .fixed_with_parent });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "preview.fixed", .stage = .fixed_update, .run = childFixedSystem });
    child_tally_entity = try child.world.spawn();
    try child.world.set(child_tally_entity, Tally, .{ .value = 0 });
    return id;
}

test "a fixed_with_parent child ticks once per parent fixed step, in frames with 0, 1 and 3 steps" {
    resetParentLog();
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try setupFixedChild(&app);

    try app.tick(0.0);
    try testing.expectEqual(@as(u32, 0), child_fixed_runs);
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), child_fixed_runs);
    try app.tick(3.0 * parent_fixed_step);
    try testing.expectEqual(@as(u32, 4), child_fixed_runs);
    // A host fixed tick is one parent fixed step too.
    try app.tickFixed();
    try testing.expectEqual(@as(u32, 5), child_fixed_runs);

    // The host cannot tick this child itself: its run mode belongs to the parent's fixed loop.
    try testing.expectError(error.SubAppRunModeMismatch, app.tickSubApp(id, parent_fixed_step));
    try testing.expectEqual(@as(u32, 5), child_fixed_runs);
}

test "a fixed_with_parent child runs at the parent's fixed delta, not at the frame delta" {
    resetParentLog();
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    _ = try setupFixedChild(&app);

    try app.tick(3.0 * parent_fixed_step);
    try testing.expectEqual(@as(usize, 3), child_delta_count);
    for (child_deltas[0..3]) |dt| try testing.expectEqual(@as(f32, parent_fixed_step), dt);
    for (child_fixed_deltas[0..3]) |dt| try testing.expectEqual(@as(f32, parent_fixed_step), dt);
}

test "the child tick runs after each parent fixed step's systems and before update and post_update" {
    resetParentLog();
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    _ = try setupFixedChild(&app);

    try app.tick(2.0 * parent_fixed_step);
    try testing.expectEqualStrings("pfcfcuo", frame_log[0..frame_log_len]);
}

test "a failing child tick ends the parent frame with its error and the child keeps its last completed state" {
    resetParentLog();
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try setupFixedChild(&app);
    const child = app.subApp(id).?;

    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), child.world.getConst(child_tally_entity, Tally).?.value);

    resetParentLog();
    child_fail_next = true;
    defer child_fail_next = false;
    try testing.expectError(error.ChildTickFailed, app.tick(2.0 * parent_fixed_step));
    // The first step ran the parent's fixed systems and then the failing child. No second step and no update ran.
    try testing.expectEqualStrings("pfc", frame_log[0..frame_log_len]);
    // The staged write of the failed tick was discarded, so the last completed value is still readable.
    try testing.expectEqual(@as(u32, 1), child.world.getConst(child_tally_entity, Tally).?.value);

    // The parent reset its accumulator on the error, so the next frame runs exactly one step and the child resumes.
    child_fail_next = false;
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 2), child.world.getConst(child_tally_entity, Tally).?.value);
}

test "removing a fixed_with_parent child from its parent's fixed step is refused with SubAppBusy" {
    resetParentLog();
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    test_app = &app;
    defer test_app = null;
    const id = try setupFixedChild(&app);
    self_id = id;
    try app.addSystem(.{ .name = "parent.remove", .stage = .fixed_update, .run = removeSelfSystem });

    reentry_result = {};
    try app.tick(parent_fixed_step);
    try testing.expectError(error.SubAppBusy, reentry_result);
    // The refused removal left the child in place, and the step still ticked it.
    try testing.expect(app.subApp(id) != null);
    try testing.expectEqual(@as(u32, 1), child_fixed_runs);

    // Outside the fixed loop the same child is removable.
    try app.removeSubApp(id);
    try testing.expect(app.subApp(id) == null);
}

test "manual children are never ticked by parent fixed steps and stay removable during one" {
    child_runs = 0;
    reentry_result = {};
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const manual = try app.createSubApp(.{ .name = "manual.preview", .run_mode = .manual });
    try app.subApp(manual).?.addSystem(.{ .name = "manual.count", .stage = .update, .run = countingSystem });
    // Systems can only be added before the app starts, so the removal system is registered now. Until the last
    // frame it targets a stale id, so the earlier frames only exercise the parent's fixed loop.
    self_id = .{ .index = std.math.maxInt(u32), .generation = 0 };
    try app.addSystem(.{ .name = "parent.remove.manual", .stage = .fixed_update, .run = removeSelfSystem });

    try app.tick(3.0 * parent_fixed_step);
    try testing.expectEqual(@as(u32, 0), child_runs);
    try app.tickSubApp(manual, parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), child_runs);

    // A manual child that is idle may be removed from a fixed step: only fixed_with_parent children are tied to it.
    self_id = manual;
    reentry_result = {};
    try app.tick(parent_fixed_step);
    try reentry_result;
    try testing.expect(app.subApp(manual) == null);
}

test "a steady parent frame with a fixed_with_parent child allocates nothing after warm-up" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var app = engine.App.init(failing.allocator(), .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    _ = try setupFixedChild(&app);
    resetParentLog();

    // Warm-up: the first frames start the child, build both schedule plans and grow every buffer once.
    try app.tick(3.0 * parent_fixed_step);
    try app.tick(parent_fixed_step);
    const allocations_before = failing.alloc_index;
    var frame: usize = 0;
    while (frame < 16) : (frame += 1) {
        // Cycles through 0, 1, 2 and 3 fixed steps.
        try app.tick(@as(f64, @floatFromInt(frame % 4)) * parent_fixed_step);
    }
    try testing.expectEqual(allocations_before, failing.alloc_index);
    // 4 warm-up steps and 4 cycles of 0 + 1 + 2 + 3 steps.
    try testing.expectEqual(@as(u32, 28), child_fixed_runs);
}

// ---- A04: a plugin unload while a sub app it owns is in the parent's fixed loop or running ------------------

var unload_child: engine.SubAppId = .{ .index = 0, .generation = 0 };
var unload_child_fixed_runs: u32 = 0;
var unload_child_shutdowns: u32 = 0;
var unload_armed: bool = false;
var unload_refusal: anyerror!void = {};

fn countUnloadChildFixed(ctx: *engine.SystemContext) !void {
    _ = ctx;
    unload_child_fixed_runs += 1;
}

// Destroying a started child runs its `.shutdown` stage once, so this counts the child's removals.
fn countUnloadChildShutdown(ctx: *engine.SystemContext) !void {
    _ = ctx;
    unload_child_shutdowns += 1;
}

// Parent fixed system: calls the public shutdown, which unloads every plugin, while the child is in the loop.
fn tryShutdownInFixedLoop(ctx: *engine.SystemContext) !void {
    _ = ctx;
    if (!unload_armed) return;
    unload_armed = false;
    unload_refusal = test_app.?.tryShutdown();
}

// Parent fixed system: stops the modules directly, which reaches the plugin cleanup path. That path cannot refuse.
fn stopModulesInFixedLoop(ctx: *engine.SystemContext) !void {
    _ = ctx;
    if (!unload_armed) return;
    unload_armed = false;
    test_app.?.modules.stopAll(test_app.?);
}

// System of a manual child: stops the modules while the child itself is ticking.
fn stopModulesFromRunningChild(ctx: *engine.SystemContext) !void {
    _ = ctx;
    if (!unload_armed) return;
    unload_armed = false;
    test_app.?.modules.stopAll(test_app.?);
}

/// Owns one `fixed_with_parent` child that counts its fixed steps and its removal.
const FixedChildPlugin = struct {
    pub const id = "test.sub_app.a04.fixed_child";
    pub const version = "0.1.0";

    pub fn build(app: *engine.App) !void {
        unload_child = try app.createSubApp(.{ .name = "a04.fixed", .run_mode = .fixed_with_parent });
        const child = app.subApp(unload_child).?;
        try child.addSystem(.{ .name = "a04.fixed.count", .stage = .fixed_update, .run = countUnloadChildFixed });
        try child.addSystem(.{ .name = "a04.fixed.removal", .stage = .shutdown, .run = countUnloadChildShutdown });
    }
};

/// Owns one `manual` child whose system unloads the plugin from inside the child's own tick.
const ManualChildPlugin = struct {
    pub const id = "test.sub_app.a04.manual_child";
    pub const version = "0.1.0";

    pub fn build(app: *engine.App) !void {
        unload_child = try app.createSubApp(.{ .name = "a04.manual" });
        const child = app.subApp(unload_child).?;
        try child.addSystem(.{ .name = "a04.manual.unload", .stage = .update, .run = stopModulesFromRunningChild });
        try child.addSystem(.{ .name = "a04.manual.removal", .stage = .shutdown, .run = countUnloadChildShutdown });
    }
};

/// True when the diagnostics hold the warning that a plugin unload was deferred.
fn hasDeferralLog(app: *const engine.App) bool {
    var index: usize = 0;
    while (app.diagnostics.get(index)) |record| : (index += 1) {
        if (record.level == .warn and std.mem.eql(u8, record.subsystem, "sub_app") and
            std.mem.startsWith(u8, record.message, "plugin unload deferred")) return true;
    }
    return false;
}

test "A04 a plugin unload inside the parent's fixed loop returns SubAppBusy, and the fixed child keeps ticking" {
    unload_child_fixed_runs = 0;
    unload_child_shutdowns = 0;
    unload_refusal = {};
    unload_armed = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    test_app = &app;
    defer test_app = null;
    try app.addSystem(.{ .name = "a04.parent.try_shutdown", .stage = .fixed_update, .run = tryShutdownInFixedLoop });
    try app.addPlugin(FixedChildPlugin);
    try app.initialize();
    const entities_before = app.world.entity_count;

    unload_armed = true;
    try app.tick(parent_fixed_step);
    try testing.expectError(error.SubAppBusy, unload_refusal);
    // The refusal changed nothing: the plugin, its child and the parent world are as they were.
    try testing.expect(app.isPluginActive(FixedChildPlugin));
    try testing.expect(app.state == .running);
    try testing.expectEqual(entities_before, app.world.entity_count);
    try testing.expect(app.subApp(unload_child) != null);
    // The same step ticked the child after the refused unload, and the child keeps ticking.
    try testing.expectEqual(@as(u32, 1), unload_child_fixed_runs);
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 2), unload_child_fixed_runs);
    try testing.expectEqual(@as(u32, 0), unload_child_shutdowns);
}

test "A04 a plugin cleanup inside the parent's fixed loop defers the child removal to the end of the tick, once" {
    unload_child_fixed_runs = 0;
    unload_child_shutdowns = 0;
    unload_armed = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    test_app = &app;
    defer test_app = null;
    try app.addSystem(.{ .name = "a04.parent.stop_modules", .stage = .fixed_update, .run = stopModulesInFixedLoop });
    try app.addPlugin(FixedChildPlugin);
    try app.initialize();
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), unload_child_fixed_runs);

    // The cleanup runs in the first of three steps. The child is marked then: the remaining steps skip it, and
    // nothing destroys it inside the loop.
    unload_armed = true;
    try app.tick(3.0 * parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), unload_child_fixed_runs);
    // The tick is over: the child is gone and was destroyed exactly once.
    try testing.expect(app.subApp(unload_child) == null);
    try testing.expectEqual(@as(u32, 1), unload_child_shutdowns);
    try testing.expect(!app.isPluginActive(FixedChildPlugin));
    try testing.expect(hasDeferralLog(&app));

    // A later tick does not destroy it again.
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), unload_child_shutdowns);
}

test "A04 a plugin cleanup reached from the owned child's own tick defers its removal until that tick returns" {
    unload_child_shutdowns = 0;
    unload_armed = false;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;
    try app.addPlugin(ManualChildPlugin);
    try app.initialize();

    unload_armed = true;
    try app.tickSubApp(unload_child, 1.0 / 60.0);
    // The cleanup ran while the child was busy. It was marked, not destroyed, and removed once the tick returned.
    try testing.expect(app.subApp(unload_child) == null);
    try testing.expectEqual(@as(u32, 1), unload_child_shutdowns);
    try testing.expect(!app.isPluginActive(ManualChildPlugin));
}

test "A04 a plugin unload outside the fixed loop is unchanged: tryShutdown removes the fixed child once" {
    unload_child_fixed_runs = 0;
    unload_child_shutdowns = 0;
    unload_armed = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    try app.addPlugin(FixedChildPlugin);
    try app.initialize();
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), unload_child_fixed_runs);

    try app.tryShutdown();
    try testing.expect(app.subApp(unload_child) == null);
    try testing.expectEqual(@as(u32, 1), unload_child_shutdowns);
    try testing.expect(app.state == .stopped);
    try testing.expect(!app.isPluginActive(FixedChildPlugin));
}

// Rollback probes. `rollbackWriteSystem` writes the tally in place, spawns a helper entity and, when armed, despawns
// `rollback_victim`. `rollbackFailSystem` runs after it and fails when `rollback_fail` is set.
var rollback_fail: bool = false;
var rollback_despawn_victim: bool = false;
var rollback_victim: engine.EntityHandle = .{ .index = 0, .generation = 0 };

fn rollbackWriteSystem(ctx: *engine.SystemContext) !void {
    const tally = ctx.get(child_tally_entity, Tally) orelse return error.MissingTally;
    tally.value += 100;
    const helper = try ctx.world.spawn();
    try ctx.world.set(helper, Tally, .{ .value = 7 });
    if (rollback_despawn_victim) _ = try ctx.world.despawn(rollback_victim);
}

fn rollbackFailSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    if (rollback_fail) return error.RollbackProbeFailed;
}

test "a child whose first system writes a component and whose second system fails keeps its last completed state" {
    rollback_fail = false;
    rollback_despawn_victim = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "physics.rollback", .run_mode = .fixed_with_parent, .transactional = true });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "rollback.write", .stage = .fixed_update, .run = rollbackWriteSystem });
    try child.addSystem(.{ .name = "rollback.fail", .stage = .fixed_update, .run = rollbackFailSystem, .after = &.{"rollback.write"} });
    child_tally_entity = try child.world.spawn();
    try child.world.set(child_tally_entity, Tally, .{ .value = 1 });
    rollback_victim = try child.world.spawn();
    try child.world.set(rollback_victim, Tally, .{ .value = 9 });

    // One completed step: the tally goes 1 -> 101, one helper is spawned. Tally, victim and helper are alive.
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 101), child.world.getConst(child_tally_entity, Tally).?.value);
    try testing.expectEqual(@as(usize, 3), liveCount(&child.world));

    // The failing step writes the tally, spawns a helper and despawns the victim, then the second system fails.
    // The parent frame reports the error, and the child is back at the state of the completed step.
    rollback_fail = true;
    rollback_despawn_victim = true;
    defer rollback_fail = false;
    defer rollback_despawn_victim = false;
    try testing.expectError(error.RollbackProbeFailed, app.tick(parent_fixed_step));
    try testing.expectEqual(@as(u32, 101), child.world.getConst(child_tally_entity, Tally).?.value);
    try testing.expect(child.world.isAlive(rollback_victim));
    try testing.expectEqual(@as(u32, 9), child.world.getConst(rollback_victim, Tally).?.value);
    try testing.expectEqual(@as(usize, 3), liveCount(&child.world));

    // The next completed step starts from the restored state, not from the failed one.
    rollback_fail = false;
    rollback_despawn_victim = false;
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 201), child.world.getConst(child_tally_entity, Tally).?.value);
    try testing.expect(child.world.isAlive(rollback_victim));
    try testing.expectEqual(@as(usize, 4), liveCount(&child.world));
}

// Relationship used by the transactional relation tests. Its edges connect entities of the child world.
const ProbeLink = struct {
    pub const relationship = .{};
};
var probe_source: engine.EntityHandle = .{ .index = 0, .generation = 0 };
var probe_target: engine.EntityHandle = .{ .index = 0, .generation = 0 };
var probe_added: engine.EntityHandle = .{ .index = 0, .generation = 0 };

// Adds `probe_source -> probe_added`, an edge that a failing transactional step must take back.
fn probeConnectSystem(ctx: *engine.SystemContext) !void {
    _ = try ctx.world.relations.connect(ProbeLink, probe_source, probe_added);
}

// Tries to despawn `probe_target`, which has an edge. A transactional step must refuse it.
fn probeDespawnSystem(ctx: *engine.SystemContext) !void {
    _ = try ctx.world.despawn(probe_target);
}

test "a child without transactional ticks keeps no checkpoint and leaves a failed step's writes in place" {
    rollback_fail = false;
    rollback_despawn_victim = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "physics.plain", .run_mode = .fixed_with_parent });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "rollback.write", .stage = .fixed_update, .run = rollbackWriteSystem });
    try child.addSystem(.{ .name = "rollback.fail", .stage = .fixed_update, .run = rollbackFailSystem, .after = &.{"rollback.write"} });
    child_tally_entity = try child.world.spawn();
    try child.world.set(child_tally_entity, Tally, .{ .value = 1 });
    rollback_victim = try child.world.spawn();
    try child.world.set(rollback_victim, Tally, .{ .value = 9 });

    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 101), child.world.getConst(child_tally_entity, Tally).?.value);

    rollback_fail = true;
    defer rollback_fail = false;
    try testing.expectError(error.RollbackProbeFailed, app.tick(parent_fixed_step));
    // Nothing was captured, so nothing was restored: the failed step's direct write (+100) stays in place.
    try testing.expectEqual(@as(u32, 201), child.world.getConst(child_tally_entity, Tally).?.value);
    try testing.expectEqual(@as(usize, 0), child.checkpoint.world.pools.items.len);
    try testing.expectEqual(@as(usize, 0), child.checkpoint.world.relation_sets.items.len);
    try testing.expectEqual(@as(usize, 0), child.checkpoint.cursors.ticks.items.len);
}

test "a transactional child refuses to despawn an entity with relation edges, and the edges stay" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "physics.edges", .run_mode = .fixed_with_parent, .transactional = true });
    const child = app.subApp(id).?;
    try child.world.relations.register(ProbeLink, &child.world);
    try child.addSystem(.{ .name = "probe.despawn", .stage = .fixed_update, .run = probeDespawnSystem });
    probe_source = try child.world.spawn();
    probe_target = try child.world.spawn();
    _ = try child.world.relations.connect(ProbeLink, probe_source, probe_target);

    try testing.expectError(error.RelationRemovalRefused, app.tick(parent_fixed_step));
    try testing.expect(child.world.isAlive(probe_target));
    try testing.expect(try child.world.relations.contains(ProbeLink, probe_source, probe_target));
    try testing.expectEqual(@as(usize, 1), try child.world.relations.count(ProbeLink));
    // The freeze lasts only for the step, so the host can still remove the edge outside a tick.
    try testing.expect(!child.world.relations.removals_frozen);
    try testing.expect(try child.world.relations.disconnect(ProbeLink, probe_source, probe_target));
}

test "a transactional tick that fails takes back the relation edges it added" {
    rollback_fail = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "physics.links", .run_mode = .fixed_with_parent, .transactional = true });
    const child = app.subApp(id).?;
    try child.world.relations.register(ProbeLink, &child.world);
    try child.addSystem(.{ .name = "probe.connect", .stage = .fixed_update, .run = probeConnectSystem });
    try child.addSystem(.{ .name = "rollback.fail", .stage = .fixed_update, .run = rollbackFailSystem, .after = &.{"probe.connect"} });
    probe_source = try child.world.spawn();
    probe_added = try child.world.spawn();

    rollback_fail = true;
    defer rollback_fail = false;
    try testing.expectError(error.RollbackProbeFailed, app.tick(parent_fixed_step));
    try testing.expectEqual(@as(usize, 0), try child.world.relations.count(ProbeLink));
    try testing.expect(!(try child.world.relations.contains(ProbeLink, probe_source, probe_added)));

    // A later step that completes adds the edge for real.
    rollback_fail = false;
    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(usize, 1), try child.world.relations.count(ProbeLink));
    try testing.expect(try child.world.relations.contains(ProbeLink, probe_source, probe_added));
}

test "a failing manual tick restores the child world the same way" {
    rollback_fail = false;
    rollback_despawn_victim = false;
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    const id = try app.createSubApp(.{ .name = "tool.rollback", .run_mode = .manual, .transactional = true });
    const child = app.subApp(id).?;
    try child.addSystem(.{ .name = "rollback.write", .stage = .update, .run = rollbackWriteSystem });
    try child.addSystem(.{ .name = "rollback.fail", .stage = .update, .run = rollbackFailSystem, .after = &.{"rollback.write"} });
    child_tally_entity = try child.world.spawn();
    try child.world.set(child_tally_entity, Tally, .{ .value = 1 });

    try app.tickSubApp(id, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 101), child.world.getConst(child_tally_entity, Tally).?.value);

    rollback_fail = true;
    defer rollback_fail = false;
    try testing.expectError(error.RollbackProbeFailed, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectEqual(@as(u32, 101), child.world.getConst(child_tally_entity, Tally).?.value);
    try testing.expectEqual(@as(usize, 2), liveCount(&child.world));
}

// ---- A04 nested runs: a running child asks the app for another run, and every such call is refused ----------------

var nested_sibling: engine.SubAppId = .{ .index = 0, .generation = 0 };
var nested_tick_result: anyerror!void = {};
var nested_extract_result: anyerror!void = {};
var nested_frame_result: anyerror!void = {};
var nested_fixed_result: anyerror!void = {};

// Runs inside the outer child's tick. Each call is one kind of nested run, and each result is recorded for the test.
fn nestedRunSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    nested_tick_result = test_app.?.tickSubApp(nested_sibling, 1.0 / 60.0);
    nested_extract_result = test_app.?.extractSubApp(nested_sibling);
    nested_frame_result = test_app.?.tick(1.0 / 60.0);
    nested_fixed_result = test_app.?.tickFixed();
}

fn noopSiblingExtract(parent: engine.SubAppParentView, staging: *engine.commands.CommandBuffer) !void {
    _ = parent;
    _ = staging;
}

test "A04 a nested run is refused: a running child cannot start a sibling tick or extract, or a parent frame or fixed step" {
    child_runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const outer = try app.createSubApp(.{ .name = "nested.outer" });
    const sibling = try app.createSubApp(.{ .name = "nested.sibling" });
    try app.setSubAppExtractor(sibling, noopSiblingExtract);
    try app.subApp(sibling).?.addSystem(.{ .name = "nested.sibling.count", .stage = .update, .run = countingSystem });
    try app.subApp(outer).?.addSystem(.{ .name = "nested.outer.run", .stage = .update, .run = nestedRunSystem });
    nested_sibling = sibling;

    try app.tickSubApp(outer, 1.0 / 60.0);
    try testing.expectError(error.SubAppBusy, nested_tick_result);
    try testing.expectError(error.SubAppBusy, nested_extract_result);
    try testing.expectError(error.SubAppBusy, nested_frame_result);
    try testing.expectError(error.SubAppBusy, nested_fixed_result);
    // The refused calls changed nothing: the sibling's system never ran, and the app did not leave `initialized`.
    try testing.expectEqual(@as(u32, 0), child_runs);
    try testing.expect(app.state == .initialized);

    // Once the outer tick has returned, the host may run the sibling and the frame again.
    try app.tickSubApp(sibling, 1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), child_runs);
    try app.extractSubApp(sibling);
    try app.tick(1.0 / 60.0);
    try testing.expect(app.state == .running);
}

// ---- ZG-001 / ZG-002 regression tests: reentrant shutdown and slot reallocation during callbacks ----------

var shutdown_reentry_runs: u32 = 0;
var shutdown_remove_result: anyerror!void = {};
var shutdown_tick_sub_result: anyerror!void = {};
var shutdown_lease_result: anyerror!engine.SubAppLeaseId = error.NotRun;
var shutdown_parent_tick_result: anyerror!void = {};
var shutdown_try_shutdown_result: anyerror!void = {};

fn reentrantShutdownRemoveSystem(ctx: *engine.SystemContext) !void {
    _ = ctx;
    shutdown_reentry_runs += 1;
    shutdown_remove_result = test_app.?.removeSubApp(self_id);
    shutdown_tick_sub_result = test_app.?.tickSubApp(self_id, 1.0 / 60.0);
    shutdown_lease_result = test_app.?.leaseResourceToSubApp(self_id, Marker, .read_only_snapshot);
    shutdown_parent_tick_result = test_app.?.tick(1.0 / 60.0);
    shutdown_try_shutdown_result = test_app.?.tryShutdown();
}

test "ZG-001 reentrant removeSubApp during shutdown does not double-free or re-destroy" {
    shutdown_reentry_runs = 0;
    shutdown_remove_result = {};
    shutdown_tick_sub_result = {};
    shutdown_lease_result = error.NotRun;
    shutdown_parent_tick_result = {};
    shutdown_try_shutdown_result = {};

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Marker, .{ .value = 42 });
    try app.initialize();
    test_app = &app;
    defer test_app = null;

    const id = try app.createSubApp(.{ .name = "shutdown.reentry" });
    self_id = id;
    try app.subApp(id).?.addSystem(.{ .name = "shutdown.reenter", .stage = .shutdown, .run = reentrantShutdownRemoveSystem });
    try app.tickSubApp(id, 1.0 / 60.0);

    try app.removeSubApp(id);
    try testing.expectEqual(@as(u32, 1), shutdown_reentry_runs);
    try testing.expectError(error.StaleSubAppId, shutdown_remove_result);
    try testing.expectError(error.StaleSubAppId, shutdown_tick_sub_result);
    try testing.expectError(error.StaleSubAppId, shutdown_lease_result);
    try testing.expectError(error.SubAppBusy, shutdown_parent_tick_result);
    try testing.expectError(error.SubAppBusy, shutdown_try_shutdown_result);
    try testing.expect(app.subApp(id) == null);
}

const RelocatingAllocator = struct {
    backing: std.mem.Allocator,

    fn allocator(self: *RelocatingAllocator) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &vtable,
        };
    }

    const vtable: std.mem.Allocator.VTable = .{
        .alloc = alloc,
        .resize = resize,
        .remap = remap,
        .free = free,
    };

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *RelocatingAllocator = @ptrCast(@alignCast(ctx));
        return self.backing.rawAlloc(len, alignment, ret_addr);
    }

    fn resize(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) bool {
        return false;
    }

    fn remap(_: *anyopaque, _: []u8, _: std.mem.Alignment, _: usize, _: usize) ?[*]u8 {
        return null;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *RelocatingAllocator = @ptrCast(@alignCast(ctx));
        self.backing.rawFree(memory, alignment, ret_addr);
    }
};

var first_fixed_runs: u32 = 0;
var second_fixed_runs: u32 = 0;
var spawned_fixed_runs: u32 = 0;
var spawn_children_armed: bool = false;

fn countSpawnedFixed(ctx: *engine.SystemContext) !void {
    _ = ctx;
    spawned_fixed_runs += 1;
}

fn spawnChildrenInFixedStep(ctx: *engine.SystemContext) !void {
    _ = ctx;
    first_fixed_runs += 1;
    if (!spawn_children_armed) return;
    spawn_children_armed = false;
    for (0..32) |i| {
        const child_id = try test_app.?.createSubApp(.{ .name = "spawned.fixed", .run_mode = .fixed_with_parent });
        if (i == 0) {
            try test_app.?.subApp(child_id).?.addSystem(.{ .name = "spawned.count", .stage = .fixed_update, .run = countSpawnedFixed });
        }
    }
}

fn countSecondFixed(ctx: *engine.SystemContext) !void {
    _ = ctx;
    second_fixed_runs += 1;
}

test "ZG-002 creating sub-apps during fixed step reallocates slots safely and defers new children to next step" {
    first_fixed_runs = 0;
    second_fixed_runs = 0;
    spawned_fixed_runs = 0;
    spawn_children_armed = true;

    var relocating = RelocatingAllocator{ .backing = testing.allocator };
    var app = engine.App.init(relocating.allocator(), .{ .fixed_dt = parent_fixed_step });
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const first = try app.createSubApp(.{ .name = "fixed.first", .run_mode = .fixed_with_parent });
    const second = try app.createSubApp(.{ .name = "fixed.second", .run_mode = .fixed_with_parent });
    try app.subApp(first).?.addSystem(.{ .name = "first.spawn", .stage = .fixed_update, .run = spawnChildrenInFixedStep });
    try app.subApp(second).?.addSystem(.{ .name = "second.count", .stage = .fixed_update, .run = countSecondFixed });

    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 1), first_fixed_runs);
    try testing.expectEqual(@as(u32, 1), second_fixed_runs);
    try testing.expectEqual(@as(u32, 0), spawned_fixed_runs);

    try app.tick(parent_fixed_step);
    try testing.expectEqual(@as(u32, 2), first_fixed_runs);
    try testing.expectEqual(@as(u32, 2), second_fixed_runs);
    try testing.expectEqual(@as(u32, 1), spawned_fixed_runs);
}

var second_shutdown_runs: u32 = 0;
var shutdown_reused_slot_child: ?engine.SubAppId = null;

fn createInShutdownAfterSlotRetired(ctx: *engine.SystemContext) !void {
    _ = ctx;
    shutdown_reused_slot_child = try test_app.?.createSubApp(.{ .name = "shutdown.reused.slot" });
}

fn spawnChildrenInShutdown(ctx: *engine.SystemContext) !void {
    _ = ctx;
    for (0..16) |_| {
        _ = try test_app.?.createSubApp(.{ .name = "spawned.shutdown" });
    }
}

fn countSecondShutdown(ctx: *engine.SystemContext) !void {
    _ = ctx;
    second_shutdown_runs += 1;
}

test "ZG-002 creating sub-apps during shutdown reallocates slots safely in destroyAll" {
    second_shutdown_runs = 0;
    var relocating = RelocatingAllocator{ .backing = testing.allocator };
    var app = engine.App.init(relocating.allocator(), .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    const first = try app.createSubApp(.{ .name = "shutdown.first" });
    const second = try app.createSubApp(.{ .name = "shutdown.second" });
    try app.subApp(first).?.addSystem(.{ .name = "first.shutdown", .stage = .shutdown, .run = spawnChildrenInShutdown });
    try app.subApp(second).?.addSystem(.{ .name = "second.shutdown", .stage = .shutdown, .run = countSecondShutdown });
    try app.tickSubApp(first, 1.0 / 60.0);
    try app.tickSubApp(second, 1.0 / 60.0);

    try app.tryShutdown();
    try testing.expectEqual(@as(u32, 1), second_shutdown_runs);
    try testing.expect(app.subApp(first) == null);
    try testing.expect(app.subApp(second) == null);
}

test "destroyAll revisits reused slots created from a later child's shutdown callback" {
    shutdown_reused_slot_child = null;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    test_app = &app;
    defer test_app = null;

    _ = try app.createSubApp(.{ .name = "first" });
    const callback_child = try app.createSubApp(.{ .name = "callback" });
    try app.subApp(callback_child).?.addSystem(.{ .name = "create.reused.slot", .stage = .shutdown, .run = createInShutdownAfterSlotRetired });
    try app.tickSubApp(callback_child, 1.0 / 60.0);

    try app.tryShutdown();
    const created = shutdown_reused_slot_child orelse return error.TestExpectedEqual;
    try testing.expect(app.subApp(created) == null);
    for (app.sub_apps.slots.items) |slot| try testing.expect(slot.child == null);
}
