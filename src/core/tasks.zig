//! Bounded, typed task service for work that runs outside ECS system callbacks.
//!
//! Tasks receive a copied context value, a cooperative cancellation token, and the pool's `std.Io`.
//! They must return their results to the caller; they must not mutate `World` from a worker. A pool with zero
//! workers is a deterministic manual executor driven by `runOne` or `runPending`.
//!
//! Submitting never runs a task on the submitting thread. Workers are started with `std.Io.Group.concurrent`, up to
//! `Config.worker_count` at a time, also on a machine with one processor. When the `std.Io` cannot start any worker
//! (a single-threaded build, an exhausted `concurrent_limit`, a failed thread creation), tasks stay queued and run
//! at an explicit point on the thread that reaches it: `TaskPool.pump`, `TaskHandle.pump`, `TaskHandle.wait`,
//! `waitIdle`, `cancelAndWaitGroup` or `shutdown`. Every such point, and every submission, first tries again to start
//! workers. Code that only polls `TaskHandle.state` must therefore also call `pump`.

const std = @import("std");

/// Workload class used for diagnostics and routing decisions by applications.
pub const TaskClass = enum { compute, io };

/// Higher priorities run first; tasks at equal priority are FIFO.
pub const TaskPriority = enum(u8) { low, normal, high, critical };

/// Final or intermediate task state.
pub const TaskState = enum { queued, running, succeeded, failed, cancelled, taken };

/// Shutdown behavior for pending work.
pub const ShutdownMode = enum { drain, cancel_pending };

/// Task pool creation options. `worker_count = 0` enables deterministic manual execution.
pub const Config = struct {
    /// Most tasks that run in the background at once. Fewer do when the `std.Io` cannot start that many.
    worker_count: usize = 0,
    queue_capacity: usize = 1024,
    /// Maximum queued, running, and completed tasks whose handles have not been released.
    task_capacity: usize = 4096,
};

/// Task submission metadata.
pub const SubmitOptions = struct {
    class: TaskClass = .compute,
    priority: TaskPriority = .normal,
    group: TaskGroup = .none,
};

/// Opaque group identifier used to cancel related tasks together in its creating pool.
pub const TaskGroup = struct {
    id: u64 = 0,
    pool_id: u64 = 0,

    fn belongsTo(self: TaskGroup, pool: *const TaskPool) bool {
        return self.pool_id != 0 and self.pool_id == pool.pool_id;
    }

    /// The default group does not participate in group cancellation or pool ownership checks.
    pub const none: TaskGroup = .{};
};

/// Cooperative cancellation view passed to task functions.
pub const CancellationToken = struct {
    flag: *const std.atomic.Value(bool),

    /// Returns whether cancellation was requested for this task or its group.
    pub fn isCancelled(self: CancellationToken) bool {
        return self.flag.load(.acquire);
    }
};

const TaskBase = struct {
    pool: *TaskPool,
    outcome_ptr: *anyopaque,
    run_fn: *const fn (*TaskBase) void,
    destroy_fn: *const fn (*TaskBase, std.mem.Allocator) void,
    cancel_requested: std.atomic.Value(bool) = .init(false),
    state: TaskState = .queued,
    class: TaskClass,
    priority: TaskPriority,
    group_id: u64,
    sequence: u64,
    all_index: usize,
};

const GroupPhase = enum { free, open, closing };
const GroupSlot = struct { generation: u32 = 0, active_tasks: usize = 0, phase: GroupPhase = .free };

// Blocking operations can detect waits that include the callback making the call.
threadlocal var current_task: ?*TaskBase = null;

fn runTaskCallback(task: *TaskBase) void {
    const previous = current_task;
    current_task = task;
    defer current_task = previous;
    task.run_fn(task);
}

