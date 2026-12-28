//! Focused tests for typed observers and message queues.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const observers = engine.observers;

const Notice = struct { value: u32 };
const OtherNotice = struct { value: u32 };

const Recorder = struct {
    order: [16]u32 = undefined,
    len: usize = 0,

    fn append(self: *@This(), value: u32) void {
        self.order[self.len] = value;
        self.len += 1;
    }
};

fn recordNotice(ctx: *observers.ObserverContext, event: *const Notice) anyerror!void {
    const recorder: *Recorder = @ptrCast(@alignCast(ctx.user_data.?));
    recorder.append(event.value);
}

test "typed observers execute in registration order and unsubscribe by owner" {
    var registry = observers.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    var recorder = Recorder{};
    _ = try registry.subscribe(Notice, 7, recordNotice, &recorder);
    _ = try registry.subscribe(Notice, 0, recordNotice, &recorder);
    _ = try registry.subscribe(OtherNotice, 7, struct {
        fn run(ctx: *observers.ObserverContext, event: *const OtherNotice) anyerror!void {
            const r: *Recorder = @ptrCast(@alignCast(ctx.user_data.?));
            r.append(event.value);
        }
    }.run, &recorder);

    try testing.expectEqual(@as(usize, 2), try registry.trigger(Notice, &.{ .value = 1 }));
    try testing.expectEqualSlices(u32, &.{ 1, 1 }, recorder.order[0..recorder.len]);
    try testing.expectEqual(@as(usize, 2), registry.unsubscribeByOwner(7));
    try testing.expectEqual(@as(usize, 0), registry.unsubscribeByOwner(0));
    recorder.len = 0;
    try testing.expectEqual(@as(usize, 1), try registry.trigger(Notice, &.{ .value = 2 }));
    try testing.expectEqualSlices(u32, &.{2}, recorder.order[0..recorder.len]);
    try testing.expectEqual(@as(usize, 0), try registry.trigger(OtherNotice, &.{ .value = 3 }));
}

const NestedState = struct {
    recorder: Recorder = .{},
    second_id: observers.ObserverId = 0,
    nested_once: bool = false,
};

fn addDuringNestedDispatch(ctx: *observers.ObserverContext, event: *const Notice) anyerror!void {
    const state: *NestedState = @ptrCast(@alignCast(ctx.user_data.?));
    state.recorder.append(1);
    if (state.nested_once) return;
    state.nested_once = true;
    _ = try ctx.registry.subscribe(Notice, 30, recordNestedAdded, state);
    _ = ctx.registry.unsubscribe(state.second_id);
    _ = try ctx.registry.trigger(Notice, event);
}

fn recordNestedAdded(ctx: *observers.ObserverContext, _: *const Notice) anyerror!void {
    const state: *NestedState = @ptrCast(@alignCast(ctx.user_data.?));
    state.recorder.append(3);
}

fn recordNestedSecond(ctx: *observers.ObserverContext, _: *const Notice) anyerror!void {
    const state: *NestedState = @ptrCast(@alignCast(ctx.user_data.?));
    state.recorder.append(2);
}

test "subscribe and unsubscribe during nested dispatch are deferred safely" {
    var registry = observers.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    var state = NestedState{};
    _ = try registry.subscribe(Notice, 10, addDuringNestedDispatch, &state);
    state.second_id = try registry.subscribe(Notice, 20, recordNestedSecond, &state);

    const notice = Notice{ .value = 4 };
    try testing.expectEqual(@as(usize, 1), try registry.trigger(Notice, &notice));
    try testing.expectEqualSlices(u32, &.{ 1, 1, 3 }, state.recorder.order[0..state.recorder.len]);

    state.recorder.len = 0;
    try testing.expectEqual(@as(usize, 2), try registry.trigger(Notice, &notice));
    try testing.expectEqualSlices(u32, &.{ 1, 3 }, state.recorder.order[0..state.recorder.len]);
}

fn failAfterSelfUnsubscribe(ctx: *observers.ObserverContext, _: *const Notice) anyerror!void {
    _ = ctx.unsubscribeSelf();
    return error.ObserverCallbackFailed;
}

test "observer callback errors still sweep deferred removals" {
    var registry = observers.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    _ = try registry.subscribe(Notice, 1, failAfterSelfUnsubscribe, null);
    const notice = Notice{ .value = 1 };
    try testing.expectError(error.ObserverCallbackFailed, registry.trigger(Notice, &notice));
    try testing.expectEqual(@as(usize, 0), try registry.trigger(Notice, &notice));
}

fn closeRegistryFromObserver(ctx: *observers.ObserverContext, _: *const Notice) anyerror!void {
    ctx.registry.deinit();
}

