//! Read-only schedule inspection (`core/schedule_inspect`).
//!
//! `ScheduleSnapshot` describes one schedule as the scheduler resolves it: serial order, parallel batch
//! boundaries, declared access keys, ordering declarations and resolved edges, owner ids, and the
//! execution counters. A snapshot describes either a stage (`capture`) or a custom schedule
//! (`captureCustom`). Everything is copied into memory the snapshot owns, so it keeps no pointers
//! into scheduler or world storage and stays valid after systems change or the `App` is destroyed.
//!
//! The snapshot is computed from the current registrations, so it is accurate even before the schedule
//! has been built. Taking one never builds, reorders or otherwise changes the scheduler.
//!
//! ```zig
//! var snapshot = try app.scheduleSnapshot(allocator, .update);
//! defer snapshot.deinit();
//! for (0..snapshot.batchCount()) |b| {
//!     for (snapshot.batch(b)) |index| std.debug.print("{s}\n", .{snapshot.systems[index].name});
//! }
//! ```

const std = @import("std");
const scheduler_mod = @import("scheduler.zig");

/// Execution counters, as in `Scheduler.stats`.
pub const Stats = scheduler_mod.Stats;
/// Thread affinity hint of a system.
pub const ThreadAffinity = scheduler_mod.ThreadAffinity;
/// Resolved ordering constraint between two system indices.
pub const Edge = scheduler_mod.Edge;

/// Declarations and resolved facts of one system. Every slice is owned by the snapshot that holds it.
pub const SystemInfo = struct {
    /// Registered system name.
    name: []const u8,
    /// Owning plugin id, or zero for an unowned system.
    owner_id: u64,
    thread_affinity: ThreadAffinity,
    /// Whether the system runs. A disabled system keeps its place in the graph.
    enabled: bool,
    /// Declared `exclusive`: never placed in a parallel batch.
    exclusive: bool,
    /// Declared `triggers_observers`: never placed in a parallel batch.
    triggers_observers: bool,
    /// Names of the sets this system belongs to.
    sets: []const []const u8,
    /// Names of the systems this one declared it must run before.
    before: []const []const u8,
    /// Names of the systems this one declared it must run after.
    after: []const []const u8,
    /// Names of the sets this one declared it must run before.
    before_sets: []const []const u8,
    /// Weak set order: after these sets only when the pair conflicts or access is unknown.
    weak_after_sets: []const []const u8 = &.{},
    /// Weak set order: before these sets only when the pair conflicts or access is unknown.
    weak_before_sets: []const []const u8 = &.{},
    /// Names of the sets this one declared it must run after.
    after_sets: []const []const u8,
    /// Declared shared-data reads, as access keys.
    reads: []const []const u8,
    /// Declared shared-data writes, as access keys.
    writes: []const []const u8,
};

/// Copied schedule graph and counters of one stage or custom schedule. Free it with `deinit`.
pub const ScheduleSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    /// Id of the schedule this snapshot describes: the reserved id of a stage, or a custom schedule id.
    schedule: scheduler_mod.ScheduleId,
    /// Stage this snapshot describes; null for a custom schedule.
    stage: ?scheduler_mod.Stage,
    /// Whether a parallel executor was configured (`Scheduler.setParallel`) when the snapshot was taken.
    parallel: bool,
    /// Copy of `Scheduler.stats` at snapshot time. It does not change afterwards.
    stats: Stats,
    /// Systems of the stage in registration order. Every index in this snapshot refers to this list.
    systems: []const SystemInfo,
    /// Serial execution order, as indices into `systems`.
    order: []const usize,
    /// Exclusive end offset of each parallel batch within `order`, as in `Scheduler.BatchPlan`.
    batch_ends: []const usize,
    /// Resolved ordering edges between indices into `systems`, sorted by `from` then `to`. Set-based
    /// constraints appear here as well as explicit `before`/`after` declarations.
    edges: []const Edge,

    /// Frees everything the snapshot owns. The snapshot must not be used afterwards.
    pub fn deinit(self: *ScheduleSnapshot) void {
        self.arena.deinit();
    }

    /// Number of parallel batches.
    pub fn batchCount(self: *const ScheduleSnapshot) usize {
        return self.batch_ends.len;
    }

    /// Indices into `systems` of batch `i`, in serial order.
    pub fn batch(self: *const ScheduleSnapshot, i: usize) []const usize {
        const start = if (i == 0) 0 else self.batch_ends[i - 1];
        return self.order[start..self.batch_ends[i]];
    }
};

