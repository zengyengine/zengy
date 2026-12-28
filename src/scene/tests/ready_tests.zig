//! Tests of the per-entity `EntityReady` report of a spawned scene.
const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const testing = std.testing;

const EntityHandle = engine.EntityHandle;
const ready = scene.ready;

const Log = struct {
    seen: [16]ready.EntityReady = undefined,
    len: usize = 0,
    world: *engine.World,
    /// Every child of a reported entity must already be ready.
    children_first: bool = true,
    fail_at: ?usize = null,
    despawn: ?EntityHandle = null,

    fn observe(ctx: *engine.observers.ObserverContext, event: *const ready.EntityReady) !void {
        const self: *Log = @ptrCast(@alignCast(ctx.user_data.?));
        var children = scene.graph.children(self.world, event.entity);
        while (children.next()) |child| {
            if (!self.world.has(child, ready.Ready)) self.children_first = false;
        }
        self.seen[self.len] = event.*;
        self.len += 1;
        if (self.despawn) |victim| {
            self.despawn = null;
            _ = try self.world.despawn(victim);
        }
        if (self.fail_at == self.len) return error.ObserverFailed;
    }
};

const Fixture = struct {
    world: engine.World,
    observers: engine.observers.ObserverRegistry,
    log: Log,
    root: EntityHandle,
    arm: EntityHandle,
    hand: EntityHandle,
    leg: EntityHandle,

    fn init(self: *Fixture) !void {
        self.world = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
        self.observers = engine.observers.ObserverRegistry.init(testing.allocator);
        self.log = .{ .world = &self.world };
        _ = try self.observers.subscribe(ready.EntityReady, 0, Log.observe, &self.log);
        self.root = try self.world.spawn();
        self.arm = try self.world.spawn();
        self.hand = try self.world.spawn();
        self.leg = try self.world.spawn();
        try scene.graph.reparent(&self.world, self.arm, self.root, .{});
        try scene.graph.reparent(&self.world, self.hand, self.arm, .{});
        try scene.graph.reparent(&self.world, self.leg, self.root, .{});
    }

    fn deinit(self: *Fixture) void {
        self.observers.deinit();
        self.world.deinit();
    }

    fn announce(self: *Fixture, entities: []const EntityHandle) !usize {
        return ready.announce(testing.allocator, &self.world, entities, &self.observers, .{});
    }
};

test "children are ready before their parents and siblings keep their order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try testing.expectEqual(@as(usize, 4), try f.announce(&.{ f.root, f.arm, f.hand, f.leg, f.arm }));
    const expected = [_]EntityHandle{ f.hand, f.arm, f.leg, f.root };
    for (expected, f.log.seen[0..4]) |entity, event| try testing.expectEqual(entity, event.entity);
    try testing.expect(f.log.children_first);
    try testing.expectEqual(f.arm, f.log.seen[0].parent.?);
    try testing.expectEqual(@as(?EntityHandle, null), f.log.seen[3].parent);
}

test "a second call reports only what was added" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const all = [_]EntityHandle{ f.root, f.arm, f.hand, f.leg };
    _ = try f.announce(&all);
    try testing.expectEqual(@as(usize, 0), try f.announce(&all));
    const added = try f.world.spawn();
    try scene.graph.reparent(&f.world, added, f.arm, .{});
    try testing.expectEqual(@as(usize, 1), try f.announce(&(all ++ .{added})));
    try testing.expectEqual(added, f.log.seen[4].entity);
}

test "an entity that an observer despawns is not reported" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.log.despawn = f.leg;
    try testing.expectEqual(@as(usize, 3), try f.announce(&.{ f.root, f.arm, f.hand, f.leg }));
    try testing.expect(!f.world.isAlive(f.leg));
}

test "after an observer error the next call goes on with the rest" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const all = [_]EntityHandle{ f.root, f.arm, f.hand, f.leg };
    f.log.fail_at = 2;
    try testing.expectError(error.ObserverFailed, f.announce(&all));
    try testing.expectEqual(@as(usize, 2), try f.announce(&all));
    try testing.expectEqual(f.root, f.log.seen[3].entity);
}

