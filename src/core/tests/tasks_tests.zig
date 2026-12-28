const std = @import("std");
const engine = @import("engine");
const tasks = engine.tasks;
const testing = std.testing;

const SelfWaitContext = struct {
    pool: *tasks.TaskPool,
    group: tasks.TaskGroup,
    handle: *?tasks.TaskHandle(void),
    handle_error: ?anyerror = null,
    group_error: ?anyerror = null,
    idle_error: ?anyerror = null,
    shutdown_error: ?anyerror = null,
    deinit_error: ?anyerror = null,

    fn run(self: *SelfWaitContext, _: tasks.CancellationToken, _: std.Io) anyerror!void {
        self.handle_error = if (self.handle.*.?.wait()) |_| null else |err| err;
        self.group_error = if (self.pool.tryCancelAndWaitGroup(self.group)) |_| null else |err| err;
        self.idle_error = if (self.pool.waitIdle()) |_| null else |err| err;
        self.shutdown_error = if (self.pool.shutdown(.drain)) |_| null else |err| err;
        self.deinit_error = if (self.pool.tryDeinit()) |_| null else |err| err;
    }
};

test "task callbacks reject self, group, idle, and pool shutdown waits" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    errdefer pool.deinit();
    const group = try pool.createGroup();
    var handle: ?tasks.TaskHandle(void) = null;
    var context = SelfWaitContext{ .pool = &pool, .group = group, .handle = &handle };
    handle = try pool.submit(void, &context, SelfWaitContext.run, .{ .group = group }, null);

    _ = try pool.runOne();

    try testing.expectEqual(error.TaskSelfWait, context.handle_error.?);
    try testing.expectEqual(error.TaskPoolSelfWait, context.group_error.?);
    try testing.expectEqual(error.TaskPoolSelfWait, context.idle_error.?);
    try testing.expectEqual(error.TaskPoolSelfWait, context.shutdown_error.?);
    try testing.expectEqual(error.TaskPoolSelfWait, context.deinit_error.?);
    try testing.expectEqual(tasks.TaskState.succeeded, handle.?.state());
    try handle.?.deinit();
    try pool.tryDeinit();
}

const Count = struct { value: u32 = 0 };
const CountQuery = engine.world.Query(.{ .write = .{Count} });

fn multiply(value: u32, token: tasks.CancellationToken, _: std.Io) anyerror!u32 {
    if (token.isCancelled()) return error.Canceled;
    return value * 3;
}

const Order = struct {
    values: *std.ArrayList(u32),
    value: u32,
};

fn appendOrder(order: Order, token: tasks.CancellationToken, _: std.Io) anyerror!u32 {
    if (token.isCancelled()) return error.Canceled;
    try order.values.append(testing.allocator, order.value);
    return order.value;
}

fn failTask(_: void, _: tasks.CancellationToken, _: std.Io) anyerror!u32 {
    return error.ExpectedFailure;
}

fn doNothing(_: void, token: tasks.CancellationToken, _: std.Io) anyerror!void {
    if (token.isCancelled()) return error.Canceled;
}

const OwnedBytes = struct { bytes: []u8 };

fn createOwnedBytes(allocator: std.mem.Allocator, _: tasks.CancellationToken, _: std.Io) anyerror!OwnedBytes {
    return .{ .bytes = try allocator.dupe(u8, "owned task output") };
}

fn freeOwnedBytes(allocator: std.mem.Allocator, result: *OwnedBytes) void {
    allocator.free(result.bytes);
}

const CancellationProbe = struct { started: std.atomic.Value(bool) = .init(false) };

fn waitForGroupCancellation(probe: *CancellationProbe, token: tasks.CancellationToken, _: std.Io) anyerror!u32 {
    probe.started.store(true, .release);
    while (!token.isCancelled()) std.atomic.spinLoopHint();
    return error.Canceled;
}

fn incrementCount(_: void, row: CountQuery.Row) anyerror!void {
    row.write(Count).value += 1;
}