/// Copies the schedule of `stage` out of `scheduler` into a snapshot that uses `allocator`. Fails with
/// the scheduler's graph errors (for example `error.DependencyCycle`) when the stage's constraints are
/// invalid. Free the result with `ScheduleSnapshot.deinit`.
pub fn capture(
    allocator: std.mem.Allocator,
    scheduler: *const scheduler_mod.Scheduler,
    stage: scheduler_mod.Stage,
) !ScheduleSnapshot {
    return captureLane(allocator, scheduler, scheduler.stages[@backingInt(stage)].items, scheduler_mod.stageId(stage), stage);
}

/// Copies custom schedule `id` out of `scheduler` into a snapshot that uses `allocator`. Fails with
/// `UnknownSchedule` or `StaleScheduleId` for an id that is not live, and with the graph errors of
/// `capture`. Free the result with `ScheduleSnapshot.deinit`.
pub fn captureCustom(
    allocator: std.mem.Allocator,
    scheduler: *const scheduler_mod.Scheduler,
    id: scheduler_mod.ScheduleId,
) !ScheduleSnapshot {
    const index = try scheduler.schedules.indexOf(id);
    return captureLane(allocator, scheduler, scheduler.custom.items[index].systems.items, id, null);
}

/// Shared capture path for stages and custom schedules. `registered` is the schedule's system list.
fn captureLane(
    allocator: std.mem.Allocator,
    scheduler: *const scheduler_mod.Scheduler,
    registered: anytype,
    schedule: scheduler_mod.ScheduleId,
    stage: ?scheduler_mod.Stage,
) !ScheduleSnapshot {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();

    const systems = try a.alloc(SystemInfo, registered.len);
    for (registered, systems) |sys, *info| {
        info.* = .{
            .name = try a.dupe(u8, sys.name),
            .owner_id = sys.owner_id,
            .thread_affinity = sys.thread_affinity,
            .enabled = sys.enabled,
            .exclusive = sys.exclusive,
            .triggers_observers = sys.triggers_observers,
            .sets = try dupeStrings(a, sys.sets),
            .before = try dupeStrings(a, sys.before),
            .after = try dupeStrings(a, sys.after),
            .before_sets = try dupeStrings(a, sys.before_sets),
            .after_sets = try dupeStrings(a, sys.after_sets),
            .weak_after_sets = try dupeStrings(a, sys.weak_after_sets),
            .weak_before_sets = try dupeStrings(a, sys.weak_before_sets),
            .reads = try dupeStrings(a, sys.reads),
            .writes = try dupeStrings(a, sys.writes),
        };
    }

    // The graph is resolved into the arena too, so the snapshot owns every slice it returns.
    const graph = try scheduler.computeLaneGraph(registered, a);
    return .{
        .arena = arena,
        .schedule = schedule,
        .stage = stage,
        .parallel = scheduler.io != null,
        .stats = scheduler.stats,
        .systems = systems,
        .order = graph.order,
        .batch_ends = graph.batch_ends,
        .edges = graph.edges,
    };
}

/// Copies a list of strings into `a`, one owned string per entry.
fn dupeStrings(a: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try a.alloc([]const u8, items.len);
    for (items, out) |item, *slot| slot.* = try a.dupe(u8, item);
    return out;
}
