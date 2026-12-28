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
//! - Custom schedules (A04): named schedules registered beside the stages. A `manual` schedule runs only
//!   through `runManualSchedule`. An `automatic` schedule is placed in the frame plan
//!   (`schedule/plan.zig`) by edges and runs from `stepFrame` or `stepFixedTick`. Custom schedules use the
//!   same lane executor as the stages, so sets, `run_if`, parallel batches and command barriers behave alike.

const std = @import("std");
const builtin = @import("builtin");
const world_mod = @import("world.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const resources_mod = @import("resources.zig");
const diagnostics_mod = @import("diagnostics.zig");
const observers_mod = @import("observers.zig");
const registry_mod = @import("schedule/registry.zig");
const plan_mod = @import("schedule/plan.zig");
const profiling_mod = @import("profiling.zig");

/// Stable identifier of a schedule: a reserved stage or a custom schedule (see `schedule/registry.zig`).
pub const ScheduleId = registry_mod.ScheduleId;
/// Registration request for a custom schedule (see `App.registerSchedule`).
pub const ScheduleDescriptor = registry_mod.ScheduleDescriptor;
/// Whether a custom schedule runs manually or is placed in the frame plan.
pub const ScheduleExecution = registry_mod.ScheduleExecution;
/// Timing domain of an automatic custom schedule: once per frame, or once per fixed tick.
pub const ScheduleDomain = registry_mod.ScheduleDomain;
/// Compiled order of the frame pipeline (see `schedule/plan.zig`).
pub const SchedulePlan = plan_mod.SchedulePlan;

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

/// Returns the reserved schedule id of `stage`. The `Stage` enum itself does not change.
pub fn stageId(stage: Stage) ScheduleId {
    return ScheduleId.reserved(@backingInt(stage));
}

/// Returns the stage a reserved id names, or null for a custom schedule.
pub fn stageFromId(id: ScheduleId) ?Stage {
    if (!id.isReserved()) return null;
    const index: usize = id.key - 1;
    if (index >= Stage.count) return null;
    return @fromBackingInt(index);
}

/// Frame pipeline that the default loop runs, in order. `fixed_update` is the only fixed-domain node.
/// The frame plan starts from this chain and adds automatic custom schedules.
const frame_chain = [_]registry_mod.ChainNode{
    .{ .id = ScheduleId.reserved(@backingInt(Stage.pre_update)), .domain = .frame },
    .{ .id = ScheduleId.reserved(@backingInt(Stage.fixed_update)), .domain = .fixed },
    .{ .id = ScheduleId.reserved(@backingInt(Stage.update)), .domain = .frame },
    .{ .id = ScheduleId.reserved(@backingInt(Stage.post_update)), .domain = .frame },
    .{ .id = ScheduleId.reserved(@backingInt(Stage.render_extract)), .domain = .frame },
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

/// Text that explains why a system failed. A Zig error carries no payload, so a system adds what it knows with
/// `SystemContext.fail` and `SystemContext.addErrorContext`, and the scheduler hands the text on with the error.
/// Notes are kept in the order they were added, which is innermost first when callers add theirs in an `errdefer`.
pub const ErrorNotes = struct {
    /// Bytes kept per system run; later text is cut.
    pub const capacity = 512;
    const separator = "; ";

    buffer: [capacity]u8 = undefined,
    len: usize = 0,

    /// Appends one note. Never fails: text that does not fit is cut at a character boundary.
    pub fn add(self: *ErrorNotes, comptime fmt: []const u8, args: anytype) void {
        const start = self.len;
        if (start > 0) {
            if (capacity - start <= separator.len) return;
            @memcpy(self.buffer[start..][0..separator.len], separator);
            self.len += separator.len;
        }
        var writer = std.Io.Writer.fixed(self.buffer[self.len..]);
        const cut = if (writer.print(fmt, args)) |_| false else |_| true;
        self.len += writer.end;
        if (cut) {
            while (self.len > start and !std.unicode.utf8ValidateSlice(self.buffer[start..self.len])) self.len -= 1;
        }
    }

    /// The notes added since the system started; empty when there are none.
    pub fn text(self: *const ErrorNotes) []const u8 {
        return self.buffer[0..self.len];
    }
};

/// A system that returned an error. Every slice is valid only during the handler call.
pub const SystemFailure = struct {
    /// Name of the system that failed.
    system: []const u8,
    /// Name of the stage or custom schedule it ran in.
    schedule: []const u8,
    err: anyerror,
    /// Text the system attached (`ErrorNotes`); may be empty.
    context: []const u8,
    /// Log of the app that runs the schedule.
    diagnostics: *diagnostics_mod.Diagnostics,

    /// Writes one error record for this failure to `diagnostics`. A log that cannot allocate is ignored.
    pub fn log(self: *const SystemFailure) void {
        var buffer: [ErrorNotes.capacity + 512]u8 = undefined;
        const message = std.fmt.bufPrint(&buffer, "system '{s}' in '{s}' failed: {s}{s}{s}", .{
            self.system,
            self.schedule,
            @errorName(self.err),
            if (self.context.len > 0) ": " else "",
            self.context,
        }) catch buffer[0..];
        self.diagnostics.log(.err, "scheduler", message) catch {};
    }
};

/// What the scheduler does after a system failed.
pub const SystemErrorAction = enum {
    /// Stop the frame and return the error to the caller. The commands of the whole schedule run are dropped.
    propagate,
    /// Go on with the next system. The failed system runs again on the next frame.
    skip,
    /// Go on, and disable the failed system as `setSystemEnabled(name, false)` does.
    disable,
};

/// Decides what a system error does to the frame (`Scheduler.error_handler`). It runs on the thread that drives the
/// schedule, after a parallel group finished, once per failed system and in schedule order.
///
/// With `.skip` and `.disable`, the commands the failed system queued are dropped. World writes, events and messages it
/// made before the error stay, because they are visible at once. A panic is not an error: Zig cannot resume after
/// one, so `unreachable`, a failed assertion or an out-of-bounds access still ends the process.
pub const SystemErrorHandler = struct {
    context: ?*anyopaque = null,
    handle: *const fn (context: ?*anyopaque, failure: *const SystemFailure) SystemErrorAction,

    /// Logs the failure and goes on with the next system.
    pub const log_and_skip: SystemErrorHandler = .{ .handle = logAndSkip };
    /// Logs the failure and disables the system, so a broken system reports once instead of every frame.
    pub const log_and_disable: SystemErrorHandler = .{ .handle = logAndDisable };

    fn logAndSkip(_: ?*anyopaque, failure: *const SystemFailure) SystemErrorAction {
        failure.log();
        return .skip;
    }

    fn logAndDisable(_: ?*anyopaque, failure: *const SystemFailure) SystemErrorAction {
        failure.log();
        return .disable;
    }
};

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
    /// Notes of the running system (`fail`, `addErrorContext`); null outside a scheduled run.
    error_notes: ?*ErrorNotes = null,

    /// Attaches a note to the error this system is about to return, and returns that error:
    /// `return ctx.fail(error.MissingMesh, "entity {d}", .{entity.index});`. See `SystemErrorHandler`.
    pub fn fail(self: *SystemContext, err: anytype, comptime fmt: []const u8, args: anytype) @TypeOf(err) {
        self.addErrorContext(fmt, args);
        return err;
    }

    /// Attaches a note without choosing the error. In an `errdefer` it says what the system was doing when a call failed:
    /// `errdefer ctx.addErrorContext("loading {s}", .{path});`. A note of a system that succeeds is dropped.
    pub fn addErrorContext(self: *SystemContext, comptime fmt: []const u8, args: anytype) void {
        if (self.error_notes) |notes| notes.add(fmt, args);
    }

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
/// For a system added to a custom schedule (`App.addSystemToSchedule`), `stage` is ignored.
pub const SystemDescriptor = struct {
    name: []const u8,
    /// Named sets this system belongs to. Set IDs are stable within the application.
    sets: []const []const u8 = &.{},
    /// Systems in these sets run before this system in the same stage.
    after_sets: []const []const u8 = &.{},
    /// Systems in these sets run after this system in the same stage.
    before_sets: []const []const u8 = &.{},
    /// Weak order: systems in these sets run before this system only when the two systems
    /// conflict, or when either side declares no access. Non-conflicting pairs stay unordered.
    weak_after_sets: []const []const u8 = &.{},
    /// Weak order: systems in these sets run after this system only on a conflict or unknown access.
    weak_before_sets: []const []const u8 = &.{},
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
    weak_after_sets: []const []const u8,
    weak_before_sets: []const []const u8,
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

/// Counts of what `Scheduler.removeSchedulesByOwner` removed.
pub const OwnerRemoval = struct {
    /// Systems removed from stages and custom schedules.
    systems: usize = 0,
    /// Custom schedules removed.
    schedules: usize = 0,
    /// Ordering edges the owner registered and that were removed.
    edges: usize = 0,
    /// Edges that other owners registered around a removed schedule. They are dropped with it.
    foreign_edges: usize = 0,
};

/// Callback that `Scheduler.stepFrameHooked` and `Scheduler.stepFixedTickWith` run once after the systems of
/// each `.fixed_update` block, before the next fixed tick and before the frame's `update` entries. `dt` is the
/// fixed delta of that block. An error stops the frame at that block, as a failing stage does. `context` is
/// borrowed for the call only; the hook must not mutate the scheduler that runs it.
pub const FixedStepHook = struct {
    context: *anyopaque,
    run: *const fn (context: *anyopaque, dt: f64) anyerror!void,
};

/// Deterministic stage-based system scheduler with fixed-timestep accumulator.
pub const Scheduler = struct {
    /// Default budget for the inline event storage, growth headroom included, of the systems that run at once.
    /// A batch that exceeds it is split into smaller parallel groups.
    pub const default_parallel_event_buffer_budget_bytes = 16 * 1024 * 1024;
    /// Removal records kept per tracked component for manual schedules that have run before. A schedule that stays idle
    /// for longer sees only the latest removals on its next run.
    pub const manual_removed_record_limit = 16 * 1024;

    /// Storage of one custom schedule. Lane `i` belongs to registry record `i`.
    const CustomLane = struct {
        systems: std.ArrayList(StoredSystem) = .empty,
        order: std.ArrayList(usize) = .empty,
        /// Starts true so the first run builds the order.
        dirty: bool = true,
        batch_plan: ?BatchPlan = null,
    };

    /// Mutable view of one schedule's arrays. The executor works on this view, so stages and custom schedules
    /// run through the same code.
    const LaneRef = struct {
        systems: *std.ArrayList(StoredSystem),
        order: *std.ArrayList(usize),
        dirty: *bool,
        batch_plan: *?BatchPlan,
    };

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
    /// Registry of custom schedules and their ordering edges. `custom[i]` is the lane of record `i`.
    schedules: registry_mod.ScheduleRegistry,
    custom: std.ArrayList(CustomLane) = .empty,
    /// Compiled frame plan. It is valid while `frame_plan_revision` equals `schedules.revision`.
    frame_plan: ?SchedulePlan = null,
    frame_plan_revision: u64 = 0,
    /// The custom schedule that made the last `buildAll` (lane or frame-plan) fail, when one can be named.
    plan_issue: ?ScheduleId = null,
    /// True while a lane runs. A nested run, or a registry change during a run, fails.
    executing: bool = false,
    /// True from the first fixed block of a parent step until its hook returns (see `stepFrameHooked`).
    /// `App` reads it to refuse removing a `.fixed_with_parent` child in the middle of that loop.
    in_fixed_loop: bool = false,
    /// Per-run arrays and command buffers of `runParallelRun`, kept between runs so a parallel run
    /// allocates only while they grow. Lanes never run concurrently (`executing`), so one set suffices.
    parallel_scratch: ParallelScratch = .{},
    /// Observer of schedule, system and command-flush runs; see `profiling.Probe`. `App` also reports its frames
    /// through it. Change it only while no schedule runs. Sub apps have their own scheduler and probe.
    probe: ?profiling_mod.Probe = null,
    /// Decides what a system error does. Null stops the frame with the error, as `.propagate` does, after logging it to
    /// the app's diagnostics. Change it only while no schedule runs.
    error_handler: ?SystemErrorHandler = null,
    /// See `setOrderSeed`.
    order_seed: ?u64 = null,
    /// Notes of the system that runs serially; each parallel task has its own in `parallel_scratch`.
    serial_notes: ErrorNotes = .{},

    const ParallelScratch = struct {
        ctxs: std.ArrayList(SystemContext) = .empty,
        errs: std.ArrayList(?anyerror) = .empty,
        notes: std.ArrayList(ErrorNotes) = .empty,
        ticks: std.ArrayList(u64) = .empty,
        active: std.ArrayList(bool) = .empty,
        /// Initialized buffers, empty between runs (cleared with their capacity kept).
        commands: std.ArrayList(commands_mod.CommandBuffer) = .empty,
        /// Re-initialized every run; their event storage never outlives the run.
        event_buffers: std.ArrayList(events_mod.EventPostBuffer) = .empty,
        event_views: std.ArrayList(events_mod.EventBus) = .empty,

        fn deinit(self: *ParallelScratch, allocator: std.mem.Allocator) void {
            for (self.commands.items) |*buffer| buffer.deinit();
            self.ctxs.deinit(allocator);
            self.errs.deinit(allocator);
            self.notes.deinit(allocator);
            self.ticks.deinit(allocator);
            self.active.deinit(allocator);
            self.commands.deinit(allocator);
            self.event_buffers.deinit(allocator);
            self.event_views.deinit(allocator);
        }

        /// Makes every array hold `n` entries and `commands` hold `n` initialized, empty buffers.
        fn prepare(self: *ParallelScratch, allocator: std.mem.Allocator, n: usize) !void {
            try self.ctxs.resize(allocator, n);
            try self.errs.resize(allocator, n);
            try self.notes.resize(allocator, n);
            try self.ticks.resize(allocator, n);
            try self.active.resize(allocator, n);
            try self.event_buffers.resize(allocator, n);
            try self.event_views.resize(allocator, n);
            try self.commands.ensureTotalCapacity(allocator, n);
            while (self.commands.items.len < n) self.commands.appendAssumeCapacity(commands_mod.CommandBuffer.init(allocator));
        }
    };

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
            .schedules = registry_mod.ScheduleRegistry.init(allocator, &frame_chain),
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

    /// Frees all cached batch plans, execution orders, the frame plan, the custom schedules, and copied system metadata.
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
        for (self.custom.items) |*lane| freeCustomLane(self.allocator, lane);
        self.custom.deinit(self.allocator);
        self.dropFramePlan();
        self.schedules.deinit();
        self.parallel_scratch.deinit(self.allocator);
    }

    /// Registers a system in `desc.stage` (copying all slices) and marks that stage dirty.
    /// Returns `error.DuplicateSystem` if `desc.name` is already registered in any stage.
    /// Fails with `ScheduleMutationDuringRun` while a lane runs.
    pub fn addSystem(self: *Scheduler, desc: SystemDescriptor) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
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
    /// Fails with `ScheduleMutationDuringRun` while a lane runs.
    pub fn replaceSystem(self: *Scheduler, desc: SystemDescriptor) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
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
    /// Fails with `ScheduleMutationDuringRun` while a lane runs.
    pub fn replaceSystemCallback(self: *Scheduler, name: []const u8, run: SystemFn) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        const stage = self.findSystemStage(name) orelse return error.UnknownSystem;
        const stage_index = @backingInt(stage);
        const index = self.findSystemIndex(stage, name).?;
        self.stages[stage_index].items[index].run = run;
        self.stages[stage_index].items[index].last_run_tick = 0;
        self.dirty[stage_index] = true;
        self.dropBatchPlan(stage_index);
    }

    /// Removes a registered system and invalidates its compiled stage and parallel plan. While a lane runs nothing is
    /// removed: the call returns false and logs a warning, because the executor still uses the system list.
    pub fn removeSystem(self: *Scheduler, name: []const u8) bool {
        if (self.refusesRemoval()) return false;
        const stage = self.findSystemStage(name) orelse return false;
        const stage_index = @backingInt(stage);
        const index = self.findSystemIndex(stage, name).?;
        const removed = self.stages[stage_index].orderedRemove(index);
        self.freeSystem(removed);
        self.dirty[stage_index] = true;
        self.dropBatchPlan(stage_index);
        return true;
    }

    /// Removes every system registered by `owner_id` in stages and custom schedules, returning the number removed.
    /// While a lane runs nothing is removed: the call returns 0 and logs a warning. Check `isExecuting` before unloading
    /// the code of an owner.
    pub fn removeSystemsByOwner(self: *Scheduler, owner_id: u64) usize {
        if (owner_id == 0 or self.refusesRemoval()) return 0;
        var removed_count: usize = 0;
        for (0..Stage.count) |stage_index| {
            removed_count += self.removeOwnedFromLane(self.stageLaneAt(stage_index), owner_id);
        }
        for (0..self.custom.items.len) |index| {
            removed_count += self.removeOwnedFromLane(self.customLaneAt(index), owner_id);
        }
        return removed_count;
    }

    fn refusesRemoval(self: *const Scheduler) bool {
        if (self.executing) std.log.warn("scheduler: systems cannot be removed while a schedule runs", .{});
        return self.executing;
    }

    fn removeOwnedFromLane(self: *Scheduler, lane: LaneRef, owner_id: u64) usize {
        var removed_count: usize = 0;
        var index = lane.systems.items.len;
        while (index > 0) {
            index -= 1;
            if (lane.systems.items[index].owner_id != owner_id) continue;
            const removed = lane.systems.orderedRemove(index);
            self.freeSystem(removed);
            removed_count += 1;
            lane.dirty.* = true;
            dropLaneBatchPlan(lane);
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
        const weak_after_sets_copy = try dupeStringSlice(self.allocator, desc.weak_after_sets);
        errdefer freeStringSlice(self.allocator, weak_after_sets_copy);
        const weak_before_sets_copy = try dupeStringSlice(self.allocator, desc.weak_before_sets);
        errdefer freeStringSlice(self.allocator, weak_before_sets_copy);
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
            .weak_after_sets = weak_after_sets_copy,
            .weak_before_sets = weak_before_sets_copy,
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

    /// Returns whether a system with this identifier is registered in any stage or custom schedule.
    /// System names are unique across all schedules of one scheduler.
    pub fn hasSystem(self: *const Scheduler, name: []const u8) bool {
        return self.findSystem(name) != null;
    }

    /// Finds a system in the stages and custom schedules. The pointer is valid until systems are added or removed.
    fn findSystem(self: *const Scheduler, name: []const u8) ?*StoredSystem {
        for (self.stages) |stage| {
            for (stage.items) |*system| {
                if (std.mem.eql(u8, system.name, name)) return system;
            }
        }
        for (self.custom.items) |lane| {
            for (lane.systems.items) |*system| {
                if (std.mem.eql(u8, system.name, name)) return system;
            }
        }
        return null;
    }

    /// Returns whether a system of any stage or custom schedule is enabled, or null when the name is unknown.
    pub fn isSystemEnabled(self: *const Scheduler, name: []const u8) ?bool {
        const system = self.findSystem(name) orelse return null;
        return system.enabled;
    }

    /// Enables or disables a system of any stage or custom schedule without removing its ordering node from the
    /// schedule graph.
    pub fn setSystemEnabled(self: *Scheduler, name: []const u8, enabled: bool) !void {
        const system = self.findSystem(name) orelse return error.UnknownSystem;
        system.enabled = enabled;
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
        try self.buildLane(self.stageLaneAt(@backingInt(stage)));
    }

    /// Resolves the serial order, batch boundaries and ordering edges of `stage` from its current
    /// registrations. It never touches the cached schedule, so it also works on a dirty stage and is
    /// what `buildStageSchedule` and `parallelBatches` use. Fails with the same errors as
    /// `buildStageSchedule` when the constraints are invalid. Result slices use `allocator`.
    pub fn computeStageGraph(self: *const Scheduler, stage: Stage, allocator: std.mem.Allocator) !StageGraph {
        return self.computeLaneGraph(self.stages[@backingInt(stage)].items, allocator);
    }

    /// Chooses a random order for systems that no constraint orders, from `seed`; null restores registration order. The
    /// same seed and systems always give the same order, so a failure can be repeated. `before`, `after` and set
    /// constraints still hold. Run tests under several seeds to find systems that depend on registration order without
    /// declaring it. Fails with `ScheduleMutationDuringRun` while a schedule runs.
    pub fn setOrderSeed(self: *Scheduler, seed: ?u64) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        self.order_seed = seed;
        for (0..Stage.count) |i| {
            self.dirty[i] = true;
            self.dropBatchPlan(i);
        }
        for (0..self.custom.items.len) |index| {
            const lane = self.customLaneAt(index);
            lane.dirty.* = true;
            dropLaneBatchPlan(lane);
        }
    }

    /// Resolves the serial order, batch boundaries and ordering edges of one schedule's `systems`. The
    /// constraints may name only systems of the same schedule: a name that exists in another schedule
    /// fails with `InvalidCrossStageDependency`. Result slices use `allocator`.
    pub fn computeLaneGraph(self: *const Scheduler, systems: []const StoredSystem, allocator: std.mem.Allocator) !StageGraph {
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
                    if (self.nameElsewhere(systems, target_name)) return error.InvalidCrossStageDependency;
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
                    if (self.nameElsewhere(systems, dep_name)) return error.InvalidCrossStageDependency;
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
                if (!found) {
                    if (self.setElsewhere(systems, set_id)) return error.InvalidCrossStageDependency;
                    return error.UnknownSystemSet;
                }
            }
            for (sys.before_sets) |set_id| {
                var found = false;
                for (systems, 0..) |other, j| {
                    if (j != i and containsName(other.sets, set_id)) {
                        try addEdge(allocator, adj, indegree, i, j);
                        found = true;
                    }
                }
                if (!found) {
                    if (self.setElsewhere(systems, set_id)) return error.InvalidCrossStageDependency;
                    return error.UnknownSystemSet;
                }
            }
            // Weak set order is applied after strong edges, and only between pairs that cannot
            // share a parallel batch. Strong `before`/`after`, thread affinity and command
            // barriers stay outside this pass.
            for (sys.weak_after_sets) |set_id| {
                var found = false;
                for (systems, 0..) |other, j| {
                    if (j == i or !containsName(other.sets, set_id)) continue;
                    found = true;
                    if (weakOrderApplies(other, sys)) try addEdge(allocator, adj, indegree, j, i);
                }
                if (!found) {
                    if (self.setElsewhere(systems, set_id)) return error.InvalidCrossStageDependency;
                    return error.UnknownSystemSet;
                }
            }
            for (sys.weak_before_sets) |set_id| {
                var found = false;
                for (systems, 0..) |other, j| {
                    if (j == i or !containsName(other.sets, set_id)) continue;
                    found = true;
                    if (weakOrderApplies(sys, other)) try addEdge(allocator, adj, indegree, i, j);
                }
                if (!found) {
                    if (self.setElsewhere(systems, set_id)) return error.InvalidCrossStageDependency;
                    return error.UnknownSystemSet;
                }
            }
        }

        // Kahn's algorithm, preserving insertion order for zero-indegree nodes unless `order_seed` picks one at random.
        // When the next registration-order system is held only by a weak set edge, a later ready system that can share
        // the open batch is taken first. Strong edges and read/write conflicts still keep registration order.
        var random: ?std.Random.DefaultPrng = if (self.order_seed) |seed| .init(seed) else null;
        const visited = try allocator.alloc(bool, n);
        defer allocator.free(visited);
        @memset(visited, false);

        var order: std.ArrayList(usize) = .empty;
        errdefer order.deinit(allocator);
        var open_batch: std.ArrayList(usize) = .empty;
        defer open_batch.deinit(allocator);
        var processed: usize = 0;
        while (processed < n) {
            var picked: ?usize = null;
            var ready: usize = 0;
            for (0..n) |i| {
                if (visited[i] or indegree[i] != 0) continue;
                ready += 1;
                const prng = if (random) |*r| r else {
                    picked = i;
                    break;
                };
                // Reservoir sampling: each of the ready systems is chosen with the same probability.
                if (prng.random().uintLessThan(usize, ready) == 0) picked = i;
            }
            if (random == null) {
                if (picked) |first| {
                    if (!fitsOpenBatch(systems, open_batch.items, first) and weakEdgeHolds(systems, open_batch.items, first)) {
                        for (0..n) |i| {
                            if (visited[i] or indegree[i] != 0 or i == first) continue;
                            if (fitsOpenBatch(systems, open_batch.items, i)) {
                                picked = i;
                                break;
                            }
                        }
                    }
                }
            }
            const u = picked orelse return error.DependencyCycle;
            if (fitsOpenBatch(systems, open_batch.items, u)) {
                try open_batch.append(allocator, u);
            } else {
                open_batch.clearRetainingCapacity();
                try open_batch.append(allocator, u);
            }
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
        const batch_ends = try batchEndsOf(systems, owned_order, allocator);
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

    /// Two slices name the same lane when they point at the same buffer with the same length.
    fn sameLane(a: []const StoredSystem, b: []const StoredSystem) bool {
        return a.ptr == b.ptr and a.len == b.len;
    }

    /// Whether `name` is a system of any schedule other than the one holding `own`.
    fn nameElsewhere(self: *const Scheduler, own: []const StoredSystem, name: []const u8) bool {
        for (self.stages) |lane| {
            if (sameLane(lane.items, own)) continue;
            for (lane.items) |sys| if (std.mem.eql(u8, sys.name, name)) return true;
        }
        for (self.custom.items) |lane| {
            if (sameLane(lane.systems.items, own)) continue;
            for (lane.systems.items) |sys| if (std.mem.eql(u8, sys.name, name)) return true;
        }
        return false;
    }

    /// Whether a system of any schedule other than the one holding `own` belongs to `set_id`.
    fn setElsewhere(self: *const Scheduler, own: []const StoredSystem, set_id: []const u8) bool {
        for (self.stages) |lane| {
            if (sameLane(lane.items, own)) continue;
            for (lane.items) |sys| if (containsName(sys.sets, set_id)) return true;
        }
        for (self.custom.items) |lane| {
            if (sameLane(lane.systems.items, own)) continue;
            for (lane.systems.items) |sys| if (containsName(sys.sets, set_id)) return true;
        }
        return false;
    }

    /// Builds sorted execution schedules for all stages and custom schedules, then compiles the frame plan.
    /// A frame plan that cannot be compiled fails here, so `App.initialize` reports it before the first frame.
    pub fn buildAll(self: *Scheduler) !void {
        for (0..Stage.count) |i| {
            try self.buildStageSchedule(@fromBackingInt(@intCast(i)));
        }
        for (0..self.custom.items.len) |index| {
            self.buildLane(self.customLaneAt(index)) catch |err| {
                self.plan_issue = self.schedules.records.items[index].id;
                return err;
            };
        }
        _ = try self.framePlan();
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
            .weak_after_sets = sys.weak_after_sets,
            .weak_before_sets = sys.weak_before_sets,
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
        if (weakOrderApplies(a, b) or weakOrderApplies(b, a)) {
            if (weakSetOrders(a, b) or weakSetOrders(b, a)) return true;
        }
        return false;
    }

    /// True when `candidate` has no write conflict and no ordering edge with a member of the open batch.
    fn fitsOpenBatch(systems: []const StoredSystem, members: []const usize, candidate: usize) bool {
        for (members) |member| {
            if (hasWriteConflict(asDescriptor(systems[member]), asDescriptor(systems[candidate]))) return false;
            if (hasOrderEdge(systems[member], systems[candidate])) return false;
        }
        return true;
    }

    /// True when a weak set constraint, rather than a strong edge alone, keeps `candidate` out of the open batch.
    fn weakEdgeHolds(systems: []const StoredSystem, members: []const usize, candidate: usize) bool {
        for (members) |member| {
            const earlier = systems[member];
            const later = systems[candidate];
            if ((weakSetOrders(earlier, later) and weakOrderApplies(earlier, later)) or
                (weakSetOrders(later, earlier) and weakOrderApplies(later, earlier)))
                return true;
        }
        return false;
    }

    /// True when a weak set constraint must order `earlier` before `later`.
    fn weakSetOrders(earlier: StoredSystem, later: StoredSystem) bool {
        for (later.weak_after_sets) |set_id| if (containsName(earlier.sets, set_id)) return true;
        for (earlier.weak_before_sets) |set_id| if (containsName(later.sets, set_id)) return true;
        return false;
    }

    /// Weak order inserts an edge only for a read/write conflict or for undeclared access.
    fn weakOrderApplies(a: StoredSystem, b: StoredSystem) bool {
        if (accessUnknown(a) or accessUnknown(b)) return true;
        return hasWriteConflict(asDescriptor(a), asDescriptor(b));
    }

    fn accessUnknown(sys: StoredSystem) bool {
        return sys.reads.len == 0 and sys.writes.len == 0 and !sys.exclusive and !sys.triggers_observers;
    }

    /// Plans safe concurrency for `stage` (building the schedule first if needed). This is analysis
    /// only: `runStage` still executes serially until a worker pool consumes the plan.
    pub fn parallelBatches(self: *Scheduler, stage: Stage) !BatchPlan {
        return self.laneBatchPlan(self.stageLaneAt(@backingInt(stage)));
    }

    /// Batch plan of one lane, building its order first when it is dirty. The result uses the scheduler's allocator.
    fn laneBatchPlan(self: *Scheduler, lane: LaneRef) !BatchPlan {
        if (lane.dirty.*) try self.buildLane(lane);
        const order = try self.allocator.dupe(usize, lane.order.items);
        errdefer self.allocator.free(order);
        const batch_ends = try batchEndsOf(lane.systems.items, order, self.allocator);
        return .{ .allocator = self.allocator, .order = order, .batch_ends = batch_ends };
    }

    /// Exclusive end offset of each parallel batch of `order`, the serial order of the lane holding `systems`.
    /// Batches are greedy and contiguous: a system joins the open batch only when it conflicts with no
    /// member and has no ordering edge to or from one. The result uses `allocator`.
    fn batchEndsOf(systems: []const StoredSystem, order: []const usize, allocator: std.mem.Allocator) ![]usize {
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
        /// Deep copy of the custom schedule registry, taken together with `custom`.
        schedules: registry_mod.ScheduleRegistry,
        custom: std.ArrayList(CustomLane),

        /// Frees all cloned system descriptors, custom lanes and registry names stored in this checkpoint.
        pub fn deinit(self: *Checkpoint) void {
            for (&self.stages) |*stage| {
                for (stage.items) |system| freeStoredSystem(self.allocator, system);
                stage.deinit(self.allocator);
                stage.* = .empty;
            }
            for (self.custom.items) |*lane| freeCustomLane(self.allocator, lane);
            self.custom.deinit(self.allocator);
            self.custom = .empty;
            self.schedules.deinit();
        }
    };

    /// Captures a deep snapshot of all stage and custom-schedule systems, enabled flags, `last_run_tick`
    /// cursors, per-instance `Local` state, and the custom schedule registry.
    pub fn checkpoint(self: *const Scheduler) !Checkpoint {
        var cp = Checkpoint{
            .allocator = self.allocator,
            .stages = undefined,
            .schedules = registry_mod.ScheduleRegistry.init(self.allocator, self.schedules.chain),
            .custom = .empty,
        };
        for (&cp.stages) |*stage| stage.* = .empty;
        errdefer cp.deinit();
        cp.schedules = try self.schedules.clone();
        for (0..Stage.count) |i| try self.copyLaneSystems(self.stages[i].items, &cp.stages[i]);
        for (self.custom.items) |lane| {
            try cp.custom.append(self.allocator, .{});
            try self.copyLaneSystems(lane.systems.items, &cp.custom.items[cp.custom.items.len - 1].systems);
        }
        return cp;
    }

    /// Appends a copy of each system in `src` to `dst`, keeping enabled flags, change cursors and `Local` state.
    fn copyLaneSystems(self: *const Scheduler, src: []const StoredSystem, dst: *std.ArrayList(StoredSystem)) !void {
        try dst.ensureTotalCapacity(self.allocator, src.len);
        for (src) |system| {
            var copy = try self.copySystem(asDescriptor(system));
            copy.enabled = system.enabled;
            copy.last_run_tick = system.last_run_tick;
            if (system.local_state) |bytes| @memcpy(copy.local_state.?, bytes);
            dst.appendAssumeCapacity(copy);
        }
    }

    /// Restores every system descriptor, custom schedule and change-detection state from `cp`.
    /// The checkpoint gives its lists and registry away; it must not be used again except for `deinit`.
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
        for (self.custom.items) |*lane| freeCustomLane(self.allocator, lane);
        self.custom.deinit(self.allocator);
        self.custom = cp.custom;
        cp.custom = .empty;
        self.schedules.deinit();
        self.schedules = cp.schedules;
        cp.schedules = registry_mod.ScheduleRegistry.init(self.allocator, self.schedules.chain);
        self.schedules.revision +%= 1;
        self.dropFramePlan();
    }

    /// Copies every system's change cursor and `Local` bytes into `out`, replacing an earlier capture. Only the buffers
    /// of `out` allocate, and only while they grow. The system lists must not change before `restoreCursors` runs; a
    /// tick guarantees that, because systems cannot be added or removed while a run is in progress.
    pub fn captureCursors(self: *const Scheduler, out: *CursorSnapshot) !void {
        out.ticks.clearRetainingCapacity();
        out.locals.clearRetainingCapacity();
        for (&self.stages) |*stage| try captureSystems(out, stage.items);
        for (self.custom.items) |lane| try captureSystems(out, lane.systems.items);
    }

    fn captureSystems(out: *CursorSnapshot, systems: []const StoredSystem) !void {
        for (systems) |system| {
            try out.ticks.append(out.allocator, system.last_run_tick);
            if (system.local_state) |bytes| try out.locals.appendSlice(out.allocator, bytes);
        }
    }

    /// Restores the cursors and `Local` bytes that `captureCursors` copied. Does not allocate. The caller must have
    /// captured the same scheduler, and nothing may have added or removed a system since.
    pub fn restoreCursors(self: *Scheduler, snapshot: *const CursorSnapshot) void {
        var tick_index: usize = 0;
        var local_offset: usize = 0;
        for (&self.stages) |*stage| restoreSystems(stage.items, snapshot, &tick_index, &local_offset);
        for (self.custom.items) |*lane| restoreSystems(lane.systems.items, snapshot, &tick_index, &local_offset);
        std.debug.assert(tick_index == snapshot.ticks.items.len);
        std.debug.assert(local_offset == snapshot.locals.items.len);
    }

    fn restoreSystems(systems: []StoredSystem, snapshot: *const CursorSnapshot, tick_index: *usize, local_offset: *usize) void {
        for (systems) |*system| {
            std.debug.assert(tick_index.* < snapshot.ticks.items.len);
            system.last_run_tick = snapshot.ticks.items[tick_index.*];
            tick_index.* += 1;
            if (system.local_state) |bytes| {
                @memcpy(bytes, snapshot.locals.items[local_offset.*..][0..bytes.len]);
                local_offset.* += bytes.len;
            }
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

    /// Returns whether a stage or custom schedule is currently running. Lifecycle owners use
    /// this to refuse teardown while callbacks may still access scheduler-owned state.
    pub fn isExecuting(self: *const Scheduler) bool {
        return self.executing;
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
        dropLaneBatchPlan(self.stageLaneAt(s_idx));
    }

    /// Drops the cached batch plan of a lane so the next parallel run recomputes it.
    fn dropLaneBatchPlan(lane: LaneRef) void {
        if (lane.batch_plan.*) |*p| p.deinit();
        lane.batch_plan.* = null;
    }

    /// View of stage `index` (the `Stage` enum value).
    fn stageLaneAt(self: *Scheduler, index: usize) LaneRef {
        return .{
            .systems = &self.stages[index],
            .order = &self.execution_order[index],
            .dirty = &self.dirty[index],
            .batch_plan = &self.batch_plans[index],
        };
    }

    /// View of custom schedule `index` (the registry record index).
    fn customLaneAt(self: *Scheduler, index: usize) LaneRef {
        const lane = &self.custom.items[index];
        return .{
            .systems = &lane.systems,
            .order = &lane.order,
            .dirty = &lane.dirty,
            .batch_plan = &lane.batch_plan,
        };
    }

    /// Rebuilds the serial order of one lane from its systems and clears its dirty flag.
    fn buildLane(self: *Scheduler, lane: LaneRef) !void {
        lane.order.clearRetainingCapacity();
        var graph = try self.computeLaneGraph(lane.systems.items, self.allocator);
        defer graph.deinit();
        try lane.order.appendSlice(self.allocator, graph.order);
        lane.dirty.* = false;
    }

    fn isParallelEligible(sys: StoredSystem) bool {
        return sys.enabled and !sys.exclusive and !sys.triggers_observers and (sys.thread_affinity == .worker or sys.thread_affinity == .any);
    }

    /// Sets the change cursor of every system in `lane` to `tick`, so the lane's next run does not replay the gap.
    fn advanceLane(lane: LaneRef, tick: u64) void {
        for (lane.systems.items) |*sys| sys.last_run_tick = tick;
    }

    /// Runs one system serially with its own change-detection tick.
    fn runOne(self: *Scheduler, ctx: *SystemContext, sys: *StoredSystem, lane_name: []const u8) !void {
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
        self.serial_notes.len = 0;
        ctx.error_notes = &self.serial_notes;
        defer ctx.error_notes = null;
        const queued = ctx.commands.mark();
        probedRun(self.probe, sys.name, sys.run, ctx) catch |err| {
            try self.handleFailure(ctx, sys, lane_name, err, &self.serial_notes);
            ctx.commands.rollbackTo(queued);
        };
        sys.last_run_tick = run_tick;
    }

    /// Asks `error_handler` what to do about `err`. Returns when the schedule goes on, and `err` when it stops.
    fn handleFailure(self: *Scheduler, ctx: *SystemContext, sys: *StoredSystem, lane_name: []const u8, err: anyerror, notes: *const ErrorNotes) !void {
        const failure: SystemFailure = .{
            .system = sys.name,
            .schedule = lane_name,
            .err = err,
            .context = notes.text(),
            .diagnostics = ctx.diagnostics,
        };
        const handler = self.error_handler orelse {
            failure.log();
            return err;
        };
        switch (handler.handle(handler.context, &failure)) {
            .propagate => return err,
            .skip => {},
            .disable => sys.enabled = false,
        }
    }

    /// Runs one system callback, reported to `probe` on the calling thread.
    fn probedRun(probe: ?profiling_mod.Probe, name: []const u8, run: SystemFn, ctx: *SystemContext) !void {
        const p = probe orelse return run(ctx);
        const token = p.begin(p.context, .system, name);
        defer p.end(p.context, .system, name, token);
        return run(ctx);
    }

    fn runTask(probe: ?profiling_mod.Probe, name: []const u8, run: SystemFn, c: *SystemContext, err: *?anyerror) void {
        probedRun(probe, name, run, c) catch |e| {
            err.* = e;
        };
    }

    /// Walks the lane's batches; consecutive eligible systems inside a batch run concurrently, all
    /// others run serially in their original position.
    fn runLaneParallel(self: *Scheduler, lane: LaneRef, lane_name: []const u8, ctx: *SystemContext) !void {
        if (lane.batch_plan.* == null) lane.batch_plan.* = try self.laneBatchPlan(lane);
        const plan = &lane.batch_plan.*.?;
        const systems = lane.systems.items;
        for (0..plan.batchCount()) |b| {
            const members = plan.batch(b);
            var i: usize = 0;
            while (i < members.len) {
                var j = i;
                while (j < members.len and isParallelEligible(systems[members[j]])) j += 1;
                if (j - i >= 2) {
                    // The event budget bounds how many systems run at once, so a long run is split instead of going serial.
                    const width = self.parallelRunWidth(ctx.events.max_queue_len);
                    while (i < j) {
                        // Groups of even size: a full group followed by a single system would waste a turn on it.
                        const groups = std.math.divCeil(usize, j - i, width) catch unreachable;
                        const end = i + (std.math.divCeil(usize, j - i, groups) catch unreachable);
                        if (end - i >= 2) {
                            try self.runParallelRun(members[i..end], systems, lane_name, ctx);
                        } else {
                            try self.runOne(ctx, &systems[members[i]], lane_name);
                        }
                        i = end;
                    }
                } else {
                    try self.runOne(ctx, &systems[members[i]], lane_name);
                    i += 1;
                }
            }
        }
    }

    /// Most systems that may run at once when each can fill an event buffer of `queue_capacity` slots; at least 1. Half of
    /// the budget is left for the copy made while a buffer grows.
    fn parallelRunWidth(self: *const Scheduler, queue_capacity: usize) usize {
        if (queue_capacity == 0) return std.math.maxInt(usize);
        const max_slots = self.parallel_event_buffer_budget_bytes / events_mod.EventPostBuffer.queued_event_storage_size / 2;
        return @max(1, max_slots / queue_capacity);
    }

    fn runParallelRun(self: *Scheduler, idxs: []const usize, systems: []StoredSystem, lane_name: []const u8, ctx: *SystemContext) !void {
        const io = self.io.?;
        self.stats.parallel_runs += 1;
        self.stats.parallel_systems += idxs.len;
        const n = idxs.len;
        const scratch = &self.parallel_scratch;
        try scratch.prepare(self.allocator, n);
        const ctxs = scratch.ctxs.items[0..n];
        const bufs = scratch.commands.items[0..n];
        const errs = scratch.errs.items[0..n];
        const notes = scratch.notes.items[0..n];
        const ticks = scratch.ticks.items[0..n];
        const active = scratch.active.items[0..n];
        // Event storage is still allocated on first post and freed after the run; only the array is retained.
        const event_buffers = scratch.event_buffers.items[0..n];
        for (0..n) |k| {
            event_buffers[k] = events_mod.EventPostBuffer.init(
                ctx.events.allocator,
                ctx.events.max_queue_len,
                ctx.events.overflow_policy,
            );
        }
        defer for (event_buffers) |*buffer| buffer.deinit();
        const event_views = scratch.event_views.items[0..n];
        for (0..n) |k| {
            event_views[k] = events_mod.EventBus.initPostBuffer(ctx.events.allocator, &event_buffers[k]);
        }

        // Buffers of skipped systems stay empty; clearing keeps their capacity for the next run.
        defer for (bufs) |*buffer| buffer.clear();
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
            errs[k] = null;
            ctxs[k].commands = &bufs[k];
            ctxs[k].events = &event_views[k];
            ctxs[k].tick = ticks[k];
            ctxs[k].query_since = systems[sys_idx].last_run_tick;
            // Each system owns its state block, so parallel runs never share `Local` storage.
            ctxs[k].local_state = systems[sys_idx].local_state;
            setDebugName(&ctxs[k], systems[sys_idx].name);
            notes[k].len = 0;
            ctxs[k].error_notes = &notes[k];
        }

        @atomicStore(bool, &ctx.world.parallel_phase, true, .release);
        var group: std.Io.Group = .init;
        for (idxs, 0..) |sys_idx, k| {
            if (!active[k]) continue;
            group.async(io, runTask, .{ self.probe, systems[sys_idx].name, systems[sys_idx].run, &ctxs[k], &errs[k] });
        }
        const awaited = group.await(io);
        @atomicStore(bool, &ctx.world.parallel_phase, false, .release);
        awaited catch return error.Canceled;

        // Deterministic outcome: failures are handled and commands merged in schedule order, so results never depend on
        // thread timing. The first failure that is not handled stops the frame.
        for (idxs, 0..) |sys_idx, k| {
            if (errs[k]) |err| try self.handleFailure(ctx, &systems[sys_idx], lane_name, err, &notes[k]);
        }
        for (idxs, 0..) |sys_idx, k| {
            if (!active[k]) continue;
            systems[sys_idx].last_run_tick = ticks[k];
            if (errs[k] != null) continue;
            try ctx.commands.append(&ctxs[k].commands.*);
        }
        for (0..n) |k| try ctx.events.mergePostBuffer(&event_buffers[k]);
    }

    /// Runs one lane once: rebuilds its order when dirty, runs its enabled systems (serially or on `io`),
    /// applies `ctx.commands`, advances world ticks and prunes stale removal records. Every stage and every
    /// custom schedule runs through here. Fails with `error.ReentrantScheduleRun` when another lane is running.
    fn runLane(self: *Scheduler, lane: LaneRef, name: []const u8, ctx: *SystemContext) !void {
        if (self.executing) return error.ReentrantScheduleRun;
        self.executing = true;
        defer self.executing = false;
        const probe = self.probe;
        const lane_token = if (probe) |p| p.begin(p.context, .schedule, name) else 0;
        defer if (probe) |p| p.end(p.context, .schedule, name, lane_token);

        const was_dirty = lane.dirty.*;
        if (was_dirty) try self.buildLane(lane);
        {
            errdefer ctx.commands.clear();
            // Outside systems, queries see every change.
            defer ctx.world.query_since = 0;
            defer {
                ctx.tick = 0;
                ctx.query_since = 0;
            }
            if (was_dirty) dropLaneBatchPlan(lane);
            if (self.io != null) {
                try self.runLaneParallel(lane, name, ctx);
            } else {
                for (lane.order.items) |sys_idx| try self.runOne(ctx, &lane.systems.items[sys_idx], name);
            }
        }
        // Give out-of-system writes and the command flush fresh ticks of their own.
        ctx.world.advanceTick();
        {
            // An empty flush is not reported: it would add a span per schedule that says nothing.
            const flush = if (ctx.commands.pendingCount() == 0) null else probe;
            const token = if (flush) |p| p.begin(p.context, .commands, name) else 0;
            defer if (flush) |p| p.end(p.context, .commands, name, token);
            try ctx.commands.apply(ctx.world, ctx.events);
        }
        ctx.world.advanceTick();
        self.pruneRemovedRecords(ctx.world);
    }

    /// Drops removal records that every system has already observed. Stage `startup` and `shutdown` systems
    /// are excluded, as they run once.
    ///
    /// Nothing says when a manual schedule runs again, so it cannot hold the log without a bound. Its systems start to
    /// hold records at their first run, and at most `manual_removed_record_limit` per component.
    fn pruneRemovedRecords(self: *const Scheduler, world: *world_mod.World) void {
        var oldest: u64 = std.math.maxInt(u64);
        var oldest_manual: u64 = std.math.maxInt(u64);
        for (self.stages, 0..) |stage_systems, stage_index| {
            if (stage_index == @backingInt(Stage.startup) or stage_index == @backingInt(Stage.shutdown)) continue;
            for (stage_systems.items) |sys| {
                oldest = @min(oldest, sys.last_run_tick);
            }
        }
        for (self.custom.items, self.schedules.records.items) |lane, record| {
            for (lane.systems.items) |sys| {
                if (record.execution == .automatic) {
                    oldest = @min(oldest, sys.last_run_tick);
                } else if (sys.last_run_tick != 0) {
                    oldest_manual = @min(oldest_manual, sys.last_run_tick);
                }
            }
        }
        world.pruneRemovedKeeping(oldest, oldest_manual, manual_removed_record_limit);
    }

    /// Rebuilds `stage` if dirty, runs enabled systems (serially or via `io`), applies `ctx.commands`,
    /// advances world ticks, and prunes stale removal records.
    pub fn runStage(self: *Scheduler, stage: Stage, ctx: *SystemContext) !void {
        if (stage == .render_extract and !self.render_extract_enabled) {
            advanceLane(self.stageLaneAt(@backingInt(stage)), ctx.world.tick);
            return;
        }
        try self.runLane(self.stageLaneAt(@backingInt(stage)), @tagName(stage), ctx);
    }

    /// Runs the manual custom schedule `id` once with `ctx`. Fails with `UnknownSchedule` or `StaleScheduleId`
    /// for an id that does not name a live custom schedule, with `AutomaticScheduleRunNotAllowed` for an
    /// automatic schedule (it runs from the frame), and with `ReentrantScheduleRun` when a run is in progress.
    pub fn runManualSchedule(self: *Scheduler, id: ScheduleId, ctx: *SystemContext) !void {
        if (self.executing) return error.ReentrantScheduleRun;
        const index = try self.schedules.indexOf(id);
        if (self.schedules.records.items[index].execution != .manual) return error.AutomaticScheduleRunNotAllowed;
        try self.runLane(self.customLaneAt(index), self.schedules.records.items[index].name, ctx);
    }

    /// Runs each entry of a frame-plan slice in order: a stage through `runStage`, a custom schedule through its lane.
    fn runEntries(self: *Scheduler, ids: []const ScheduleId, ctx: *SystemContext) !void {
        for (ids) |id| {
            if (stageFromId(id)) |stage| {
                try self.runStage(stage, ctx);
            } else {
                const index = try self.schedules.indexOf(id);
                try self.runLane(self.customLaneAt(index), self.schedules.records.items[index].name, ctx);
            }
        }
    }

    /// Sets the change cursors of the frame-plan entries in `ids` to `tick` without running them.
    fn advanceEntries(self: *Scheduler, ids: []const ScheduleId, tick: u64) void {
        for (ids) |id| {
            if (stageFromId(id)) |stage| {
                advanceLane(self.stageLaneAt(@backingInt(stage)), tick);
            } else if (self.schedules.indexOf(id)) |index| {
                advanceLane(self.customLaneAt(index), tick);
            } else |_| {}
        }
    }

    /// Returns the compiled frame plan. It is compiled when none is cached or the schedule topology changed
    /// since the last compile. Fails with the plan's error (`UnplacedSchedule`, `FixedDomainNotContiguous`, ...);
    /// `plan_issue` then names the schedule when one can be named.
    pub fn framePlan(self: *Scheduler) !*const SchedulePlan {
        if (self.frame_plan != null and self.frame_plan_revision == self.schedules.revision) return &self.frame_plan.?;
        self.dropFramePlan();
        self.frame_plan = try plan_mod.compile(self.allocator, &self.schedules, &self.plan_issue);
        self.frame_plan_revision = self.schedules.revision;
        return &self.frame_plan.?;
    }

    fn dropFramePlan(self: *Scheduler) void {
        if (self.frame_plan) |*plan| plan.deinit();
        self.frame_plan = null;
    }

    /// Runs the frame entries that come before the fixed block (`pre_update` in the default pipeline).
    pub fn runFramePre(self: *Scheduler, ctx: *SystemContext) !void {
        const plan = try self.framePlan();
        try self.runEntries(plan.pre(), ctx);
    }

    /// Registers custom schedule `desc` for `owner_id` (0 = application). The name must not equal a `Stage`
    /// name. Fails with `ScheduleMutationDuringRun` while a lane runs.
    pub fn registerSchedule(self: *Scheduler, desc: ScheduleDescriptor, owner_id: u64) !ScheduleId {
        if (self.executing) return error.ScheduleMutationDuringRun;
        if (std.meta.stringToEnum(Stage, desc.name) != null) return error.ReservedScheduleName;
        const id = try self.schedules.register(desc, owner_id);
        errdefer self.schedules.removeAt(self.schedules.records.items.len - 1);
        try self.custom.append(self.allocator, .{});
        return id;
    }

    /// Registers `desc` in the custom schedule `id`. System names are unique across every schedule. The
    /// `stage` field is ignored. Fails with `DuplicateSystem` for a name in use anywhere in the scheduler.
    pub fn addSystemToSchedule(self: *Scheduler, id: ScheduleId, desc: SystemDescriptor) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        const index = try self.schedules.indexOf(id);
        if (self.hasSystem(desc.name)) return error.DuplicateSystem;
        const stored = try self.copySystem(desc);
        errdefer self.freeSystem(stored);
        const lane = &self.custom.items[index];
        try lane.systems.append(self.allocator, stored);
        lane.dirty = true;
        dropLaneBatchPlan(self.customLaneAt(index));
    }

    /// Removes custom schedule `id` with its systems. Fails with `ScheduleInUse` while an edge still names it.
    pub fn removeSchedule(self: *Scheduler, id: ScheduleId) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        const index = try self.schedules.indexOf(id);
        if (self.schedules.isReferenced(id)) return error.ScheduleInUse;
        self.destroyCustomLane(index);
        self.schedules.removeAt(index);
    }

    fn destroyCustomLane(self: *Scheduler, index: usize) void {
        var lane = self.custom.orderedRemove(index);
        freeCustomLane(self.allocator, &lane);
    }

    /// Removes every custom schedule owned by `owner_id`, with its systems and the edges that owner registered.
    /// Edges that other owners placed around an owned schedule are dropped too, and `foreign_edges` counts them,
    /// so the caller can report the change. Owner 0 removes nothing.
    pub fn removeSchedulesByOwner(self: *Scheduler, owner_id: u64) !OwnerRemoval {
        if (owner_id == 0) return .{};
        if (self.executing) return error.ScheduleMutationDuringRun;
        var removal: OwnerRemoval = .{};
        removal.systems = self.removeSystemsByOwner(owner_id);
        removal.edges = self.schedules.removeEdgesByOwner(owner_id);
        var index = self.schedules.records.items.len;
        while (index > 0) {
            index -= 1;
            const owned_id = self.schedules.records.items[index].id;
            if (self.schedules.records.items[index].owner_id != owner_id) continue;
            removal.foreign_edges += self.schedules.dropEdgesReferencing(owned_id);
            self.destroyCustomLane(index);
            self.schedules.removeAt(index);
            removal.schedules += 1;
        }
        return removal;
    }

    /// Adds the ordering edge `before -> after` between schedules. See `ScheduleRegistry.addEdge` for the rules.
    pub fn addScheduleEdge(self: *Scheduler, owner_id: u64, before: ScheduleId, after: ScheduleId) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        try self.schedules.addEdge(owner_id, before, after);
    }

    /// Removes the ordering edge `before -> after`.
    pub fn removeScheduleEdge(self: *Scheduler, before: ScheduleId, after: ScheduleId) !void {
        if (self.executing) return error.ScheduleMutationDuringRun;
        try self.schedules.removeEdge(before, after);
    }

    /// Advances the frame by one step (`pre_update`, clamped `.fixed_update` ticks from `frame_dt`, `update`,
    /// `post_update`, optional `render_extract`), drains `ctx.events`, and returns the fixed step count. Frame
    /// entries run from the compiled frame plan; `.fixed` schedules run once per fixed tick.
    pub fn stepFrame(self: *Scheduler, frame_dt: f64, ctx: *SystemContext) !u32 {
        return self.stepFrameHooked(frame_dt, ctx, null);
    }

    /// `stepFrame` with an optional `hook`. The hook runs once per fixed step, right after that step's
    /// `.fixed_update` systems, so it sees the state of the step before the frame's `update` entries run.
    /// Hooks run in step order and the returned count equals their number. Errors: those of `stepFrame`,
    /// plus any error from the hook, which ends the frame at that step and resets the accumulator.
    pub fn stepFrameHooked(self: *Scheduler, frame_dt: f64, ctx: *SystemContext, hook: ?FixedStepHook) !u32 {
        if (!std.math.isFinite(frame_dt) or frame_dt < 0.0) {
            return error.InvalidDeltaTime;
        }
        try self.validateFixedTimestep();
        ctx.dt = @floatCast(frame_dt);
        ctx.fixed_dt = @floatCast(self.fixed_dt);

        // A failing stage aborts the frame; drop accumulated time so a retry cannot replay it.
        errdefer self.accumulator = 0.0;
        const plan = try self.framePlan();
        try self.runEntries(plan.pre(), ctx);

        self.accumulator += frame_dt;
        var fixed_steps: u32 = 0;
        ctx.dt = @floatCast(self.fixed_dt);
        {
            self.in_fixed_loop = true;
            defer self.in_fixed_loop = false;
            while (self.accumulator >= self.fixed_dt and fixed_steps < self.max_fixed_steps) {
                try self.runEntries(plan.fixed(), ctx);
                if (hook) |h| try h.run(h.context, self.fixed_dt);
                self.accumulator -= self.fixed_dt;
                fixed_steps += 1;
            }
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
        try self.runEntries(plan.post(), ctx);
        _ = ctx.events.drain();
        return fixed_steps;
    }

    /// Executes exactly one fixed-domain tick deterministically (no accumulator): the `.fixed_update` block of
    /// the frame plan, including fixed-domain custom schedules. Frame-domain entries keep their change cursors
    /// current but do not run. Drains any events emitted during the tick. Uses the scheduler's `fixed_dt`.
    pub fn stepFixedTick(self: *Scheduler, ctx: *SystemContext) !void {
        try self.validateFixedTimestep();
        try self.stepFixedTickWith(self.fixed_dt, ctx, null);
    }

    /// `stepFixedTick` with an explicit step delta `dt` (set as `ctx.dt` and `ctx.fixed_dt`) and an optional `hook`
    /// that runs after the tick's `.fixed_update` systems. The accumulator is not used. Fails with
    /// `InvalidFixedTimestep` unless `dt` is finite and positive. A parent app uses it to run a `.fixed_with_parent`
    /// child at the parent's fixed delta.
    pub fn stepFixedTickWith(self: *Scheduler, dt: f64, ctx: *SystemContext, hook: ?FixedStepHook) !void {
        if (!std.math.isFinite(dt) or dt <= 0.0) return error.InvalidFixedTimestep;
        ctx.dt = @floatCast(dt);
        ctx.fixed_dt = @floatCast(dt);
        ctx.fixed_alpha = 1.0;
        const plan = try self.framePlan();
        self.advanceEntries(plan.pre(), ctx.world.tick);
        self.advanceEntries(plan.post(), ctx.world.tick);
        {
            self.in_fixed_loop = true;
            defer self.in_fixed_loop = false;
            try self.runEntries(plan.fixed(), ctx);
            if (hook) |h| try h.run(h.context, dt);
        }
        _ = ctx.events.drain();
    }
};