test "manual task pool is deterministic, bounded, prioritized, and typed" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{ .queue_capacity = 3 });
    defer pool.deinit();
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(testing.allocator);

    var first = try pool.submit(u32, Order{ .values = &order, .value = 1 }, appendOrder, .{}, null);
    var second = try pool.submit(u32, Order{ .values = &order, .value = 2 }, appendOrder, .{}, null);
    var high = try pool.submit(u32, Order{ .values = &order, .value = 3 }, appendOrder, .{ .priority = .high }, null);
    try testing.expectError(error.QueueFull, pool.submit(u32, Order{ .values = &order, .value = 4 }, appendOrder, .{}, null));

    try testing.expectEqual(@as(usize, 3), try pool.runPending());
    try testing.expectEqualSlices(u32, &.{ 3, 1, 2 }, order.items);
    try testing.expectEqual(@as(u32, 3), try high.take());
    try testing.expectEqual(@as(u32, 1), try first.take());
    try testing.expectEqual(@as(u32, 2), try second.take());
    try testing.expectError(error.ResultAlreadyTaken, first.take());
    try first.deinit();
    try second.deinit();
    try high.deinit();
}

test "task groups and individual cancellation are cooperative in manual mode" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{ .queue_capacity = 4 });
    defer pool.deinit();
    const group = try pool.createGroup();
    var grouped = try pool.submit(u32, @as(u32, 9), multiply, .{ .group = group }, null);
    var individual = try pool.submit(u32, @as(u32, 7), multiply, .{}, null);
    try testing.expect(individual.cancel());
    try testing.expectEqual(@as(usize, 1), pool.cancelGroup(group));
    _ = try pool.runPending();
    try testing.expectError(error.Canceled, grouped.take());
    try testing.expectError(error.Canceled, individual.take());
    try testing.expect(!individual.cancel());
    try grouped.deinit();
    try individual.deinit();
}

test "task failures and void results propagate through typed handles" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var failed = try pool.submit(u32, {}, failTask, .{}, null);
    var done = try pool.submit(void, {}, doNothing, .{}, null);
    _ = try pool.runPending();
    try testing.expectError(error.ExpectedFailure, failed.take());
    try done.take();
    try failed.deinit();
    try done.deinit();
}

test "unconsumed owned results are destroyed with their task handle" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var task = try pool.submit(OwnedBytes, testing.allocator, createOwnedBytes, .{}, freeOwnedBytes);
    _ = try pool.runPending();
    try task.wait();
    try task.deinit();
}

test "task capacity bounds retained results and handle release is reusable" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{
        .queue_capacity = 4,
        .task_capacity = 2,
    });
    defer pool.deinit();
    var first = try pool.submit(u32, @as(u32, 1), multiply, .{}, null);
    var second = try pool.submit(u32, @as(u32, 2), multiply, .{}, null);
    _ = try pool.runPending();
    try testing.expectError(error.TaskCapacityFull, pool.submit(u32, @as(u32, 3), multiply, .{}, null));
    try first.deinit();
    var third = try pool.submit(u32, @as(u32, 3), multiply, .{}, null);
    _ = try pool.runPending();
    try testing.expectEqual(@as(u32, 6), try second.take());
    try testing.expectEqual(@as(u32, 9), try third.take());
    try second.deinit();
    try third.deinit();
}

test "cancel-pending shutdown completes queued handles without running callbacks" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{ .queue_capacity = 2 });
    var task = try pool.submit(u32, @as(u32, 5), multiply, .{}, null);
    try pool.shutdown(.cancel_pending);
    try testing.expectEqual(tasks.TaskState.cancelled, task.state());
    try testing.expectError(error.Canceled, task.take());
    try task.deinit();
    pool.deinit();
}

test "cancelAndWaitGroup permanently closes a group to future submissions" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{ .queue_capacity = 4 });
    defer pool.deinit();
    const group = try pool.createGroup();
    var task = try pool.submit(u32, @as(u32, 5), multiply, .{ .group = group }, null);

    try testing.expectEqual(@as(usize, 1), pool.cancelAndWaitGroup(group));
    try testing.expectError(error.Canceled, task.take());
    try task.deinit();
    try testing.expectError(error.TaskGroupClosed, pool.submit(u32, @as(u32, 6), multiply, .{ .group = group }, null));
    try testing.expectEqual(@as(usize, 0), pool.cancelAndWaitGroup(group));
}