/// A unique typed handle. Release it after completion to reclaim its result storage; it is valid
/// until released or its pool is deinitialized. Do not copy handles that will be released.
pub fn TaskHandle(comptime Result: type) type {
    return struct {
        const Self = @This();
        base: *TaskBase,

        /// Reads the current state under the pool lock.
        pub fn state(self: Self) TaskState {
            const pool = self.base.pool;
            pool.lock();
            defer pool.unlock();
            return self.base.state;
        }

        /// Returns the workload category assigned at submission.
        pub fn class(self: Self) TaskClass {
            return self.base.class;
        }

        /// Returns the scheduling priority assigned at submission.
        pub fn priority(self: Self) TaskPriority {
            return self.base.priority;
        }

        /// Requests cooperative cancellation. Returns false after completion.
        pub fn cancel(self: Self) bool {
            const pool = self.base.pool;
            pool.lock();
            defer pool.unlock();
            if (isTerminal(self.base.state)) return false;
            self.base.cancel_requested.store(true, .release);
            return true;
        }

        /// Takes a completed result once, propagating the task error.
        pub fn take(self: Self) anyerror!Result {
            const pool = self.base.pool;
            pool.lock();
            defer pool.unlock();
            const outcome: *TaskOutcome(Result) = @ptrCast(@alignCast(self.base.outcome_ptr));
            return switch (outcome.*) {
                .pending => error.NotReady,
                .success => |value| blk: {
                    outcome.* = .taken;
                    self.base.state = .taken;
                    break :blk value;
                },
                .failure => |err| err,
                .taken => error.ResultAlreadyTaken,
            };
        }

        /// Runs one queued task of the pool on the calling thread when no worker can, if this task is still queued.
        /// Returns whether a task ran. Call it where a poll of this handle may do work; see `TaskPool.pump`.
        pub fn pump(self: Self) bool {
            const pool = self.base.pool;
            pool.lock();
            defer pool.unlock();
            return self.base.state == .queued and pool.pumpLocked();
        }

        /// Blocks for this result, driving queued work on the calling thread when this is a zero-worker pool or
        /// when no worker could be started. A callback cannot wait on itself, its group, or another task in its
        /// own worker pool.
        pub fn wait(self: Self) anyerror!void {
            const pool = self.base.pool;
            if (current_task) |current| {
                if (current == self.base) return error.TaskSelfWait;
                if (current.pool == pool and (pool.workers_started or
                    (current.group_id != 0 and current.group_id == self.base.group_id))) return error.TaskPoolSelfWait;
            }
            if (pool.config.worker_count == 0 or !pool.workers_started) {
                while (true) {
                    pool.lock();
                    const done = isTerminal(self.base.state);
                    const has_pending = pool.queue.items.len != 0;
                    const another_executor_active = pool.manual_in_flight != 0;
                    if (!done and !has_pending and another_executor_active) {
                        while (!isTerminal(self.base.state) and pool.queue.items.len == 0 and pool.manual_in_flight != 0) {
                            pool.condition.waitUncancelable(pool.io, &pool.mutex);
                        }
                    }
                    const now_done = isTerminal(self.base.state);
                    const now_has_pending = pool.queue.items.len != 0;
                    const now_active = pool.manual_in_flight != 0;
                    pool.unlock();
                    if (done or now_done) return;
                    if (!has_pending and !now_has_pending and !now_active) return error.PoolStopped;
                    if (!now_has_pending) continue;
                    _ = try pool.runOne();
                }
            }
            pool.lock();
            defer pool.unlock();
            while (!isTerminal(self.base.state)) pool.pumpOrSleepLocked();
        }

        /// Releases a completed task and its stored result from the pool.
        pub fn deinit(self: *Self) !void {
            const pool = self.base.pool;
            pool.lock();
            if (!isTerminal(self.base.state)) {
                pool.unlock();
                return error.TaskNotComplete;
            }
            const base = self.base;
            const index = base.all_index;
            if (index >= pool.all_tasks.items.len or pool.all_tasks.items[index] != base) {
                pool.unlock();
                return error.TaskAlreadyReleased;
            }
            const last_index = pool.all_tasks.items.len - 1;
            _ = pool.all_tasks.swapRemove(index);
            if (index != last_index) pool.all_tasks.items[index].all_index = index;
            pool.unlock();
            base.destroy_fn(base, pool.allocator);
            self.* = undefined;
        }
    };
}