test "a composition instance reports its nodes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var definition = blk: {
        var builder = try scene.composition.Builder.init(testing.allocator, "Pair");
        defer builder.deinit();
        const base = try builder.entity("base", null);
        _ = try builder.entity("top", base);
        break :blk try builder.finish();
    };
    defer definition.deinit();
    const catalog: scene.composition.Catalog = .{};
    var instance = try scene.composition.instantiate(testing.allocator, &f.world, &f.world.relations, &catalog, &definition);
    defer instance.deinit();
    try testing.expectEqual(@as(usize, 2), try instance.announceReady(&f.world, &f.observers, .{}));
    try testing.expectEqual(instance.find("top").?, f.log.seen[0].entity);
    try testing.expectEqual(instance.find("base").?, f.log.seen[1].entity);
    try instance.despawn(&f.world);
    try testing.expectEqual(@as(usize, 0), try instance.announceReady(&f.world, &f.observers, .{}));
}

test "ready orchestration waits for declared dependencies and does not need a GPU" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    const parent = try world.spawn();
    const child = try world.spawn();

    const Probe = struct {
        child_ready: bool = false,
        fn isReady(ctx: ?*anyopaque, uri: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, uri, "memory://door.png")) return self.child_ready;
            return true;
        }
    };
    var probe: Probe = .{};
    const waits = [_]ready.ReadyWait{
        .{ .entity = parent },
        .{ .entity = child, .dependencies = &.{"memory://door.png"} },
    };
    try testing.expectEqual(@as(usize, 1), try ready.announceWhenReady(testing.allocator, &world, &waits, .{ .ctx = &probe, .is_ready = Probe.isReady }, null, .{}));
    try testing.expect(world.has(parent, ready.Ready));
    try testing.expect(!world.has(child, ready.Ready));

    probe.child_ready = true;
    try testing.expectEqual(@as(usize, 1), try ready.announceWhenReady(testing.allocator, &world, &waits, .{ .ctx = &probe, .is_ready = Probe.isReady }, null, .{}));
    try testing.expect(world.has(child, ready.Ready));
}

test "ready orchestration delays a child texture, survives an observer failure, and does not announce twice" {
    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    var observers = engine.observers.ObserverRegistry.init(testing.allocator);
    defer observers.deinit();
    const parent = try world.spawn();
    const child = try world.spawn();

    const Probe = struct {
        child_ready: bool = false,
        fn isReady(ctx: ?*anyopaque, uri: []const u8) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (std.mem.eql(u8, uri, "memory://child.png")) return self.child_ready;
            return true;
        }
    };
    const ReadyLog = struct {
        seen: usize = 0,
        fail_once: bool = true,
        fn observe(ctx: *engine.observers.ObserverContext, _: *const ready.EntityReady) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx.user_data.?));
            self.seen += 1;
            if (self.fail_once) {
                self.fail_once = false;
                return error.ObserverFailed;
            }
        }
    };
    var probe: Probe = .{};
    var log: ReadyLog = .{};
    _ = try observers.subscribe(ready.EntityReady, 0, ReadyLog.observe, &log);
    const waits = [_]ready.ReadyWait{
        .{ .entity = parent },
        .{ .entity = child, .dependencies = &.{"memory://child.png"} },
    };

    // The child texture is still missing, so only the parent is announced, and that observer fails.
    try testing.expectError(error.ObserverFailed, ready.announceWhenReady(testing.allocator, &world, &waits, .{ .ctx = &probe, .is_ready = Probe.isReady }, &observers, .{}));
    try testing.expect(world.has(parent, ready.Ready));
    try testing.expect(!world.has(child, ready.Ready));
    try testing.expectEqual(@as(usize, 1), log.seen);

    probe.child_ready = true;
    try testing.expectEqual(@as(usize, 1), try ready.announceWhenReady(testing.allocator, &world, &waits, .{ .ctx = &probe, .is_ready = Probe.isReady }, &observers, .{}));
    try testing.expect(world.has(child, ready.Ready));
    try testing.expectEqual(@as(usize, 2), log.seen);

    try testing.expectEqual(@as(usize, 0), try ready.announceWhenReady(testing.allocator, &world, &waits, .{ .ctx = &probe, .is_ready = Probe.isReady }, &observers, .{}));
    try testing.expectEqual(@as(usize, 2), log.seen);
}