fn unreachableAfterRegistryClose(_: *observers.ObserverContext, _: *const Notice) anyerror!void {
    return error.ObserverRanAfterClose;
}

test "registry deinit during dispatch delays freeing until callbacks unwind" {
    var registry = observers.ObserverRegistry.init(testing.allocator);
    _ = try registry.subscribe(Notice, 1, closeRegistryFromObserver, null);
    _ = try registry.subscribe(Notice, 2, unreachableAfterRegistryClose, null);
    const notice = Notice{ .value = 1 };
    try testing.expectEqual(@as(usize, 1), try registry.trigger(Notice, &notice));
    try testing.expectError(error.ObserverRegistryClosed, registry.trigger(Notice, &notice));
    registry.deinit();
}

test "message readers keep independent cursors and report drop-oldest loss" {
    var queue = try observers.MessageQueue(u32).init(testing.allocator, 3, .drop_oldest);
    defer queue.deinit();
    var slow = queue.reader(.oldest);
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(10));
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(20));
    const fast = queue.reader(.future);
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(30));
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(40));

    const first = slow.next().?;
    try testing.expectEqual(@as(u32, 20), first.value);
    try testing.expectEqual(@as(u64, 1), first.missed_before);
    try testing.expectEqual(@as(u32, 30), slow.next().?.value);
    try testing.expectEqual(@as(u32, 40), slow.next().?.value);
    try testing.expect(slow.next() == null);
    var future_reader = fast;
    try testing.expectEqual(@as(u32, 30), future_reader.next().?.value);
    try testing.expectEqual(@as(u32, 40), future_reader.next().?.value);
    try testing.expect(future_reader.next() == null);
    try testing.expectEqual(@as(usize, 3), queue.count());
    try testing.expectEqual(@as(u64, 1), queue.dropped_messages);
}

test "drop-newest keeps accepted message sequences contiguous" {
    var queue = try observers.MessageQueue(u32).init(testing.allocator, 2, .drop_newest);
    defer queue.deinit();
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(1));
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(2));
    try testing.expectEqual(observers.MessagePublishResult.dropped, try queue.publish(3));
    var reader = queue.reader(.oldest);
    const first = reader.next().?;
    const second = reader.next().?;
    try testing.expectEqual(@as(u64, 1), first.sequence);
    try testing.expectEqual(@as(u64, 2), second.sequence);
    try testing.expectEqual(@as(u32, 1), first.value);
    try testing.expectEqual(@as(u32, 2), second.value);
    try testing.expect(reader.next() == null);
    try testing.expectEqual(@as(u64, 3), queue.total_published);
    try testing.expectEqual(@as(u64, 1), queue.dropped_messages);
}

test "drop-newest queue can reclaim consumed messages and accept later publishes" {
    var queue = try observers.MessageQueue(u32).init(testing.allocator, 2, .drop_newest);
    defer queue.deinit();
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(1));
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(2));
    var reader = queue.reader(.oldest);
    try testing.expectEqual(@as(u32, 1), reader.next().?.value);
    try testing.expectEqual(@as(u32, 2), reader.next().?.value);
    try testing.expectEqual(@as(usize, 2), try queue.discardConsumed(&reader));
    try testing.expectEqual(observers.MessagePublishResult.queued, try queue.publish(3));
    try testing.expectEqual(@as(u32, 3), reader.next().?.value);
}

test "zero-capacity message queues deterministically drop every message" {
    inline for (.{ .drop_newest, .drop_oldest }) |policy| {
        var queue = try observers.MessageQueue(u32).init(testing.allocator, 0, policy);
        defer queue.deinit();
        var reader = queue.reader(.oldest);
        try testing.expectEqual(observers.MessagePublishResult.dropped, try queue.publish(7));
        try testing.expectEqual(@as(u64, 1), queue.total_published);
        try testing.expectEqual(@as(u64, 1), queue.dropped_messages);
        try testing.expect(reader.next() == null);
    }
}

test "typed message queues can use App resource lifecycle ownership" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    var queue = try engine.MessageQueue(u32).init(testing.allocator, 2, .drop_oldest);
    try testing.expectEqual(engine.MessagePublishResult.queued, try queue.publish(9));
    try app.resources.insert(engine.MessageQueue(u32), queue);
    var reader = app.resources.get(engine.MessageQueue(u32)).?.reader(.oldest);
    try testing.expectEqual(@as(u32, 9), reader.next().?.value);
}

const RuntimeHealth = struct { value: i32 = 0 };
const RuntimeHit = struct { target: engine.EntityHandle, delta: i32 };
const RuntimeHitRequest = struct { hit: RuntimeHit };

const RuntimeObserverState = struct { calls: u32 = 0 };
var runtime_event_count: u32 = 0;