/// Global bounded task pool shared by compute and I/O work.
pub const TaskPool = struct {
    pool_id: u64,
    allocator: std.mem.Allocator,
    io: std.Io,
    config: Config,
    mutex: std.Io.Mutex = .init,
    condition: std.Io.Condition = .init,
    queue: std.ArrayList(*TaskBase) = .empty,
    all_tasks: std.ArrayList(*TaskBase) = .empty,
    group_slots: std.ArrayList(GroupSlot) = .empty,
    free_group_slots: std.ArrayList(u32) = .empty,
    workers: std.Io.Group = .init,
    next_sequence: u64 = 1,
    accepting: bool = true,
    stopping: bool = false,
    shutdown_complete: bool = false,
    shutdown_error: ?anyerror = null,
    cancel_pending: bool = false,
    workers_started: bool = false,
    in_flight: usize = 0,
    manual_in_flight: usize = 0,

    /// Creates a bounded task service. Call `startWorkers` after storing the pool at a stable address.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, config: Config) !TaskPool {
        if (config.queue_capacity == 0) return error.InvalidQueueCapacity;
        if (config.task_capacity == 0) return error.InvalidTaskCapacity;
        const pool = TaskPool{
            .pool_id = try allocatePoolId(),
            .allocator = allocator,
            .io = io,
            .config = config,
        };
        return pool;
    }

    /// Enables on-demand worker dispatch after the pool has reached its stable address.
    pub fn startWorkers(self: *TaskPool) !void {
        if (self.config.worker_count == 0 or self.workers_started) return;
        self.lock();
        if (!self.accepting) {
            self.unlock();
            return error.PoolShuttingDown;
        }
        self.workers_started = true;
        self.dispatchLocked();
        self.unlock();
    }

    /// Waits for outstanding work and releases all task results and pool memory.
    pub fn deinit(self: *TaskPool) void {
        self.tryDeinit() catch |err| {
            std.log.err("TaskPool.deinit refused: {s}", .{@errorName(err)});
            return;
        };
    }

    /// Waits for outstanding work and releases all task results and pool memory. Refuses to run
    /// from one of this pool's callbacks so the callback cannot wait for or free itself.
    pub fn tryDeinit(self: *TaskPool) !void {
        if (current_task) |current| if (current.pool == self) return error.TaskPoolSelfWait;
        try self.shutdown(.drain);
        for (self.all_tasks.items) |task| task.destroy_fn(task, self.allocator);
        self.queue.deinit(self.allocator);
        self.all_tasks.deinit(self.allocator);
        self.group_slots.deinit(self.allocator);
        self.free_group_slots.deinit(self.allocator);
        self.* = undefined;
    }

    /// Cancellation token of the task of this pool that is running on the calling thread, or null when the caller is not
    /// one. Such a caller cannot wait for other tasks of the pool (`error.TaskPoolSelfWait`), so code that would submit
    /// work and join it has to do the work itself.
    pub fn callerToken(self: *const TaskPool) ?CancellationToken {
        const current = current_task orelse return null;
        if (current.pool != self) return null;
        return .{ .flag = &current.cancel_requested };
    }

    /// Creates a cancellation group for related work.
    pub fn createGroup(self: *TaskPool) !TaskGroup {
        self.lock();
        defer self.unlock();
        while (self.free_group_slots.pop()) |index| {
            const slot = &self.group_slots.items[index];
            // A slot whose generation is exhausted is retired for good (reusing it would alias old
            // group ids); fall through to the next free slot or a fresh one instead of failing.
            if (slot.generation == std.math.maxInt(u32)) continue;
            slot.generation += 1;
            slot.phase = .open;
            return .{ .id = packGroupId(index, slot.generation), .pool_id = self.pool_id };
        }
        if (self.group_slots.items.len >= std.math.maxInt(u32)) return error.TaskGroupIdExhausted;
        try self.group_slots.ensureUnusedCapacity(self.allocator, 1);
        try self.free_group_slots.ensureTotalCapacity(self.allocator, self.group_slots.items.len + 1);
        const index: u32 = @intCast(self.group_slots.items.len);
        self.group_slots.appendAssumeCapacity(.{ .generation = 1, .phase = .open });
        return .{ .id = packGroupId(index, 1), .pool_id = self.pool_id };
    }

    /// Returns how many tasks are waiting in the bounded queue.
    pub fn pendingCount(self: *TaskPool) usize {
        self.lock();
        defer self.unlock();
        return self.queue.items.len;
    }

    /// Returns the number of tasks currently dispatched to the I/O executor.
    pub fn inFlightCount(self: *TaskPool) usize {
        self.lock();
        defer self.unlock();
        return self.in_flight;
    }

    /// Waits until the pool has no queued or running work. Queued tasks are driven on the calling thread
    /// in the same cases as in `TaskHandle.wait()`.
    pub fn waitIdle(self: *TaskPool) !void {
        if (current_task) |current| if (current.pool == self) return error.TaskPoolSelfWait;
        if (self.config.worker_count == 0 or !self.workers_started) {
            while (true) {
                self.lock();
                const queued = self.queue.items.len != 0;
                const active = self.in_flight != 0 or self.manual_in_flight != 0;
                self.unlock();
                if (!queued and !active) return;
                if (queued) {
                    _ = try self.runOne();
                } else {
                    std.atomic.spinLoopHint();
                }
            }
        }
        self.lock();
        defer self.unlock();
        self.drainLocked();
    }

    /// Requests cancellation for every queued or running task in a group.
    pub fn cancelGroup(self: *TaskPool, group: TaskGroup) usize {
        if (group.id == 0) return 0;
        if (!group.belongsTo(self)) return 0;
        self.lock();
        defer self.unlock();
        if (!self.groupIsOpenLocked(group)) return 0;
        var count: usize = 0;
        for (self.all_tasks.items) |task| {
            if (task.group_id != group.id or isTerminal(task.state)) continue;
            task.cancel_requested.store(true, .release);
            count += 1;
        }
        self.condition.broadcast(self.io);
        return count;
    }

    /// Cancels a group's queued/running tasks and waits until no task callback in that group is active.
    /// Handles remain caller-owned; release them before unloading code referenced by task context
    /// or result destructors, which run when each handle is deinitialized.
    pub fn cancelAndWaitGroup(self: *TaskPool, group: TaskGroup) usize {
        return self.tryCancelAndWaitGroup(group) catch |err| blk: {
            std.log.warn("TaskPool.cancelAndWaitGroup could not join from this callback: {s}", .{@errorName(err)});
            break :blk self.cancelGroup(group);
        };
    }

    /// Checked variant of `cancelAndWaitGroup`. Fails with `error.TaskPoolSelfWait` when the
    /// caller is itself a member of the group being joined.
    pub fn tryCancelAndWaitGroup(self: *TaskPool, group: TaskGroup) !usize {
        if (current_task) |current| {
            if (current.pool == self and current.group_id != 0 and current.group_id == group.id) return error.TaskPoolSelfWait;
        }
        if (group.id == 0) return 0;
        if (!group.belongsTo(self)) return 0;
        self.lock();
        const index = groupIndex(group.id);
        if (index >= self.group_slots.items.len) {
            self.unlock();
            return 0;
        }
        const slot = &self.group_slots.items[index];
        if (slot.generation != groupGeneration(group.id)) {
            self.unlock();
            return 0;
        }
        if (slot.phase == .closing) {
            while (index < self.group_slots.items.len and self.group_slots.items[index].generation == groupGeneration(group.id) and self.group_slots.items[index].phase == .closing) {
                self.condition.waitUncancelable(self.io, &self.mutex);
            }
            self.unlock();
            return 0;
        }
        if (slot.phase != .open) {
            self.unlock();
            return 0;
        }
        slot.phase = .closing;
        var count: usize = 0;
        for (self.all_tasks.items) |task| {
            if (task.group_id != group.id or isTerminal(task.state)) continue;
            task.cancel_requested.store(true, .release);
            count += 1;
        }
        self.condition.broadcast(self.io);
        if (self.config.worker_count > 0 and self.workers_started) {
            // Queued members are cancelled, so finishing them here runs no callback. It also keeps a join made by a
            // worker callback from waiting for tasks that only its own worker could reach.
            while (self.groupActiveCountLocked(group) != 0) {
                const position = for (self.queue.items, 0..) |task, position| {
                    if (task.group_id == group.id) break position;
                } else {
                    self.condition.waitUncancelable(self.io, &self.mutex);
                    continue;
                };
                self.runOnCallerLocked(self.removeQueuedLocked(position));
            }
            self.releaseGroupSlotLocked(index);
            self.unlock();
            return count;
        }
        self.unlock();
        while (true) {
            self.lock();
            const unfinished = self.groupActiveCountLocked(group) != 0;
            if (!unfinished) self.releaseGroupSlotLocked(index);
            self.unlock();
            if (!unfinished) break;
            _ = self.runOne() catch false;
            std.atomic.spinLoopHint();
        }
        return count;
    }

    fn groupIsOpenLocked(self: *TaskPool, group: TaskGroup) bool {
        const index = groupIndex(group.id);
        return group.id != 0 and group.belongsTo(self) and index < self.group_slots.items.len and
            self.group_slots.items[index].generation == groupGeneration(group.id) and self.group_slots.items[index].phase == .open;
    }

    fn groupActiveCountLocked(self: *TaskPool, group: TaskGroup) usize {
        const index = groupIndex(group.id);
        if (index >= self.group_slots.items.len or self.group_slots.items[index].generation != groupGeneration(group.id)) return 0;
        return self.group_slots.items[index].active_tasks;
    }

    fn releaseGroupSlotLocked(self: *TaskPool, index: u32) void {
        const slot = &self.group_slots.items[index];
        slot.phase = .free;
        self.free_group_slots.appendAssumeCapacity(index);
        self.condition.broadcast(self.io);
    }

    fn finishGroupTaskLocked(self: *TaskPool, group_id: u64) void {
        if (group_id == 0) return;
        const index = groupIndex(group_id);
        if (index >= self.group_slots.items.len) return;
        const slot = &self.group_slots.items[index];
        if (slot.generation == groupGeneration(group_id)) {
            std.debug.assert(slot.active_tasks > 0);
            slot.active_tasks -= 1;
        }
    }

    /// Adds typed work to the bounded queue. Supply `result_deinit` when results can own memory
    /// and callers may release handles without taking those results.
    pub fn submit(
        self: *TaskPool,
        comptime Result: type,
        context: anytype,
        comptime callback: fn (@TypeOf(context), CancellationToken, std.Io) anyerror!Result,
        options: SubmitOptions,
        result_deinit: ?*const fn (std.mem.Allocator, *Result) void,
    ) !TaskHandle(Result) {
        return self.submitImpl(Result, context, callback, options, null, result_deinit);
    }

    /// Submits work while transferring context ownership to the task pool.
    pub fn submitOwned(
        self: *TaskPool,
        comptime Result: type,
        context: anytype,
        comptime callback: fn (@TypeOf(context), CancellationToken, std.Io) anyerror!Result,
        options: SubmitOptions,
        context_deinit: *const fn (std.mem.Allocator, *@TypeOf(context)) void,
        result_deinit: ?*const fn (std.mem.Allocator, *Result) void,
    ) !TaskHandle(Result) {
        return self.submitImpl(Result, context, callback, options, context_deinit, result_deinit);
    }

    fn submitImpl(
        self: *TaskPool,
        comptime Result: type,
        context: anytype,
        comptime callback: fn (@TypeOf(context), CancellationToken, std.Io) anyerror!Result,
        options: SubmitOptions,
        context_deinit: ?*const fn (std.mem.Allocator, *@TypeOf(context)) void,
        result_deinit: ?*const fn (std.mem.Allocator, *Result) void,
    ) !TaskHandle(Result) {
        const Context = @TypeOf(context);
        const Callback = callback;
        const Job = struct {
            base: TaskBase,
            context: Context,
            context_deinit: ?*const fn (std.mem.Allocator, *Context) void,
            result_deinit: ?*const fn (std.mem.Allocator, *Result) void,
            outcome: TaskOutcome(Result) = .pending,

            fn run(base: *TaskBase) void {
                const job: *@This() = @fieldParentPtr("base", base);
                const token = CancellationToken{ .flag = &base.cancel_requested };
                const pool = base.pool;
                const output = if (token.isCancelled()) error.Canceled else Callback(job.context, token, pool.io);
                const value = output catch |err| {
                    pool.lock();
                    job.outcome = .{ .failure = err };
                    base.state = if (err == error.Canceled) .cancelled else .failed;
                    pool.condition.broadcast(pool.io);
                    pool.unlock();
                    return;
                };
                pool.lock();
                job.outcome = .{ .success = value };
                base.state = .succeeded;
                pool.condition.broadcast(pool.io);
                pool.unlock();
            }

            fn destroy(base: *TaskBase, allocator: std.mem.Allocator) void {
                const job: *@This() = @fieldParentPtr("base", base);
                if (job.result_deinit) |deinit_result| {
                    switch (job.outcome) {
                        .success => |*value| deinit_result(allocator, value),
                        else => {},
                    }
                }
                if (job.context_deinit) |deinit_context| deinit_context(allocator, &job.context);
                allocator.destroy(job);
            }
        };

        self.lock();
        if (!self.accepting) {
            self.unlock();
            return error.PoolShuttingDown;
        }
        if (options.group.id != 0 and !self.groupIsOpenLocked(options.group)) {
            self.unlock();
            return error.TaskGroupClosed;
        }
        if (self.queue.items.len >= self.config.queue_capacity) {
            self.unlock();
            return error.QueueFull;
        }
        if (self.all_tasks.items.len >= self.config.task_capacity) {
            self.unlock();
            return error.TaskCapacityFull;
        }
        if (self.next_sequence == std.math.maxInt(u64)) {
            self.unlock();
            return error.TaskSequenceExhausted;
        }
        const job = self.allocator.create(Job) catch |err| {
            self.unlock();
            return err;
        };
        job.* = .{
            .base = .{
                .pool = self,
                .outcome_ptr = &job.outcome,
                .run_fn = Job.run,
                .destroy_fn = Job.destroy,
                .class = options.class,
                .priority = options.priority,
                .group_id = options.group.id,
                .sequence = self.next_sequence,
                .all_index = self.all_tasks.items.len,
            },
            .context = context,
            .context_deinit = context_deinit,
            .result_deinit = result_deinit,
        };
        self.all_tasks.append(self.allocator, &job.base) catch |err| {
            self.unlock();
            self.allocator.destroy(job);
            return err;
        };
        self.queue.append(self.allocator, &job.base) catch |err| {
            _ = self.all_tasks.pop();
            self.unlock();
            self.allocator.destroy(job);
            return err;
        };
        self.siftUp(self.queue.items.len - 1);
        if (options.group.id != 0) self.group_slots.items[groupIndex(options.group.id)].active_tasks += 1;
        self.next_sequence += 1;
        self.condition.signal(self.io);
        const handle = TaskHandle(Result){ .base = &job.base };
        self.dispatchLocked();
        self.unlock();
        return handle;
    }

    /// Executes the next queued task on the calling thread, respecting priority/FIFO ordering. Fails with
    /// `error.WorkersAlreadyStarted` once `startWorkers` was called; see `pump` for that case.
    pub fn runOne(self: *TaskPool) !bool {
        self.lock();
        defer self.unlock();
        if (self.workers_started) return error.WorkersAlreadyStarted;
        const task = self.popNextLocked() orelse return false;
        self.runOnCallerLocked(task);
        return true;
    }

    /// Runs the next queued task on the calling thread when the pool has started workers but its `std.Io` can run
    /// none, and returns whether it did. Does nothing while a worker is active or can be started, nor on a pool that
    /// is driven with `runOne`. Call it once per frame when tasks are only polled, so that they also finish without
    /// concurrency.
    pub fn pump(self: *TaskPool) bool {
        self.lock();
        defer self.unlock();
        return self.pumpLocked();
    }

    fn pumpLocked(self: *TaskPool) bool {
        self.dispatchLocked();
        // An active worker empties the queue before it stops, so only a pool without one needs the caller.
        if (!self.workers_started or self.in_flight != 0) return false;
        const task = self.popNextLocked() orelse return false;
        self.runOnCallerLocked(task);
        return true;
    }

    /// One step of a blocking call on a pool with started workers: drives a task, or sleeps until the state changes.
    fn pumpOrSleepLocked(self: *TaskPool) void {
        if (!self.pumpLocked()) self.condition.waitUncancelable(self.io, &self.mutex);
    }

    fn drainLocked(self: *TaskPool) void {
        while (self.queue.items.len != 0 or self.in_flight != 0 or self.manual_in_flight != 0) self.pumpOrSleepLocked();
    }

    /// Runs a task taken from the queue on the calling thread. Releases the lock during the callback.
    fn runOnCallerLocked(self: *TaskPool, task: *TaskBase) void {
        const group_id = task.group_id;
        task.state = .running;
        self.manual_in_flight += 1;
        self.unlock();
        runTaskCallback(task);
        self.lock();
        self.manual_in_flight -= 1;
        self.finishGroupTaskLocked(group_id);
        self.condition.broadcast(self.io);
    }

    /// Executes all currently queued tasks on the calling thread.
    pub fn runPending(self: *TaskPool) !usize {
        var count: usize = 0;
        while (try self.runOne()) count += 1;
        return count;
    }

    /// Stops accepting submissions and either drains or cancels queued work.
    pub fn shutdown(self: *TaskPool, mode: ShutdownMode) !void {
        if (current_task) |current| if (current.pool == self) return error.TaskPoolSelfWait;
        self.lock();
        if (self.stopping) {
            while (!self.shutdown_complete) self.condition.waitUncancelable(self.io, &self.mutex);
            const prior_error = self.shutdown_error;
            self.unlock();
            if (prior_error) |err| return err;
            return;
        }
        self.accepting = false;
        self.stopping = true;
        self.cancel_pending = mode == .cancel_pending;
        if (self.cancel_pending) {
            for (self.queue.items) |task| task.cancel_requested.store(true, .release);
        }
        self.condition.broadcast(self.io);
        self.unlock();

        defer {
            self.lock();
            self.shutdown_complete = true;
            self.condition.broadcast(self.io);
            self.unlock();
        }

        if (self.config.worker_count == 0 or !self.workers_started) {
            while (try self.runOne()) {}
            self.lock();
            while (self.manual_in_flight != 0) self.condition.waitUncancelable(self.io, &self.mutex);
            self.unlock();
        } else {
            // Nothing can be submitted any more, so no worker starts after this and the group can be awaited.
            self.lock();
            self.drainLocked();
            self.unlock();
            self.workers.await(self.io) catch {
                self.shutdown_error = error.WorkersCancelled;
                return error.WorkersCancelled;
            };
        }
    }

    /// Body of one worker: runs `first`, then queued tasks until none is left.
    fn runWorker(self: *TaskPool, first: *TaskBase) void {
        var task = first;
        while (true) {
            const group_id = task.group_id;
            runTaskCallback(task);
            self.lock();
            defer self.unlock();
            self.finishGroupTaskLocked(group_id);
            self.condition.broadcast(self.io);
            task = self.popNextLocked() orelse {
                std.debug.assert(self.in_flight > 0);
                self.in_flight -= 1;
                return;
            };
            task.state = .running;
        }
    }

    /// Starts workers for queued tasks. `Group.concurrent` never runs the worker on this thread, unlike
    /// `Group.async`, so the lock can stay held; tasks it cannot start a worker for stay queued.
    fn dispatchLocked(self: *TaskPool) void {
        if (!self.workers_started) return;
        while (self.queue.items.len != 0 and self.in_flight < self.config.worker_count) {
            const task = self.queue.items[0];
            self.workers.concurrent(self.io, runWorker, .{ self, task }) catch return;
            _ = self.popNextLocked();
            task.state = .running;
            self.in_flight += 1;
        }
    }

    fn popNextLocked(self: *TaskPool) ?*TaskBase {
        if (self.queue.items.len == 0) return null;
        return self.removeQueuedLocked(0);
    }

    /// Takes the task at a heap position out of the queue.
    fn removeQueuedLocked(self: *TaskPool, position: usize) *TaskBase {
        const removed = self.queue.items[position];
        const last = self.queue.pop().?;
        if (position == self.queue.items.len) return removed;
        self.queue.items[position] = last;
        var index = position;
        while (true) {
            const left = index * 2 + 1;
            if (left >= self.queue.items.len) break;
            const right = left + 1;
            var best = left;
            if (right < self.queue.items.len and precedes(self.queue.items[right], self.queue.items[left])) {
                best = right;
            }
            if (!precedes(self.queue.items[best], self.queue.items[index])) break;
            std.mem.swap(*TaskBase, &self.queue.items[index], &self.queue.items[best]);
            index = best;
        }
        // Only a task taken from the middle can leave a replacement that precedes its parent.
        if (index == position) self.siftUp(index);
        return removed;
    }

    fn siftUp(self: *TaskPool, start: usize) void {
        var index = start;
        while (index > 0) {
            const parent = (index - 1) / 2;
            if (!precedes(self.queue.items[index], self.queue.items[parent])) break;
            std.mem.swap(*TaskBase, &self.queue.items[index], &self.queue.items[parent]);
            index = parent;
        }
    }

    fn lock(self: *TaskPool) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *TaskPool) void {
        self.mutex.unlock(self.io);
    }
};

