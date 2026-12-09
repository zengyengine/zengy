//! Deterministic Stage Scheduler (`core/scheduler`).
//!
//! Organizes systems into ordered execution stages:
//! `startup -> pre_update -> fixed_update -> update -> post_update -> render_extract -> shutdown`.
//!
//! Features:
//! - Topological sorting of systems per stage using `before` / `after` constraints
//!   with Kahn's algorithm (preserving insertion order as deterministic tie-breaker).
//! - Explicit `DependencyCycle` detection at schedule build time.
//! - Read/write conflict detection helper (`hasWriteConflict`).
//! - Fixed-timestep accumulator for `.fixed_update` with `max_fixed_steps` clamping.
//! - Automatic `CommandBuffer.apply()` barrier after every stage and `EventBus.drain()` per frame.
//! - Opt-in parallel execution (`Scheduler.setParallel`): systems marked `.worker`/`.any` that the
//!   conflict analysis (`parallelBatches`) proves independent run concurrently on a `std.Io`
//!   thread pool. Each gets its own change-detection tick and `CommandBuffer`; buffers merge in
//!   schedule order, so results equal serial execution. While a parallel run is active the world
//!   rejects structural mutation (`error.MutationDuringParallelPhase`).

const std = @import("std");
const builtin = @import("builtin");
const world_mod = @import("world.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const resources_mod = @import("resources.zig");
const diagnostics_mod = @import("diagnostics.zig");
const observers_mod = @import("observers.zig");

/// Execution phase within a single frame or lifecycle transition.
pub const Stage = enum(usize) {
    startup = 0,
    pre_update = 1,
    fixed_update = 2,
    update = 3,
    post_update = 4,
    render_extract = 5,
    shutdown = 6,

    /// Total number of `Stage` variants.
    pub const count = 7;
};

/// Execution thread affinity hint for future parallel stage scheduling.
pub const ThreadAffinity = enum {
    main,
    render,
    worker,
    any,
};

/// Alignment of every per-instance `Local` state block. `system_params.Local` rejects larger types.
pub const local_state_alignment = 16;

/// Zero-initialised per-instance storage shared by one system's `Local` parameters.
pub const LocalState = []align(local_state_alignment) u8;

/// Name of the running system, kept only in Debug builds so a typed parameter that cannot be fetched
/// can name the system in its diagnostic. Release builds use `void`: the field and its stores vanish.
pub const DebugSystemName = if (builtin.mode == .debug) []const u8 else void;

/// Per-invocation view passed to every system function, exposing world, commands, events,
/// resources, diagnostics, and current/fixed delta time.
pub const SystemContext = struct {
    world: *world_mod.World,
    commands: *commands_mod.CommandBuffer,
    events: *events_mod.EventBus,
    observers: ?*observers_mod.ObserverRegistry = null,
    resources: *resources_mod.ResourceRegistry,
    diagnostics: *diagnostics_mod.Diagnostics,
    dt: f32,
    fixed_dt: f32,
    /// Interpolation fraction `[0, 1]` from the scheduler's fixed-step accumulator.
    fixed_alpha: f32 = 0.0,
    /// Change-detection clock value of this system's run (0 outside scheduled runs).
    tick: u64 = 0,
    /// `.added`/`.changed` threshold: the tick at which this system last ran.
    query_since: u64 = 0,
    /// Per-instance `Local` state of the system being run; null when the system declares none.
    local_state: ?LocalState = null,
    /// Name of the system being run; empty outside a run. Exists only in Debug builds (`DebugSystemName`).
    debug_system_name: DebugSystemName = if (builtin.mode == .debug) "" else {},

    /// Returns the step's delta time in seconds (`fixed_dt` during `.fixed_update`).
    pub fn deltaSeconds(self: *const SystemContext) f32 {
        return self.dt;
    }

    /// Returns the scheduler's configured fixed timestep in seconds.
    pub fn fixedDeltaSeconds(self: *const SystemContext) f32 {
        return self.fixed_dt;
    }

    /// Returns the fixed-step accumulator interpolation factor in `[0, 1]`.
    pub fn fixedAlpha(self: *const SystemContext) f32 {
        return self.fixed_alpha;
    }

    /// Opens a `World.Query` scoped to this system's change-detection window (`query_since` .. `tick`).
    pub fn query(self: *SystemContext, comptime spec: anytype) !world_mod.Query(spec) {
        // Inside a scheduled run `tick != 0` and the system's own change-detection state applies.
        if (self.tick != 0) return world_mod.Query(spec).initWith(self.world, self.query_since, self.tick);
        return self.world.query(spec);
    }

    /// Removal events after this system's change-detection cursor.
    pub fn removedSince(self: *const SystemContext, comptime T: type) world_mod.World.RemovedIterator {
        return self.world.removedSinceFrom(T, self.query_since);
    }

    /// Mutable access stamped with this system's change-detection tick. Prefer `query` for batch
    /// iteration; this helper keeps direct component access correct in parallel systems.
    pub fn get(self: *SystemContext, entity: world_mod.EntityHandle, comptime T: type) ?*T {
        if (self.tick != 0) return self.world.getAtTick(entity, T, self.tick);
        return self.world.get(entity, T);
    }

    /// Read-only direct component access.
    pub fn getConst(self: *const SystemContext, entity: world_mod.EntityHandle, comptime T: type) ?*const T {
        return self.world.getConst(entity, T);
    }

    /// Raw mutable access stamped with this system's change-detection tick.
    pub fn getRaw(self: *SystemContext, entity: world_mod.EntityHandle, tid: world_mod.ComponentTypeId) ?[]u8 {
        if (self.tick != 0) return self.world.getRawAtTick(entity, tid, self.tick);
        return self.world.getRaw(entity, tid);
    }

    /// Marks a direct or raw write at this system's own change-detection tick.
    pub fn markChanged(self: *SystemContext, entity: world_mod.EntityHandle, comptime T: type) void {
        if (self.tick != 0) {
            self.world.markChangedAtTick(entity, T, self.tick);
        } else {
            self.world.markChanged(entity, T);
        }
    }

    /// Triggers typed observers with this system's ECS and runtime context.
    /// Observers are single-threaded and therefore cannot run from a parallel worker.
    pub fn triggerObserver(self: *SystemContext, comptime T: type, event: *const T) !usize {
        if (@atomicLoad(bool, &self.world.parallel_phase, .acquire)) {
            return error.ObserverTriggerDuringParallelPhase;
        }
        const registry = self.observers orelse return error.ObserverRegistryUnavailable;
        return registry.triggerWithRuntime(T, event, .{
            .world = self.world,
            .commands = self.commands,
            .events = self.events,
            .resources = self.resources,
            .diagnostics = self.diagnostics,
            .dt = self.dt,
            .fixed_dt = self.fixed_dt,
            .tick = self.tick,
            .query_since = self.query_since,
        });
    }
};

/// Signature implemented by all ECS system callbacks.
pub const SystemFn = *const fn (ctx: *SystemContext) anyerror!void;

/// Declares a compile-time named system set. Use its `id` in `SystemDescriptor.sets` and
/// `before_sets`/`after_sets` to keep set identifiers centralized.
pub fn SystemSet(comptime id: []const u8) type {
    return struct {
        pub const name = id;
    };
}

/// Optional predicate gating whether a system executes on a given frame/tick.
pub const RunConditionFn = *const fn (ctx: *const SystemContext) bool;

/// Registration metadata controlling stage placement, ordering constraints, and access hints.
pub const SystemDescriptor = struct {
    name: []const u8,
    /// Named sets this system belongs to. Set IDs are stable within the application.
    sets: []const []const u8 = &.{},
    /// Systems in these sets run before this system in the same stage.
    after_sets: []const []const u8 = &.{},
    /// Systems in these sets run after this system in the same stage.
    before_sets: []const []const u8 = &.{},
    /// Plugin or subsystem that registered this system; zero denotes an unowned system.
    owner_id: u64 = 0,
    stage: Stage = .update,
    run: SystemFn,
    /// When false, the system is skipped and its change/removal cursor advances; reactivation
    /// observes changes from the latest skipped stage rather than replaying the gated interval.
    run_if: ?RunConditionFn = null,
    /// Declared shared data reads; prefer `engine.access.components` or `.resources` keys.
    /// Manual strings are advanced hints and must exactly match the canonical key to conflict.
    reads: []const []const u8 = &.{},
    /// Declared shared data writes; prefer `engine.access.components` or `.resources` keys.
    /// Manual strings are advanced hints and must exactly match the canonical key to conflict.
    writes: []const []const u8 = &.{},
    before: []const []const u8 = &.{},
    after: []const []const u8 = &.{},
    exclusive: bool = false,
    /// Set when this system synchronously triggers observers and must stay on the host thread.
    triggers_observers: bool = false,
    thread_affinity: ThreadAffinity = .main,
    /// Bytes of zero-initialised per-instance state for `Local` parameters, or null when the system
    /// has none. The scheduler owns the storage: it is allocated when the system is added and
    /// freed when it is removed. Set by `system_params.descriptor`.
    local_state_size: ?usize = null,
};

const StoredSystem = struct {
    name: []const u8,
    sets: []const []const u8,
    after_sets: []const []const u8,
    before_sets: []const []const u8,
    owner_id: u64,
    stage: Stage,
    run: SystemFn,
    run_if: ?RunConditionFn,
    reads: []const []const u8,
    writes: []const []const u8,
    before: []const []const u8,
    after: []const []const u8,
    exclusive: bool,
    triggers_observers: bool,
    thread_affinity: ThreadAffinity,
    enabled: bool = true,
    /// World tick at which this system last ran; drives `.added`/`.changed` query filters.
    last_run_tick: u64 = 0,
    /// Owned per-instance `Local` storage; freed with the system.
    local_state: ?LocalState = null,
};

/// Errors returned when adding systems, resolving stage schedules, or stepping frames.
pub const SchedulerError = error{
    DuplicateSystem,
    DependencyCycle,
    UnknownSystemDependency,
    InvalidSelfDependency,
    InvalidCrossStageDependency,
    UnknownSystemSet,
    UnknownSystem,
    SystemStageMismatch,
    InvalidDeltaTime,
    InvalidFixedTimestep,
    OutOfMemory,
};

/// Counters of how systems were executed. They accumulate across frames until `Scheduler.resetStats`.
/// A system is counted only when it actually runs: skipped or gated systems are not counted.
pub const Stats = struct {
    /// Systems run one at a time on the calling thread.
    serial_systems: u64 = 0,
    /// Concurrent runs: groups of two or more systems dispatched to workers together.
    parallel_runs: u64 = 0,
    /// Systems that ran inside a concurrent run. Together with `serial_systems`, this totals every run.
    parallel_systems: u64 = 0,
};

/// One resolved ordering constraint: system `from` runs before system `to`. Both are indices into the
/// stage's registration list.
pub const Edge = struct {
    from: usize,
    to: usize,
};

/// Serial order, parallel batch boundaries and ordering edges of one stage, as the scheduler resolves
/// them from its registrations. Produced by `Scheduler.computeStageGraph`; free it with `deinit`.
pub const StageGraph = struct {
    allocator: std.mem.Allocator,
    /// System indices in serial execution order.
    order: []usize,
    /// Exclusive end offset of each parallel batch within `order`, as in `Scheduler.BatchPlan`.
    batch_ends: []usize,
    /// Resolved ordering edges, sorted by `from` then `to`, without duplicates. Edges produced by set
    /// membership (`sets`, `before_sets`, `after_sets`) appear here next to explicit `before`/`after`.
    edges: []Edge,

    /// Frees `order`, `batch_ends` and `edges` with the allocator the graph was computed with.
    pub fn deinit(self: *StageGraph) void {
        self.allocator.free(self.order);
        self.allocator.free(self.batch_ends);
        self.allocator.free(self.edges);
    }
};

/// Deterministic stage-based system scheduler with fixed-timestep accumulator.
pub const Scheduler = struct {
    /// Default budget for inline event storage and growth headroom in one parallel system batch.
    /// Batches that exceed it use serial execution, preserving EventBus semantics without buffers.
    pub const default_parallel_event_buffer_budget_bytes = 16 * 1024 * 1024;

    allocator: std.mem.Allocator,
    stages: [Stage.count]std.ArrayList(StoredSystem),
    execution_order: [Stage.count]std.ArrayList(usize),
    dirty: [Stage.count]bool,
    fixed_dt: f64,
    max_fixed_steps: u32,
    accumulator: f64,
    render_extract_enabled: bool,
    parallel_event_buffer_budget_bytes: usize,
    /// When set, conflict-free systems that opted in (`thread_affinity` `.worker` or `.any`) run
    /// concurrently on this `Io`'s thread pool (see `setParallel`). Null keeps execution serial.
    io: ?std.Io = null,
    /// Cached `parallelBatches` plan per stage, rebuilt whenever the stage's schedule changes.
    batch_plans: [Stage.count]?BatchPlan = @splat(null),
    /// Execution counters; see `Stats`. Read them directly, and call `resetStats` to clear them.
    stats: Stats = .{},

    /// Initializes a `Scheduler` with `fixed_dt = 1/60` s, `max_fixed_steps = 8`, and serial execution.
    pub fn init(allocator: std.mem.Allocator) Scheduler {
        var self = Scheduler{
            .allocator = allocator,
            .stages = undefined,
            .execution_order = undefined,
            .dirty = undefined,
            .fixed_dt = 1.0 / 60.0,
            .max_fixed_steps = 8,
            .accumulator = 0.0,
            .render_extract_enabled = false,
            .parallel_event_buffer_budget_bytes = default_parallel_event_buffer_budget_bytes,
            .io = null,
            .batch_plans = @splat(null),
        };
        for (&self.stages) |*s| s.* = .empty;
        for (&self.execution_order) |*o| o.* = .empty;
        for (&self.dirty) |*d| d.* = false;
        return self;
    }

    fn dupeStringSlice(allocator: std.mem.Allocator, src: []const []const u8) ![]const []const u8 {
        if (src.len == 0) return &.{};
        const out = try allocator.alloc([]const u8, src.len);
        var initialized: usize = 0;
        errdefer {
            for (out[0..initialized]) |s| allocator.free(s);
            allocator.free(out);
        }
        for (src, 0..) |s, i| {
            out[i] = try allocator.dupe(u8, s);
            initialized += 1;
        }
        return out;
    }

    fn freeStringSlice(allocator: std.mem.Allocator, slice: []const []const u8) void {
        if (slice.len == 0) return;
        for (slice) |s| allocator.free(s);
        allocator.free(slice);
    }

    /// Frees all cached batch plans, execution orders, and copied system metadata.
    pub fn deinit(self: *Scheduler) void {
        for (&self.batch_plans) |*p| {
            if (p.*) |*plan| plan.deinit();
            p.* = null;
        }
        for (0..Stage.count) |i| {
            for (self.stages[i].items) |sys| freeStoredSystem(self.allocator, sys);
            self.stages[i].deinit(self.allocator);
            self.execution_order[i].deinit(self.allocator);
        }
    }

    /// Registers a system in `desc.stage` (copying all slices) and marks that stage dirty.
    /// Returns `error.DuplicateSystem` if `desc.name` is already registered in any stage.
    pub fn addSystem(self: *Scheduler, desc: SystemDescriptor) !void {
        if (self.hasSystem(desc.name)) return error.DuplicateSystem;
        const s_idx = @backingInt(desc.stage);
        const stored = try self.copySystem(desc);
        errdefer self.freeSystem(stored);
        try self.stages[s_idx].append(self.allocator, stored);
        self.dirty[s_idx] = true;
        self.dropBatchPlan(s_idx);
    }

    /// Replaces the complete descriptor of a registered system.
    /// The replacement must stay in the original stage; its change-detection tick is reset.
    pub fn replaceSystem(self: *Scheduler, desc: SystemDescriptor) !void {
        const old_stage = desc.stage;
        const index = self.findSystemIndex(old_stage, desc.name) orelse {
            if (self.findSystemStage(desc.name) != null) return error.SystemStageMismatch;
            return error.UnknownSystem;
        };
        const replacement = try self.copySystem(desc);
        const old = self.stages[@backingInt(old_stage)].items[index];
        self.stages[@backingInt(old_stage)].items[index] = replacement;
        self.freeSystem(old);
        const stage_index = @backingInt(old_stage);
        self.dirty[stage_index] = true;
        self.dropBatchPlan(stage_index);
    }

    /// Replaces only a system callback while retaining ownership and all scheduling metadata.
    pub fn replaceSystemCallback(self: *Scheduler, name: []const u8, run: SystemFn) !void {
        const stage = self.findSystemStage(name) orelse return error.UnknownSystem;
        const stage_index = @backingInt(stage);
        const index = self.findSystemIndex(stage, name).?;
        self.stages[stage_index].items[index].run = run;
        self.stages[stage_index].items[index].last_run_tick = 0;
        self.dirty[stage_index] = true;
        self.dropBatchPlan(stage_index);
    }

    /// Removes a registered system and invalidates its compiled stage and parallel plan.
    pub fn removeSystem(self: *Scheduler, name: []const u8) bool {
        const stage = self.findSystemStage(name) orelse return false;
        const stage_index = @backingInt(stage);
        const index = self.findSystemIndex(stage, name).?;
        const removed = self.stages[stage_index].orderedRemove(index);
        self.freeSystem(removed);
        self.dirty[stage_index] = true;
        self.dropBatchPlan(stage_index);
        return true;
    }

    /// Removes every system registered by `owner_id`, returning the number removed.
    pub fn removeSystemsByOwner(self: *Scheduler, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        var removed_count: usize = 0;
        for (0..Stage.count) |stage_index| {
            var index = self.stages[stage_index].items.len;
            while (index > 0) {
                index -= 1;
                if (self.stages[stage_index].items[index].owner_id != owner_id) continue;
                const removed = self.stages[stage_index].orderedRemove(index);
                self.freeSystem(removed);
                removed_count += 1;
                self.dirty[stage_index] = true;
                self.dropBatchPlan(stage_index);
            }
        }
        return removed_count;
    }

    fn findSystemStage(self: *const Scheduler, name: []const u8) ?Stage {
        for (self.stages, 0..) |stage, stage_index| {
            for (stage.items) |system| {
                if (std.mem.eql(u8, system.name, name)) return @fromBackingInt(@intCast(stage_index));
            }
        }
        return null;
    }

    fn findSystemIndex(self: *const Scheduler, stage: Stage, name: []const u8) ?usize {
        for (self.stages[@backingInt(stage)].items, 0..) |system, index| {
            if (std.mem.eql(u8, system.name, name)) return index;
        }
        return null;
    }

    fn copySystem(self: *const Scheduler, desc: SystemDescriptor) !StoredSystem {
        const name_copy = try self.allocator.dupe(u8, desc.name);
        errdefer self.allocator.free(name_copy);
        const sets_copy = try dupeStringSlice(self.allocator, desc.sets);
        errdefer freeStringSlice(self.allocator, sets_copy);
        const after_sets_copy = try dupeStringSlice(self.allocator, desc.after_sets);
        errdefer freeStringSlice(self.allocator, after_sets_copy);
        const before_sets_copy = try dupeStringSlice(self.allocator, desc.before_sets);
        errdefer freeStringSlice(self.allocator, before_sets_copy);
        const reads_copy = try dupeStringSlice(self.allocator, desc.reads);
        errdefer freeStringSlice(self.allocator, reads_copy);
        const writes_copy = try dupeStringSlice(self.allocator, desc.writes);
        errdefer freeStringSlice(self.allocator, writes_copy);
        const before_copy = try dupeStringSlice(self.allocator, desc.before);
        errdefer freeStringSlice(self.allocator, before_copy);
        const after_copy = try dupeStringSlice(self.allocator, desc.after);
        errdefer freeStringSlice(self.allocator, after_copy);
        // Every stored copy starts from zeroed state. `replaceSystem` therefore resets `Local` state,
        // while `replaceSystemCallback` keeps the existing block.
        const local_state: ?LocalState = if (desc.local_state_size) |size| try allocLocalState(self.allocator, size) else null;
        errdefer if (local_state) |bytes| self.allocator.free(bytes);
        return .{
            .name = name_copy,
            .sets = sets_copy,
            .after_sets = after_sets_copy,
            .before_sets = before_sets_copy,
            .owner_id = desc.owner_id,
            .stage = desc.stage,
            .run = desc.run,
            .run_if = desc.run_if,
            .reads = reads_copy,
            .writes = writes_copy,
            .before = before_copy,
            .after = after_copy,
            .exclusive = desc.exclusive,
            .triggers_observers = desc.triggers_observers,
            .thread_affinity = desc.thread_affinity,
            .enabled = true,
            .last_run_tick = 0,
            .local_state = local_state,
        };
    }

    fn freeSystem(self: *Scheduler, system: StoredSystem) void {
        freeStoredSystem(self.allocator, system);
    }

    /// Returns whether a system with this identifier is registered in any stage.
    pub fn hasSystem(self: *const Scheduler, name: []const u8) bool {
        for (self.stages) |stage| {
            for (stage.items) |system| {
                if (std.mem.eql(u8, system.name, name)) return true;
            }
        }
        return false;
    }

    /// Returns whether a registered system is enabled for execution.
    pub fn isSystemEnabled(self: *const Scheduler, name: []const u8) ?bool {
        const stage = self.findSystemStage(name) orelse return null;
        const index = self.findSystemIndex(stage, name).?;
        return self.stages[@backingInt(stage)].items[index].enabled;
    }

    /// Enables or disables a system without removing its ordering node from the schedule graph.
    pub fn setSystemEnabled(self: *Scheduler, name: []const u8, enabled: bool) !void {
        const stage = self.findSystemStage(name) orelse return error.UnknownSystem;
        const stage_index = @backingInt(stage);
        const index = self.findSystemIndex(stage, name).?;
        self.stages[stage_index].items[index].enabled = enabled;
    }

    fn containsName(names: []const []const u8, name: []const u8) bool {
        for (names) |item| if (std.mem.eql(u8, item, name)) return true;
        return false;
    }

    fn addEdge(allocator: std.mem.Allocator, adj: []std.ArrayList(usize), indegree: []usize, from: usize, to: usize) !void {
        // Set membership and explicit system constraints can describe the same edge.
        for (adj[from].items) |existing| if (existing == to) return;
        try adj[from].append(allocator, to);
        indegree[to] += 1;
    }

    /// Returns whether a system belongs to a named set in the requested stage.
    pub fn hasSystemInSet(self: *const Scheduler, stage: Stage, set_id: []const u8, system_name: []const u8) bool {
        for (self.stages[@backingInt(stage)].items) |sys| {
            if (std.mem.eql(u8, sys.name, system_name)) return containsName(sys.sets, set_id);
        }
        return false;
    }

    /// Topologically sorts `stage` systems using Kahn's algorithm (preserving insertion order on ties).
    /// Rejects self, cross-stage, unknown, or cyclic dependencies (`error.DependencyCycle`).
    pub fn buildStageSchedule(self: *Scheduler, stage: Stage) !void {
        const s_idx = @backingInt(stage);
        self.execution_order[s_idx].clearRetainingCapacity();
        var graph = try self.computeStageGraph(stage, self.allocator);
        defer graph.deinit();
        try self.execution_order[s_idx].appendSlice(self.allocator, graph.order);
        self.dirty[s_idx] = false;
    }

    /// Resolves the serial order, batch boundaries and ordering edges of `stage` from its current
    /// registrations. It never touches the cached schedule, so it also works on a dirty stage and is
    /// what `buildStageSchedule` and `parallelBatches` use. Fails with the same errors as
    /// `buildStageSchedule` when the constraints are invalid. Result slices use `allocator`.
    pub fn computeStageGraph(self: *const Scheduler, stage: Stage, allocator: std.mem.Allocator) !StageGraph {
        const s_idx = @backingInt(stage);
        const systems = self.stages[s_idx].items;
        const n = systems.len;

        // Adjacency matrix / edges: u -> v means u runs before v
        const adj = try allocator.alloc(std.ArrayList(usize), n);
        defer {
            for (adj) |*list| list.deinit(allocator);
            allocator.free(adj);
        }
        for (adj) |*list| list.* = .empty;

        const indegree = try allocator.alloc(usize, n);
        defer allocator.free(indegree);
        @memset(indegree, 0);

        for (systems, 0..) |sys, i| {
            for (sys.before) |target_name| {
                if (std.mem.eql(u8, target_name, sys.name)) return error.InvalidSelfDependency;
                var found = false;
                for (systems, 0..) |other, j| {
                    if (i != j and std.mem.eql(u8, other.name, target_name)) {
                        try addEdge(allocator, adj, indegree, i, j);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    for (0..Stage.count) |other_stage| {
                        if (other_stage == s_idx) continue;
                        for (self.stages[other_stage].items) |other| {
                            if (std.mem.eql(u8, other.name, target_name)) {
                                return error.InvalidCrossStageDependency;
                            }
                        }
                    }
                    return error.UnknownSystemDependency;
                }
            }
            for (sys.after) |dep_name| {
                if (std.mem.eql(u8, dep_name, sys.name)) return error.InvalidSelfDependency;
                var found = false;
                for (systems, 0..) |other, j| {
                    if (i != j and std.mem.eql(u8, other.name, dep_name)) {
                        try addEdge(allocator, adj, indegree, j, i);
                        found = true;
                        break;
                    }
                }
                if (!found) {
                    for (0..Stage.count) |other_stage| {
                        if (other_stage == s_idx) continue;
                        for (self.stages[other_stage].items) |other| {
                            if (std.mem.eql(u8, other.name, dep_name)) {
                                return error.InvalidCrossStageDependency;
                            }
                        }
                    }
                    return error.UnknownSystemDependency;
                }
            }
            for (sys.after_sets) |set_id| {
                var found = false;
                for (systems, 0..) |other, j| {
                    if (j != i and containsName(other.sets, set_id)) {
                        try addEdge(allocator, adj, indegree, j, i);
                        found = true;
                    }
                }
                if (!found) try self.validateSetStage(set_id, s_idx);
            }
            for (sys.before_sets) |set_id| {
                var found = false;
                for (systems, 0..) |other, j| {
                    if (j != i and containsName(other.sets, set_id)) {
                        try addEdge(allocator, adj, indegree, i, j);
                        found = true;
                    }
                }
                if (!found) try self.validateSetStage(set_id, s_idx);
            }
        }

        // Kahn's algorithm preserving insertion order for zero-indegree nodes
        const visited = try allocator.alloc(bool, n);
        defer allocator.free(visited);
        @memset(visited, false);

        var order: std.ArrayList(usize) = .empty;
        errdefer order.deinit(allocator);
        var processed: usize = 0;
        while (processed < n) {
            var picked: ?usize = null;
            for (0..n) |i| {
                if (!visited[i] and indegree[i] == 0) {
                    picked = i;
                    break;
                }
            }
            const u = picked orelse return error.DependencyCycle;
            visited[u] = true;
            try order.append(allocator, u);
            processed += 1;

            for (adj[u].items) |v| {
                indegree[v] -= 1;
            }
        }

        var edges: std.ArrayList(Edge) = .empty;
        errdefer edges.deinit(allocator);
        for (adj, 0..) |list, from| {
            for (list.items) |to| try edges.append(allocator, .{ .from = from, .to = to });
        }
        std.mem.sort(Edge, edges.items, {}, edgeLessThan);

        const owned_order = try order.toOwnedSlice(allocator);
        errdefer allocator.free(owned_order);
        const batch_ends = try self.batchEnds(stage, owned_order, allocator);
        errdefer allocator.free(batch_ends);
        return .{
            .allocator = allocator,
            .order = owned_order,
            .batch_ends = batch_ends,
            .edges = try edges.toOwnedSlice(allocator),
        };
    }

    fn edgeLessThan(_: void, a: Edge, b: Edge) bool {
        if (a.from != b.from) return a.from < b.from;
        return a.to < b.to;
    }

    fn validateSetStage(self: *const Scheduler, set_id: []const u8, stage_index: usize) !void {
        for (self.stages, 0..) |other_stage, other_index| {
            if (other_index == stage_index) continue;
            for (other_stage.items) |other| {
                if (containsName(other.sets, set_id)) return error.InvalidCrossStageDependency;
            }
        }
        return error.UnknownSystemSet;
    }

    /// Builds sorted execution schedules for all stages.
    pub fn buildAll(self: *Scheduler) !void {
        for (0..Stage.count) |i| {
            try self.buildStageSchedule(@fromBackingInt(@intCast(i)));
        }
    }

    /// Returns `true` if `a` and `b` cannot run concurrently due to exclusivity, observers, or read/write key overlap.
    pub fn hasWriteConflict(a: SystemDescriptor, b: SystemDescriptor) bool {
        if (a.exclusive or b.exclusive or a.triggers_observers or b.triggers_observers) return true;
        for (a.writes) |wa| {
            for (b.writes) |wb| {
                if (std.mem.eql(u8, wa, wb)) return true;
            }
            for (b.reads) |rb| {
                if (std.mem.eql(u8, wa, rb)) return true;
            }
        }
        for (b.writes) |wb| {
            for (a.reads) |ra| {
                if (std.mem.eql(u8, wb, ra)) return true;
            }
        }
        return false;
    }

    /// Execution order of a stage grouped into batches whose members have no read/write conflicts
    /// and no ordering edges between them, so each batch could run concurrently and still produce
    /// the serial result. Batches are contiguous slices of the serial order, which keeps serial
    /// execution a valid fallback. See `parallelBatches`.
    pub const BatchPlan = struct {
        allocator: std.mem.Allocator,
        /// System indices in serial execution order.
        order: []usize,
        /// Exclusive end offset of each batch within `order`.
        batch_ends: []usize,

        /// Frees the planned `order` and `batch_ends` slices.
        pub fn deinit(self: *BatchPlan) void {
            self.allocator.free(self.order);
            self.allocator.free(self.batch_ends);
        }

        /// Returns the number of parallelizable batches in this plan.
        pub fn batchCount(self: *const BatchPlan) usize {
            return self.batch_ends.len;
        }

        /// System indices (into the stage's system list) of batch `i`.
        pub fn batch(self: *const BatchPlan, i: usize) []const usize {
            const start = if (i == 0) 0 else self.batch_ends[i - 1];
            return self.order[start..self.batch_ends[i]];
        }
    };

    fn asDescriptor(sys: StoredSystem) SystemDescriptor {
        return .{
            .name = sys.name,
            .sets = sys.sets,
            .after_sets = sys.after_sets,
            .before_sets = sys.before_sets,
            .owner_id = sys.owner_id,
            .stage = sys.stage,
            .run = sys.run,
            .run_if = sys.run_if,
            .reads = sys.reads,
            .writes = sys.writes,
            .before = sys.before,
            .after = sys.after,
            .exclusive = sys.exclusive,
            .triggers_observers = sys.triggers_observers,
            .thread_affinity = sys.thread_affinity,
            .local_state_size = if (sys.local_state) |bytes| bytes.len else null,
        };
    }

    fn hasOrderEdge(a: StoredSystem, b: StoredSystem) bool {
        for (a.before) |n| if (std.mem.eql(u8, n, b.name)) return true;
        for (b.after) |n| if (std.mem.eql(u8, n, a.name)) return true;
        for (b.before) |n| if (std.mem.eql(u8, n, a.name)) return true;
        for (a.after) |n| if (std.mem.eql(u8, n, b.name)) return true;
        for (a.before_sets) |set_id| if (containsName(b.sets, set_id)) return true;
        for (b.after_sets) |set_id| if (containsName(a.sets, set_id)) return true;
        for (b.before_sets) |set_id| if (containsName(a.sets, set_id)) return true;
        for (a.after_sets) |set_id| if (containsName(b.sets, set_id)) return true;
        return false;
    }

    /// Plans safe concurrency for `stage` (building the schedule first if needed). This is analysis
    /// only: `runStage` still executes serially until a worker pool consumes the plan.
    pub fn parallelBatches(self: *Scheduler, stage: Stage) !BatchPlan {
        const s_idx = @backingInt(stage);
        if (self.dirty[s_idx]) try self.buildStageSchedule(stage);
        const order = try self.allocator.dupe(usize, self.execution_order[s_idx].items);
        errdefer self.allocator.free(order);
        const batch_ends = try self.batchEnds(stage, order, self.allocator);
        return .{ .allocator = self.allocator, .order = order, .batch_ends = batch_ends };
    }

    /// Exclusive end offset of each parallel batch of `order`, which is the serial order of `stage`.
    /// Batches are greedy and contiguous: a system joins the open batch only when it conflicts with no
    /// member and has no ordering edge to or from one. The result uses `allocator`.
    fn batchEnds(self: *const Scheduler, stage: Stage, order: []const usize, allocator: std.mem.Allocator) ![]usize {
        const systems = self.stages[@backingInt(stage)].items;
        var ends: std.ArrayList(usize) = .empty;
        errdefer ends.deinit(allocator);

        var batch_start: usize = 0;
        for (order, 0..) |sys_idx, pos| {
            var fits = true;
            for (order[batch_start..pos]) |member| {
                if (hasWriteConflict(asDescriptor(systems[member]), asDescriptor(systems[sys_idx])) or
                    hasOrderEdge(systems[member], systems[sys_idx]))
                {
                    fits = false;
                    break;
                }
            }
            if (!fits) {
                try ends.append(allocator, pos);
                batch_start = pos;
            }
        }
        if (order.len > 0) try ends.append(allocator, order.len);
        return ends.toOwnedSlice(allocator);
    }

    /// Full snapshot used to undo plugin system mutations after failed initialization.
    pub const Checkpoint = struct {
        allocator: std.mem.Allocator,
        stages: [Stage.count]std.ArrayList(StoredSystem),

        /// Frees all cloned system descriptors stored in this checkpoint.
        pub fn deinit(self: *Checkpoint) void {
            for (&self.stages) |*stage| {
                for (stage.items) |system| freeStoredSystem(self.allocator, system);
                stage.deinit(self.allocator);
                stage.* = .empty;
            }
        }
    };

    /// Captures a deep snapshot of all stage systems, enabled flags, `last_run_tick` cursors, and
    /// per-instance `Local` state.
    pub fn checkpoint(self: *const Scheduler) !Checkpoint {
        var cp = Checkpoint{ .allocator = self.allocator, .stages = undefined };
        for (&cp.stages) |*stage| stage.* = .empty;
        errdefer cp.deinit();
        for (0..Stage.count) |i| {
            try cp.stages[i].ensureTotalCapacity(self.allocator, self.stages[i].items.len);
            for (self.stages[i].items) |system| {
                var copy = try self.copySystem(asDescriptor(system));
                copy.enabled = system.enabled;
                copy.last_run_tick = system.last_run_tick;
                if (system.local_state) |src| @memcpy(copy.local_state.?, src);
                cp.stages[i].appendAssumeCapacity(copy);
            }
        }
        return cp;
    }

    /// Restores every system descriptor and its change-detection state from `cp`.
    pub fn rollbackTo(self: *Scheduler, cp: *Checkpoint) void {
        for (0..Stage.count) |i| {
            for (self.stages[i].items) |system| self.freeSystem(system);
            self.stages[i].deinit(self.allocator);
            self.stages[i] = cp.stages[i];
            cp.stages[i] = .empty;
            self.execution_order[i].clearRetainingCapacity();
            self.dirty[i] = true;
            self.dropBatchPlan(i);
        }
    }

    /// Rejects non-finite or non-positive fixed timesteps before they can poison the accumulator.
    fn validateFixedTimestep(self: *const Scheduler) !void {
        if (!std.math.isFinite(self.fixed_dt) or self.fixed_dt <= 0.0) return error.InvalidFixedTimestep;
    }

    /// Clears `stats` so the next counts start from zero.
    pub fn resetStats(self: *Scheduler) void {
        self.stats = .{};
    }

    /// Enables (non-null) or disables (null) concurrent execution of eligible systems on `io`'s
    /// thread pool (for example a `std.Io.Threaded`). Results are identical to serial execution as
    /// long as every system truthfully declares its `reads`/`writes` and parallel systems only
    /// touch the world through queries, `get`, and their own `CommandBuffer` (structural mutation
    /// during a parallel phase fails with `error.MutationDuringParallelPhase`). Event posts are
    /// buffered per system and merged by schedule order; diagnostics and resources are not
    /// synchronized, so parallel systems must not mutate shared diagnostics or resources.
    pub fn setParallel(self: *Scheduler, io: ?std.Io) void {
        self.io = io;
    }

    fn dropBatchPlan(self: *Scheduler, s_idx: usize) void {
        if (self.batch_plans[s_idx]) |*p| p.deinit();
        self.batch_plans[s_idx] = null;
    }

    fn isParallelEligible(sys: StoredSystem) bool {
        return sys.enabled and !sys.exclusive and !sys.triggers_observers and (sys.thread_affinity == .worker or sys.thread_affinity == .any);
    }

    fn advanceSkippedStage(self: *Scheduler, stage: Stage, tick: u64) void {
        for (self.stages[@backingInt(stage)].items) |*sys| sys.last_run_tick = tick;
    }

    /// Runs one system serially with its own change-detection tick.
    fn runOne(self: *Scheduler, ctx: *SystemContext, sys: *StoredSystem) !void {
        // Skipped systems observe the current cursor: re-enabling them does not replay removals
        // from the time they were disabled or gated off.
        if (!sys.enabled) {
            sys.last_run_tick = ctx.world.tick;
            return;
        }
        if (sys.run_if) |cond| {
            var condition_ctx = ctx.*;
            condition_ctx.tick = ctx.world.tick;
            condition_ctx.query_since = sys.last_run_tick;
            if (!cond(&condition_ctx)) {
                sys.last_run_tick = ctx.world.tick;
                return;
            }
        }
        self.stats.serial_systems += 1;
        // Each system gets its own tick so it sees changes made by others since it last ran,
        // but not its own writes from that run.
        ctx.world.advanceTick();
        ctx.world.query_since = sys.last_run_tick;
        const run_tick = ctx.world.tick;
        ctx.tick = run_tick;
        ctx.query_since = sys.last_run_tick;
        // The block belongs to the stored system; never leave a pointer to it in the shared context.
        ctx.local_state = sys.local_state;
        defer ctx.local_state = null;
        setDebugName(ctx, sys.name);
        defer setDebugName(ctx, "");
        try sys.run(ctx);
        sys.last_run_tick = run_tick;
    }

    fn runTask(run: SystemFn, c: *SystemContext, err: *?anyerror) void {
        run(c) catch |e| {
            err.* = e;
        };
    }

    /// Walks the stage's batches; consecutive eligible systems inside a batch run concurrently, all
    /// others run serially in their original position.
    fn runStageParallel(self: *Scheduler, stage: Stage, ctx: *SystemContext) !void {
        const s_idx = @backingInt(stage);
        if (self.batch_plans[s_idx] == null) self.batch_plans[s_idx] = try self.parallelBatches(stage);
        const plan = &self.batch_plans[s_idx].?;
        const systems = self.stages[s_idx].items;
        for (0..plan.batchCount()) |b| {
            const members = plan.batch(b);
            var i: usize = 0;
            while (i < members.len) {
                var j = i;
                while (j < members.len and isParallelEligible(systems[members[j]])) j += 1;
                if (j - i >= 2) {
                    if (self.canBufferParallelEvents(j - i, ctx.events.max_queue_len)) {
                        try self.runParallelRun(members[i..j], systems, ctx);
                    } else {
                        for (members[i..j]) |sys_idx| try self.runOne(ctx, &systems[sys_idx]);
                    }
                    i = j;
                } else {
                    try self.runOne(ctx, &systems[members[i]]);
                    i += 1;
                }
            }
        }
    }

    fn canBufferParallelEvents(self: *const Scheduler, system_count: usize, queue_capacity: usize) bool {
        if (queue_capacity == 0) return true;
        const max_slots = self.parallel_event_buffer_budget_bytes / events_mod.EventPostBuffer.queued_event_storage_size / 2;
        return queue_capacity <= max_slots and system_count <= max_slots / queue_capacity;
    }

    fn runParallelRun(self: *Scheduler, idxs: []const usize, systems: []StoredSystem, ctx: *SystemContext) !void {
        const io = self.io.?;
        self.stats.parallel_runs += 1;
        self.stats.parallel_systems += idxs.len;
        const n = idxs.len;
        const ctxs = try self.allocator.alloc(SystemContext, n);
        defer self.allocator.free(ctxs);
        const bufs = try self.allocator.alloc(commands_mod.CommandBuffer, n);
        defer self.allocator.free(bufs);
        const errs = try self.allocator.alloc(?anyerror, n);
        defer self.allocator.free(errs);
        const ticks = try self.allocator.alloc(u64, n);
        defer self.allocator.free(ticks);
        const active = try self.allocator.alloc(bool, n);
        defer self.allocator.free(active);
        const buffer_initialized = try self.allocator.alloc(bool, n);
        defer self.allocator.free(buffer_initialized);
        @memset(buffer_initialized, false);
        const event_buffers = try self.allocator.alloc(events_mod.EventPostBuffer, n);
        for (0..n) |k| {
            event_buffers[k] = events_mod.EventPostBuffer.init(
                ctx.events.allocator,
                ctx.events.max_queue_len,
                ctx.events.overflow_policy,
            );
        }
        defer {
            for (event_buffers) |*buffer| buffer.deinit();
            self.allocator.free(event_buffers);
        }
        const event_views = try self.allocator.alloc(events_mod.EventBus, n);
        defer self.allocator.free(event_views);
        for (0..n) |k| {
            event_views[k] = events_mod.EventBus.initPostBuffer(ctx.events.allocator, &event_buffers[k]);
        }

        defer for (bufs, buffer_initialized) |*buffer, initialized| {
            if (initialized) buffer.deinit();
        };
        const condition_tick = ctx.world.tick;
        for (idxs, 0..) |sys_idx, k| {
            ctxs[k] = ctx.*;
            ctxs[k].tick = condition_tick;
            ctxs[k].query_since = systems[sys_idx].last_run_tick;
            active[k] = if (systems[sys_idx].run_if) |cond| cond(&ctxs[k]) else true;
            if (!active[k]) {
                systems[sys_idx].last_run_tick = condition_tick;
            }
            errs[k] = null;
        }
        for (idxs, 0..) |sys_idx, k| {
            if (!active[k]) continue;
            ctx.world.advanceTick();
            ticks[k] = ctx.world.tick;
            bufs[k] = commands_mod.CommandBuffer.init(self.allocator);
            buffer_initialized[k] = true;
            errs[k] = null;
            ctxs[k].commands = &bufs[k];
            ctxs[k].events = &event_views[k];
            ctxs[k].tick = ticks[k];
            ctxs[k].query_since = systems[sys_idx].last_run_tick;
            // Each system owns its state block, so parallel runs never share `Local` storage.
            ctxs[k].local_state = systems[sys_idx].local_state;
            setDebugName(&ctxs[k], systems[sys_idx].name);
        }

        @atomicStore(bool, &ctx.world.parallel_phase, true, .release);
        var group: std.Io.Group = .init;
        for (idxs, 0..) |sys_idx, k| {
            if (!active[k]) continue;
            group.async(io, runTask, .{ systems[sys_idx].run, &ctxs[k], &errs[k] });
        }
        const awaited = group.await(io);
        @atomicStore(bool, &ctx.world.parallel_phase, false, .release);
        awaited catch return error.Canceled;

        // Deterministic outcome: the first failing system in schedule order wins; commands are
        // merged in schedule order, so results never depend on thread timing.
        for (errs) |e| if (e) |err| return err;
        for (idxs, 0..) |sys_idx, k| {
            if (!active[k]) continue;
            systems[sys_idx].last_run_tick = ticks[k];
            try ctx.commands.append(&ctxs[k].commands.*);
        }
        for (0..n) |k| try ctx.events.mergePostBuffer(&event_buffers[k]);
    }

    /// Rebuilds `stage` if dirty, runs enabled systems (serially or via `io`), applies `ctx.commands`,
    /// advances world ticks, and prunes stale removal records.
    pub fn runStage(self: *Scheduler, stage: Stage, ctx: *SystemContext) !void {
        if (stage == .render_extract and !self.render_extract_enabled) {
            self.advanceSkippedStage(stage, ctx.world.tick);
            return;
        }

        const s_idx = @backingInt(stage);
        const was_dirty = self.dirty[s_idx];
        if (was_dirty) {
            try self.buildStageSchedule(stage);
        }

        {
            errdefer ctx.commands.clear();
            // Outside systems, queries see every change.
            defer ctx.world.query_since = 0;
            defer {
                ctx.tick = 0;
                ctx.query_since = 0;
            }
            if (was_dirty) self.dropBatchPlan(s_idx);
            if (self.io != null) {
                try self.runStageParallel(stage, ctx);
            } else {
                const systems = self.stages[s_idx].items;
                for (self.execution_order[s_idx].items) |sys_idx| try self.runOne(ctx, &systems[sys_idx]);
            }
        }
        // Give out-of-system writes and the command flush fresh ticks of their own.
        ctx.world.advanceTick();
        try ctx.commands.apply(ctx.world, ctx.events);
        ctx.world.advanceTick();
        // Removal events older than every system's last run can no longer be observed.
        var oldest: u64 = std.math.maxInt(u64);
        var any = false;
        for (self.stages, 0..) |stage_systems, stage_index| {
            if (stage_index == @backingInt(Stage.startup) or stage_index == @backingInt(Stage.shutdown)) continue;
            for (stage_systems.items) |sys| {
                oldest = @min(oldest, sys.last_run_tick);
                any = true;
            }
        }
        ctx.world.pruneRemoved(if (any) oldest else std.math.maxInt(u64));
    }

    /// Executes exactly one `.fixed_update` tick deterministically (no accumulator)
    /// and drains any events emitted during the tick.
    pub fn stepFixedTick(self: *Scheduler, ctx: *SystemContext) !void {
        try self.validateFixedTimestep();
        ctx.dt = @floatCast(self.fixed_dt);
        ctx.fixed_dt = @floatCast(self.fixed_dt);
        ctx.fixed_alpha = 1.0;
        self.advanceSkippedStage(.pre_update, ctx.world.tick);
        self.advanceSkippedStage(.update, ctx.world.tick);
        self.advanceSkippedStage(.post_update, ctx.world.tick);
        self.advanceSkippedStage(.render_extract, ctx.world.tick);
        try self.runStage(.fixed_update, ctx);
        _ = ctx.events.drain();
    }

    /// Advances one frame (`pre_update`, clamped `.fixed_update` ticks from `frame_dt`, `update`,
    /// `post_update`, optional `render_extract`), drains `ctx.events`, and returns the fixed step count.
    pub fn stepFrame(self: *Scheduler, frame_dt: f64, ctx: *SystemContext) !u32 {
        if (!std.math.isFinite(frame_dt) or frame_dt < 0.0) {
            return error.InvalidDeltaTime;
        }
        try self.validateFixedTimestep();
        ctx.dt = @floatCast(frame_dt);
        ctx.fixed_dt = @floatCast(self.fixed_dt);

        // A failing stage aborts the frame; drop accumulated time so a retry cannot replay it.
        errdefer self.accumulator = 0.0;
        try self.runStage(.pre_update, ctx);

        self.accumulator += frame_dt;
        var fixed_steps: u32 = 0;
        ctx.dt = @floatCast(self.fixed_dt);
        while (self.accumulator >= self.fixed_dt and fixed_steps < self.max_fixed_steps) {
            try self.runStage(.fixed_update, ctx);
            self.accumulator -= self.fixed_dt;
            fixed_steps += 1;
        }
        if (fixed_steps == self.max_fixed_steps and self.accumulator >= self.fixed_dt) {
            // Prevent spiral of death by clamping excess accumulator
            self.accumulator = 0.0;
        }

        ctx.fixed_alpha = if (self.fixed_dt > 0.0)
            std.math.clamp(@as(f32, @floatCast(self.accumulator / self.fixed_dt)), 0.0, 1.0)
        else
            0.0;
        ctx.dt = @floatCast(frame_dt);
        try self.runStage(.update, ctx);
        try self.runStage(.post_update, ctx);
        if (self.render_extract_enabled) {
            try self.runStage(.render_extract, ctx);
        } else {
            self.advanceSkippedStage(.render_extract, ctx.world.tick);
        }
        _ = ctx.events.drain();
        return fixed_steps;
    }
};

fn freeStoredSystem(allocator: std.mem.Allocator, system: StoredSystem) void {
    allocator.free(system.name);
    Scheduler.freeStringSlice(allocator, system.sets);
    Scheduler.freeStringSlice(allocator, system.after_sets);
    Scheduler.freeStringSlice(allocator, system.before_sets);
    Scheduler.freeStringSlice(allocator, system.reads);
    Scheduler.freeStringSlice(allocator, system.writes);
    Scheduler.freeStringSlice(allocator, system.before);
    Scheduler.freeStringSlice(allocator, system.after);
    if (system.local_state) |bytes| allocator.free(bytes);
}

/// Records the name of the system about to run, for typed-parameter diagnostics. Does nothing outside
/// Debug builds, where the field does not exist.
fn setDebugName(ctx: *SystemContext, name: []const u8) void {
    if (comptime DebugSystemName != void) ctx.debug_system_name = name;
}

/// Allocates zero-filled `Local` state for one system instance.
fn allocLocalState(allocator: std.mem.Allocator, size: usize) !LocalState {
    const bytes = try allocator.alignedAlloc(u8, std.mem.Alignment.fromByteUnits(local_state_alignment), size);
    @memset(bytes, 0);
    return bytes;
}