/// Copy of every system's change-detection cursor and `Local` bytes, taken by `Scheduler.captureCursors` before a tick
/// so `restoreCursors` can undo a failed one. The entries follow the scheduler's order: stages in index order, then
/// custom schedules in registration order, and systems within each in list order. The buffers keep their capacity
/// between captures.
pub const CursorSnapshot = struct {
    allocator: std.mem.Allocator,
    /// `last_run_tick` of each system, in the order above.
    ticks: std.ArrayList(u64) = .empty,
    /// The `Local` bytes of every system that has them, concatenated in the same order.
    locals: std.ArrayList(u8) = .empty,

    /// Creates an empty snapshot that uses `allocator`. It holds no memory until the first capture.
    pub fn init(allocator: std.mem.Allocator) CursorSnapshot {
        return .{ .allocator = allocator };
    }

    /// Frees both buffers.
    pub fn deinit(self: *CursorSnapshot) void {
        self.ticks.deinit(self.allocator);
        self.locals.deinit(self.allocator);
    }
};

/// Frees a custom lane's systems, order and batch plan. The lane must not be used afterwards.
fn freeCustomLane(allocator: std.mem.Allocator, lane: *Scheduler.CustomLane) void {
    for (lane.systems.items) |system| freeStoredSystem(allocator, system);
    lane.systems.deinit(allocator);
    lane.order.deinit(allocator);
    if (lane.batch_plan) |*plan| plan.deinit();
    lane.batch_plan = null;
}

fn freeStoredSystem(allocator: std.mem.Allocator, system: StoredSystem) void {
    allocator.free(system.name);
    Scheduler.freeStringSlice(allocator, system.sets);
    Scheduler.freeStringSlice(allocator, system.after_sets);
    Scheduler.freeStringSlice(allocator, system.before_sets);
    Scheduler.freeStringSlice(allocator, system.weak_after_sets);
    Scheduler.freeStringSlice(allocator, system.weak_before_sets);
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