fn precedes(left: *const TaskBase, right: *const TaskBase) bool {
    return @backingInt(left.priority) > @backingInt(right.priority) or
        (left.priority == right.priority and left.sequence < right.sequence);
}

fn TaskOutcome(comptime Result: type) type {
    return union(enum) { pending, success: Result, failure: anyerror, taken };
}

fn isTerminal(state: TaskState) bool {
    return state == .succeeded or state == .failed or state == .cancelled or state == .taken;
}

fn packGroupId(index: u32, generation: u32) u64 {
    return (@as(u64, generation) << 32) | (@as(u64, index) + 1);
}

fn groupIndex(id: u64) u32 {
    const encoded = @as(u32, @truncate(id));
    return if (encoded == 0) std.math.maxInt(u32) else encoded - 1;
}

fn groupGeneration(id: u64) u32 {
    return @intCast(id >> 32);
}

var next_pool_id: std.atomic.Value(u64) = .init(1);

fn allocatePoolId() error{TaskPoolIdExhausted}!u64 {
    var id = next_pool_id.load(.acquire);
    while (id != std.math.maxInt(u64)) {
        if (next_pool_id.cmpxchgWeak(id, id + 1, .acq_rel, .acquire)) |observed| {
            id = observed;
            continue;
        }
        return id;
    }
    return error.TaskPoolIdExhausted;
}