fn applyRuntimeHit(ctx: *engine.ObserverContext, hit: *const RuntimeHit) anyerror!void {
    if (ctx.runtime.world == null or ctx.runtime.commands == null or ctx.runtime.events == null or ctx.runtime.resources == null) {
        return error.ObserverRuntimeContextMissing;
    }
    if (ctx.runtime.tick == 0) return error.ObserverSystemTickMissing;
    const state: *RuntimeObserverState = @ptrCast(@alignCast(ctx.user_data.?));
    const health = ctx.get(hit.target, RuntimeHealth) orelse return error.ObserverTargetMissing;
    health.value += hit.delta;
    state.calls += 1;
    try ctx.runtime.events.?.post(.{
        .name = "tests.observer.hit",
        .payload = "observer",
        .entity_handle = hit.target.toU64(),
    });
    try ctx.runtime.commands.?.emit(.{
        .name = "tests.observer.command",
        .payload = "command",
        .entity_handle = hit.target.toU64(),
    });
}

fn countRuntimeEvent(_: ?*anyopaque, event: engine.EventEnvelope) void {
    if (std.mem.eql(u8, event.name, "tests.observer.hit") or std.mem.eql(u8, event.name, "tests.observer.command")) {
        runtime_event_count += 1;
    }
}

fn triggerRuntimeHit(ctx: *engine.SystemContext) !void {
    const request = ctx.resources.get(RuntimeHitRequest) orelse return error.ObserverRequestMissing;
    _ = try ctx.triggerObserver(RuntimeHit, &request.hit);
}

var owned_observer_calls: u32 = 0;
fn countOwnedObserver(_: *engine.ObserverContext, _: *const RuntimeHit) anyerror!void {
    owned_observer_calls += 1;
}

test "App observers receive runtime context and preserve plugin owner cleanup" {
    runtime_event_count = 0;
    owned_observer_calls = 0;
    const OwnedObserverPlugin = struct {
        pub const id = "tests.owned_observer_plugin";

        pub fn build(app: *engine.App) !void {
            _ = try app.addObserver(RuntimeHit, countOwnedObserver, null);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.world.enableChangeTracking(RuntimeHealth);
    const entity = try app.world.spawn();
    try app.world.set(entity, RuntimeHealth, .{ .value = 7 });
    try app.addPlugin(OwnedObserverPlugin);
    _ = try app.events.subscribe(0, "*", countRuntimeEvent, null);
    var runtime_state = RuntimeObserverState{};
    const runtime_observer = try app.addObserver(RuntimeHit, applyRuntimeHit, &runtime_state);
    try app.resources.insert(RuntimeHitRequest, .{ .hit = .{ .target = entity, .delta = 5 } });
    try app.addSystem(.{ .name = "tests.observer.trigger", .run = triggerRuntimeHit });

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(i32, 12), app.world.getConst(entity, RuntimeHealth).?.value);
    try testing.expectEqual(@as(u32, 1), runtime_state.calls);
    try testing.expectEqual(@as(u32, 1), owned_observer_calls);
    try testing.expectEqual(@as(u32, 2), runtime_event_count);

    try testing.expect(app.observers.unsubscribe(runtime_observer));
    app.shutdown();
    try testing.expectEqual(@as(usize, 0), try app.observers.trigger(RuntimeHit, &.{ .target = entity, .delta = 1 }));
    try testing.expectEqual(@as(u32, 1), owned_observer_calls);
}

var forbidden_observer_calls: u32 = 0;

fn shouldNotRunDuringParallel(ctx: *engine.ObserverContext, _: *const RuntimeHit) anyerror!void {
    _ = ctx;
    forbidden_observer_calls += 1;
}

fn triggerObserverFromWorker(ctx: *engine.SystemContext) !void {
    const hit = RuntimeHit{ .target = .invalid, .delta = 1 };
    _ = try ctx.triggerObserver(RuntimeHit, &hit);
}

fn parallelObserverNeighbor(_: *engine.SystemContext) !void {}

test "systems declaring synchronous observers stay off parallel workers" {
    forbidden_observer_calls = 0;
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    _ = try app.addObserver(RuntimeHit, shouldNotRunDuringParallel, null);
    try app.addSystem(.{
        .name = "tests.observer.worker",
        .run = triggerObserverFromWorker,
        .thread_affinity = .worker,
        .triggers_observers = true,
        .writes = &.{"tests.observer.trigger"},
    });
    try app.addSystem(.{
        .name = "tests.observer.neighbor",
        .run = parallelObserverNeighbor,
        .thread_affinity = .worker,
        .reads = &.{"tests.observer.neighbor"},
    });
    app.scheduler.setParallel(threaded.io());
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), forbidden_observer_calls);
}

const Gate = struct { open: bool };

