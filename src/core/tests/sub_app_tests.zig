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
    try app.removeSubApp(id);
    try testing.expect(app.subApp(id) == null);
    try testing.expectError(error.StaleSubAppId, app.tickSubApp(id, 1.0 / 60.0));
    try testing.expectError(error.StaleSubAppId, app.extractSubApp(id));
    try testing.expectError(error.StaleSubAppId, app.setSubAppExtractor(id, copyMarker));
    try testing.expectError(error.StaleSubAppId, app.removeSubApp(id));

    const next = try app.createSubApp(.{ .name = "next" });
    try testing.expect(next.index != id.index);
    try testing.expect(app.subApp(id) == null);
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
    owner_result = test_app.?.sub_apps.removeOwnedBy(test_owner);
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
