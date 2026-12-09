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