test "task group slots are reused and group handles stay pool-local" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var other_pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer other_pool.deinit();

    const first = try pool.createGroup();
    try testing.expectEqual(@as(usize, 0), other_pool.cancelAndWaitGroup(first));
    try testing.expectError(error.TaskGroupClosed, other_pool.submit(void, {}, doNothing, .{ .group = first }, null));
    try testing.expectEqual(@as(usize, 0), pool.cancelAndWaitGroup(first));

    for (0..1_000_000) |_| {
        const group = try pool.createGroup();
        _ = pool.cancelAndWaitGroup(group);
    }
    try testing.expectEqual(@as(usize, 1), pool.group_slots.items.len);
    try testing.expectEqual(@as(usize, 1), pool.free_group_slots.items.len);
}

test "concurrent cancelAndWaitGroup callers both join the group" {
    const Gate = struct {
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn block(self: *@This(), _: tasks.CancellationToken, _: std.Io) anyerror!void {
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const CancelCall = struct {
        pool: *tasks.TaskPool,
        group: tasks.TaskGroup,
        entered: *std.atomic.Value(bool),
        done: *std.atomic.Value(bool),
        count: *std.atomic.Value(usize),

        fn run(ctx: @This()) void {
            ctx.entered.store(true, .release);
            ctx.count.store(ctx.pool.cancelAndWaitGroup(ctx.group), .release);
            ctx.done.store(true, .release);
        }
    };

    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1, .queue_capacity = 2 });
    errdefer pool.deinit();
    try pool.startWorkers();
    const group = try pool.createGroup();
    var gate = Gate{};
    var task = try pool.submit(void, &gate, Gate.block, .{ .group = group }, null);
    while (!gate.started.load(.acquire)) std.atomic.spinLoopHint();

    var entered = [_]std.atomic.Value(bool){ .init(false), .init(false) };
    var done = [_]std.atomic.Value(bool){ .init(false), .init(false) };
    var counts = [_]std.atomic.Value(usize){ .init(0), .init(0) };
    var threads: [2]std.Thread = undefined;
    for (0..2) |i| {
        threads[i] = try std.Thread.spawn(.{}, CancelCall.run, .{CancelCall{
            .pool = &pool,
            .group = group,
            .entered = &entered[i],
            .done = &done[i],
            .count = &counts[i],
        }});
    }
    while (!entered[0].load(.acquire) or !entered[1].load(.acquire)) std.atomic.spinLoopHint();
    for (0..1000) |_| std.Thread.yield() catch {};
    try testing.expect(!done[0].load(.acquire));
    try testing.expect(!done[1].load(.acquire));

    gate.release.store(true, .release);
    for (&threads) |thread| thread.join();
    try testing.expectEqual(@as(usize, 1), counts[0].load(.acquire) + counts[1].load(.acquire));
    try task.wait();
    _ = task.take() catch {};
    try task.deinit();
    try pool.shutdown(.drain);
    pool.deinit();
}

test "manual TaskHandle.wait joins work executed by another thread" {
    const Gate = struct {
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),

        fn block(self: *@This(), _: tasks.CancellationToken, _: std.Io) anyerror!void {
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const Runner = struct {
        pool: *tasks.TaskPool,
        fn run(ctx: @This()) void {
            _ = ctx.pool.runOne() catch unreachable;
        }
    };
    const Waiter = struct {
        handle: tasks.TaskHandle(void),
        entered: *std.atomic.Value(bool),
        done: *std.atomic.Value(bool),
        failed: *std.atomic.Value(bool),

        fn run(ctx: @This()) void {
            ctx.entered.store(true, .release);
            ctx.handle.wait() catch ctx.failed.store(true, .release);
            ctx.done.store(true, .release);
        }
    };

    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var gate = Gate{};
    var task = try pool.submit(void, &gate, Gate.block, .{}, null);
    const runner = try std.Thread.spawn(.{}, Runner.run, .{Runner{ .pool = &pool }});
    while (!gate.started.load(.acquire)) std.atomic.spinLoopHint();

    var entered = std.atomic.Value(bool).init(false);
    var done = std.atomic.Value(bool).init(false);
    var failed = std.atomic.Value(bool).init(false);
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{Waiter{
        .handle = task,
        .entered = &entered,
        .done = &done,
        .failed = &failed,
    }});
    while (!entered.load(.acquire)) std.atomic.spinLoopHint();
    for (0..1000) |_| std.Thread.yield() catch {};
    try testing.expect(!done.load(.acquire));

    gate.release.store(true, .release);
    runner.join();
    waiter.join();
    try testing.expect(!failed.load(.acquire));
    try testing.expect(done.load(.acquire));
    try task.deinit();
}