fn gateOpen(runtime: observers.ObserverRuntimeContext, event: *const Notice) bool {
    _ = event;
    const resources = runtime.resources orelse return false;
    const gate = resources.get(Gate) orelse return false;
    return gate.open;
}

test "observer run conditions read runtime resources, and skipped observers are not counted" {
    var registry = observers.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    var resources = engine.ResourceRegistry.init(testing.allocator);
    defer resources.deinit();
    try resources.insert(Gate, .{ .open = false });
    var recorder = Recorder{};
    _ = try registry.subscribeWhen(Notice, 1, gateOpen, recordNotice, &recorder);
    _ = try registry.subscribe(Notice, 1, recordNotice, &recorder);

    const runtime = observers.ObserverRuntimeContext{ .resources = &resources };
    try testing.expectEqual(@as(usize, 1), try registry.triggerWithRuntime(Notice, &.{ .value = 4 }, runtime));
    try testing.expectEqualSlices(u32, &.{4}, recorder.order[0..recorder.len]);

    resources.get(Gate).?.open = true;
    recorder.len = 0;
    try testing.expectEqual(@as(usize, 2), try registry.triggerWithRuntime(Notice, &.{ .value = 5 }, runtime));
    try testing.expectEqualSlices(u32, &.{ 5, 5 }, recorder.order[0..recorder.len]);
}

const ChildOf = struct {};

const Walk = struct {
    set: *engine.RelationshipSet(ChildOf),
    seen: [8]u32 = undefined,
    len: usize = 0,
    stop_at: ?u32 = null,
    disconnect_parent: bool = false,
    world: *engine.World,
    parent: engine.EntityHandle = .invalid,
};

fn parentStep(ctx: ?*anyopaque, entity: engine.EntityHandle) ?engine.EntityHandle {
    const walk: *Walk = @ptrCast(@alignCast(ctx.?));
    var targets = walk.set.relatedTo(entity);
    return targets.next();
}

fn recordWalk(ctx: *observers.ObserverContext, event: *const Notice) anyerror!void {
    _ = event;
    const walk: *Walk = @ptrCast(@alignCast(ctx.user_data.?));
    walk.seen[walk.len] = ctx.entity.index;
    walk.len += 1;
    if (walk.stop_at) |stop| {
        if (ctx.entity.index == stop) ctx.stopPropagation();
    }
    if (walk.disconnect_parent and walk.len == 1) {
        _ = walk.set.disconnect(ctx.entity, walk.parent);
    }
}

test "observers propagate along a relation, stop, and keep the copied path" {
    var world = engine.World.init(testing.allocator, .{ .index = 1, .generation = 1 });
    defer world.deinit();
    var set = engine.RelationshipSet(ChildOf).init(testing.allocator);
    defer set.deinit();
    try set.attach(&world);

    const root = try world.spawn();
    const parent = try world.spawn();
    const child = try world.spawn();
    _ = try set.connect(child, parent);
    _ = try set.connect(parent, root);

    var registry = observers.ObserverRegistry.init(testing.allocator);
    defer registry.deinit();
    var walk = Walk{ .set = &set, .world = &world, .parent = parent };
    _ = try registry.subscribe(Notice, 1, recordWalk, &walk);

    _ = try registry.triggerAlong(Notice, &.{ .value = 1 }, child, parentStep, &walk, .{ .world = &world });
    try testing.expectEqualSlices(u32, &.{ child.index, parent.index, root.index }, walk.seen[0..walk.len]);

    walk.len = 0;
    walk.stop_at = parent.index;
    _ = try registry.triggerAlong(Notice, &.{ .value = 1 }, child, parentStep, &walk, .{ .world = &world });
    try testing.expectEqualSlices(u32, &.{ child.index, parent.index }, walk.seen[0..walk.len]);

    walk.len = 0;
    walk.stop_at = null;
    walk.disconnect_parent = true;
    _ = try registry.triggerAlong(Notice, &.{ .value = 1 }, child, parentStep, &walk, .{ .world = &world });
    try testing.expectEqualSlices(u32, &.{ child.index, parent.index, root.index }, walk.seen[0..walk.len]);

    _ = try set.connect(child, parent);
    _ = try set.connect(root, child);
    walk.len = 0;
    walk.disconnect_parent = false;
    _ = try registry.triggerAlong(Notice, &.{ .value = 1 }, child, parentStep, &walk, .{ .world = &world });
    try testing.expectEqual(@as(usize, 3), walk.len);

    _ = try world.despawn(parent);
    walk.len = 0;
    _ = try registry.triggerAlong(Notice, &.{ .value = 1 }, child, parentStep, &walk, .{ .world = &world });
    try testing.expect(walk.len >= 1);
    try testing.expectEqual(child.index, walk.seen[0]);
}