test "allocation failure while enqueuing a task leaves the pool usable" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 1 });
    var pool = try tasks.TaskPool.init(failing.allocator(), testing.io, .{ .queue_capacity = 2 });
    defer pool.deinit();
    try testing.expectError(error.OutOfMemory, pool.submit(u32, @as(u32, 3), multiply, .{}, null));
    failing.fail_index = std.math.maxInt(usize);
    var task = try pool.submit(u32, @as(u32, 4), multiply, .{}, null);
    _ = try pool.runPending();
    try testing.expectEqual(@as(u32, 12), try task.take());
    try task.deinit();
}

test "worker pool completes tasks and drains safely on shutdown" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{
        .worker_count = 2,
        .queue_capacity = 8,
    });
    errdefer pool.deinit();
    try pool.startWorkers();
    var a = try pool.submit(u32, @as(u32, 10), multiply, .{}, null);
    var b = try pool.submit(u32, @as(u32, 11), multiply, .{}, null);
    try a.wait();
    try testing.expectEqual(@as(u32, 30), try a.take());
    try pool.shutdown(.drain);
    try testing.expectEqual(@as(u32, 33), try b.take());
    try a.deinit();
    try b.deinit();
    pool.deinit();
}

test "concurrent TaskPool shutdown callers wait for the active shutdown" {
    const Gate = struct {
        started: std.atomic.Value(bool) = .init(false),
        release: std.atomic.Value(bool) = .init(false),
        fn block(self: *@This(), _: tasks.CancellationToken, _: std.Io) anyerror!void {
            self.started.store(true, .release);
            while (!self.release.load(.acquire)) std.atomic.spinLoopHint();
        }
    };
    const Stop = struct {
        fn run(pool: *tasks.TaskPool) void {
            pool.shutdown(.drain) catch unreachable;
        }
    };

    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1, .queue_capacity = 4 });
    errdefer pool.deinit();
    try pool.startWorkers();
    var gate = Gate{};
    var task = try pool.submit(void, &gate, Gate.block, .{}, null);
    while (!gate.started.load(.acquire)) std.atomic.spinLoopHint();

    const first = try std.Thread.spawn(.{}, Stop.run, .{&pool});
    const second = try std.Thread.spawn(.{}, Stop.run, .{&pool});
    gate.release.store(true, .release);
    first.join();
    second.join();
    try task.wait();
    _ = try task.take();
    try task.deinit();
    pool.deinit();
}

test "group cancellation reaches a running worker cooperatively" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(1) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{
        .worker_count = 1,
        .queue_capacity = 2,
    });
    errdefer pool.deinit();
    try pool.startWorkers();
    const group = try pool.createGroup();
    var probe = CancellationProbe{};
    var task = try pool.submit(u32, &probe, waitForGroupCancellation, .{ .group = group }, null);
    while (!probe.started.load(.acquire)) std.atomic.spinLoopHint();
    try testing.expectEqual(@as(usize, 1), pool.cancelGroup(group));
    try task.wait();
    try testing.expectError(error.Canceled, task.take());
    try task.deinit();
    try pool.shutdown(.drain);
    pool.deinit();
}

test "parallel query partitions rows across bounded workers" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(3) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{
        .worker_count = 3,
        .queue_capacity = 16,
    });
    errdefer pool.deinit();
    try pool.startWorkers();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Count);
    for (0..257) |_| {
        const entity = try world.spawn();
        try world.set(entity, Count, .{});
    }
    var query = try world.query(.{ .write = .{Count} });
    defer query.deinit();
    // The task pool uses testing.allocator; batch row slices use an independent arena.
    // Batch destruction must return memory to the allocator that created it.
    var row_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer row_arena.deinit();
    try query.parIter(&pool, row_arena.allocator(), 11, {}, incrementCount);
    query.deinit();
    var check = try world.query(.{ .read = .{Count} });
    defer check.deinit();
    var count: usize = 0;
    while (check.next()) |row| {
        try testing.expectEqual(@as(u32, 1), row.read(Count).value);
        count += 1;
    }
    try testing.expectEqual(@as(usize, 257), count);
    try pool.shutdown(.drain);
    pool.deinit();
}

test "parallel query joins submitted chunks when a later chunk allocation fails" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .limited(2) });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 2, .queue_capacity = 8 });
    errdefer pool.deinit();
    try pool.startWorkers();

    var world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    for (0..32) |_| {
        const entity = try world.spawn();
        try world.set(entity, Count, .{});
    }
    var query = try world.query(.{ .write = .{Count} });
    defer query.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    try testing.expectError(error.OutOfMemory, query.parIter(&pool, failing.allocator(), 4, {}, incrementCount));
    try pool.waitIdle();
    try testing.expectEqual(@as(usize, 0), pool.inFlightCount());
    query.deinit();
    try pool.shutdown(.drain);
    pool.deinit();
}

test "task group slot with exhausted generation is retired instead of failing createGroup" {
    var pool = try tasks.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    const first = try pool.createGroup();
    _ = pool.cancelAndWaitGroup(first);
    pool.group_slots.items[0].generation = std.math.maxInt(u32);

    const second = try pool.createGroup();
    try testing.expect(second.id != first.id);
    try testing.expectEqual(@as(usize, 2), pool.group_slots.items.len);
    try testing.expectEqual(@as(usize, 0), pool.free_group_slots.items.len);
    _ = pool.cancelAndWaitGroup(second);
    try testing.expectEqual(@as(usize, 1), pool.free_group_slots.items.len);
}

/// Task context that records the thread and the order it ran in.
const ThreadProbe = struct {
    var order: [8]u32 = undefined;
    var order_len: usize = 0;

    id: u32 = 0,
    thread: *std.atomic.Value(std.Thread.Id),

    fn run(self: @This(), token: tasks.CancellationToken, _: std.Io) anyerror!u32 {
        if (token.isCancelled()) return error.Canceled;
        self.thread.store(std.Thread.getCurrentId(), .release);
        order[order_len] = self.id;
        order_len += 1;
        return self.id;
    }
};

test "submitting never runs the task on the submitting thread, even with one processor" {
    // `async_limit` is what `std.Io.Threaded` derives from the processor count: one processor gives `.nothing`.
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
    defer pool.deinit();
    try pool.startWorkers();
    ThreadProbe.order_len = 0;
    for (0..4) |i| {
        var ran_on: std.atomic.Value(std.Thread.Id) = .init(std.Thread.getCurrentId());
        var task = try pool.submit(u32, ThreadProbe{ .id = @intCast(i), .thread = &ran_on }, ThreadProbe.run, .{}, null);
        try task.wait();
        try testing.expect(ran_on.load(.acquire) != std.Thread.getCurrentId());
        try task.deinit();
    }
}

test "a pool without any concurrency keeps tasks queued until pump, wait or shutdown runs them" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 2 });
    errdefer pool.deinit();
    try pool.startWorkers();
    ThreadProbe.order_len = 0;
    var ran_on: std.atomic.Value(std.Thread.Id) = .init(0);

    var low = try pool.submit(u32, ThreadProbe{ .id = 1, .thread = &ran_on }, ThreadProbe.run, .{ .priority = .low }, null);
    var high = try pool.submit(u32, ThreadProbe{ .id = 2, .thread = &ran_on }, ThreadProbe.run, .{ .priority = .high }, null);
    try testing.expectEqual(tasks.TaskState.queued, low.state());
    try testing.expectEqual(tasks.TaskState.queued, high.state());
    try testing.expectEqual(@as(usize, 2), pool.pendingCount());
    try testing.expectEqual(@as(usize, 0), pool.inFlightCount());

    // One task per pump, in priority order, on the calling thread.
    try testing.expect(pool.pump());
    try testing.expectEqual(tasks.TaskState.succeeded, high.state());
    try testing.expectEqual(tasks.TaskState.queued, low.state());
    try testing.expectEqual(std.Thread.getCurrentId(), ran_on.load(.acquire));
    try testing.expect(low.pump());
    try testing.expect(!low.pump());
    try testing.expectEqualSlices(u32, &.{ 2, 1 }, ThreadProbe.order[0..2]);
    try low.deinit();
    try high.deinit();

    var waited = try pool.submit(u32, ThreadProbe{ .id = 3, .thread = &ran_on }, ThreadProbe.run, .{}, null);
    try waited.wait();
    try testing.expectEqual(@as(u32, 3), try waited.take());
    try waited.deinit();
    var idle = try pool.submit(u32, ThreadProbe{ .id = 4, .thread = &ran_on }, ThreadProbe.run, .{}, null);
    try pool.waitIdle();
    try testing.expectEqual(@as(u32, 4), try idle.take());
    try idle.deinit();

    const group = try pool.createGroup();
    var grouped = try pool.submit(u32, ThreadProbe{ .id = 5, .thread = &ran_on }, ThreadProbe.run, .{ .group = group }, null);
    try testing.expectEqual(@as(usize, 1), pool.cancelAndWaitGroup(group));
    try testing.expectError(error.Canceled, grouped.take());
    try grouped.deinit();

    var drained = try pool.submit(u32, ThreadProbe{ .id = 6, .thread = &ran_on }, ThreadProbe.run, .{}, null);
    try pool.shutdown(.drain);
    try testing.expectEqual(@as(u32, 6), try drained.take());
    try drained.deinit();
    pool.deinit();
}

test "a waiting thread runs work that is submitted later without any concurrency" {
    const Waiter = struct {
        fn run(first: *tasks.TaskHandle(u32), entered: *std.atomic.Value(bool)) void {
            entered.store(true, .release);
            first.wait() catch unreachable;
        }
    };
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    for (0..50) |_| {
        var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
        defer pool.deinit();
        try pool.startWorkers();
        var first = try pool.submit(u32, @as(u32, 1), multiply, .{}, null);
        var entered: std.atomic.Value(bool) = .init(false);
        const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ &first, &entered });
        while (!entered.load(.acquire)) std.atomic.spinLoopHint();
        // Both threads may help, and neither may lose a wake-up.
        var second = try pool.submit(u32, @as(u32, 2), multiply, .{}, null);
        try second.wait();
        waiter.join();
        try testing.expectEqual(@as(u32, 6), try second.take());
        try first.deinit();
        try second.deinit();
    }
}

test "queued work moves to a worker once concurrency becomes available" {
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing, .concurrent_limit = .nothing });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
    defer pool.deinit();
    try pool.startWorkers();
    ThreadProbe.order_len = 0;
    var ran_on: std.atomic.Value(std.Thread.Id) = .init(0);
    var task = try pool.submit(u32, ThreadProbe{ .thread = &ran_on }, ThreadProbe.run, .{}, null);
    threaded.concurrent_limit = .limited(1);
    try testing.expect(!pool.pump());
    try task.wait();
    try testing.expect(ran_on.load(.acquire) != std.Thread.getCurrentId());
    try task.deinit();
}

test "a worker callback can join a group that is still queued behind it" {
    const Joiner = struct {
        pool: *tasks.TaskPool,
        group: tasks.TaskGroup,
        release: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This(), _: tasks.CancellationToken, _: std.Io) anyerror!usize {
            while (!self.release.load(.acquire)) std.Thread.yield() catch {};
            return self.pool.cancelAndWaitGroup(self.group);
        }
    };
    var threaded = std.Io.Threaded.init(testing.allocator, .{ .async_limit = .nothing });
    defer threaded.deinit();
    var pool = try tasks.TaskPool.init(testing.allocator, threaded.io(), .{ .worker_count = 1 });
    defer pool.deinit();
    try pool.startWorkers();
    var joiner = Joiner{ .pool = &pool, .group = try pool.createGroup() };
    var joining = try pool.submit(usize, &joiner, Joiner.run, .{}, null);
    var queued = try pool.submit(u32, @as(u32, 2), multiply, .{ .group = joiner.group }, null);
    joiner.release.store(true, .release);
    try joining.wait();
    try testing.expectEqual(@as(usize, 1), try joining.take());
    try testing.expectError(error.Canceled, queued.take());
    try joining.deinit();
    try queued.deinit();
}
