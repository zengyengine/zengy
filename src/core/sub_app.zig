//! Minimal `SubApp`: an isolated child container (world, resources, scheduler, buffers) owned by a
//! parent `App`. Children are addressed by `SubAppId` and share nothing implicitly. A `manual` child runs
//! only when the host calls `App.tickSubApp`; a `fixed_with_parent` child is ticked by the parent's fixed
//! steps (see `SubAppRunMode`). Nesting is not representable: `SubApp` exposes no way to create
//! children, so only the parent owns the child list.
//!
//! The one shared resource is read-only metadata: the parent creates a blob, attaches it to a child,
//! and the child reads it through `SubApp.sharedMetadata`. The parent keeps the bytes alive until every
//! view is released.
const std = @import("std");
const world_mod = @import("world.zig");
const scheduler_mod = @import("scheduler.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const observers_mod = @import("observers.zig");
const resources_mod = @import("resources.zig");
const diagnostics_mod = @import("diagnostics.zig");
const system_params_mod = @import("system_params.zig");

/// Stable handle to a child `SubApp`. Slots are never reused, so a removed child's id stays stale.
pub const SubAppId = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Execution policy of a child. It is fixed by `App.createSubApp`; no API changes it afterwards.
pub const SubAppRunMode = enum {
    /// The child runs only when the host calls `App.tickSubApp`; parent frames never tick it.
    manual,
    /// The parent ticks the child once per parent fixed step, so the child's tick count equals the parent's
    /// fixed-step count. Placement: inside the parent's fixed loop, after that step's `.fixed_update` systems
    /// and before the frame's `update` entries (`App.tick`); `App.tickFixed` ticks it after its one fixed block.
    /// Each tick runs the child's fixed domain (its `.fixed_update` block and fixed-domain custom schedules) once,
    /// with the parent's fixed delta as `ctx.dt` and `ctx.fixedDeltaSeconds()`. The child's own accumulator is
    /// not used. The child's `startup` runs on its first tick. Host calls to `App.tickSubApp` are refused with
    /// `error.SubAppRunModeMismatch`. Children run serially on the host thread. A transactional child is restored to the
    /// state after its last completed step when a step fails (see `Registry.tickParentSteps`).
    fixed_with_parent,
};

/// Stable handle to parent-owned, read-only metadata that children can attach. Slots are never reused,
/// so a removed blob's id stays stale. Created by `App.createSharedMetadata`.
pub const SharedMetadataId = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Parent-owned storage of one metadata blob. Heap-allocated so children can keep a stable pointer to it.
const SharedMetadataEntry = struct {
    bytes: []u8,
    /// Children that currently hold a view. Removal is refused while this is non-zero.
    attachments: usize = 0,
};

/// One child's view of a shared blob. The child drops it when it detaches or is destroyed.
const MetadataAttachment = struct {
    id: SharedMetadataId,
    entry: *SharedMetadataEntry,
};

/// Configuration for `App.createSubApp`. The child copies `name`. `fixed_dt` drives a `manual` child's own
/// accumulator; a `fixed_with_parent` child ticks at the parent's fixed delta and ignores it.
pub const SubAppOptions = struct {
    name: []const u8,
    run_mode: SubAppRunMode = .manual,
    fixed_dt: f64 = 1.0 / 60.0,
    event_queue_capacity: usize = 1024,
    event_overflow_policy: events_mod.OverflowPolicy = .drop_newest,
    log_capacity: usize = 256,
    /// Opt-in transactional ticks, off by default. When true, every tick first captures the child's world (entities,
    /// components, relation edges) and its scheduler cursors. A tick that fails restores them, so the child keeps its
    /// state after the last completed tick, and relation edges cannot be removed while the tick runs
    /// (`error.RelationRemovalRefused`). The capture is paid on every tick, failing or not: it copies the whole child
    /// world. Measured in a Debug build with about 28 bytes of component data per entity: a transactional fixed tick
    /// costs 2.5 ms at 100k entities, 0.22 ms at 10k and 29 us at 1k, while a default tick costs 1 to 2 us at every size
    /// because it captures nothing. When false, no capture happens, and a failed tick keeps the direct writes its
    /// systems made before the failure.
    transactional: bool = false,
};

/// Read-only view of the parent that an extractor receives. Components are read through the
/// const accessors of `World`; the parent's resources and command buffers are not exposed.
pub const ParentView = struct {
    world: *const world_mod.World,
};

/// Copies data from the parent into the child. Every write goes to `staging`, which the child
/// applies only after the extractor returns without error. On error the child is left unchanged.
pub const Extractor = *const fn (parent: ParentView, staging: *commands_mod.CommandBuffer) anyerror!void;

/// The child state that a failed tick returns to: its world and its scheduler cursors, as they were after the last
/// completed tick. `SubApp` captures it before every tick. The buffers are kept between ticks, so a steady
/// capture/restore cycle allocates nothing once they have grown.
const TickCheckpoint = struct {
    world: world_mod.World.Snapshot,
    cursors: scheduler_mod.CursorSnapshot,
};

/// One isolated child container. Heap-allocated by `Registry` so its address is stable.
pub const SubApp = struct {
    allocator: std.mem.Allocator,
    name: []u8,
    run_mode: SubAppRunMode,
    world: world_mod.World,
    resources: resources_mod.ResourceRegistry,
    scheduler: scheduler_mod.Scheduler,
    commands: commands_mod.CommandBuffer,
    events: events_mod.EventBus,
    observers: observers_mod.ObserverRegistry,
    diagnostics: diagnostics_mod.Diagnostics,
    extractor: ?Extractor = null,
    /// `.created` until the first tick builds the schedules and runs `.startup`; `.failed` after an
    /// error in that step, and every later tick then reports `error.SubAppFailed`.
    phase: Phase = .created,
    /// True while an extract or tick of this child is on the stack. Reentry is rejected.
    busy: bool = false,
    /// Set when the owner's plugin unloaded while this child was running or inside the parent's fixed loop. Such a
    /// child takes no tick or extract (`SubAppBusy`), is skipped by the parent's fixed steps, and is destroyed by
    /// `Registry.flushDeferredRemovals` once it is idle and outside the fixed loop.
    pending_unload: bool = false,
    /// Plugin owner that created the child; 0 when the app itself did. See `Registry.removeOwnedBy`.
    owner_id: u64 = 0,
    /// Read-only views of parent-owned shared metadata. Released by `destroy`.
    metadata: std.ArrayList(MetadataAttachment) = .empty,
    /// State after the last completed tick, restored when the next tick fails. Captured before every tick, and only
    /// while `transactional` is set (see `SubAppOptions.transactional`).
    checkpoint: TickCheckpoint,
    /// Whether ticks capture a checkpoint, freeze relation removals, and roll back on failure. Fixed by `createSubApp`.
    transactional: bool = false,

    /// Lifecycle of a child: built on the first tick, `failed` when that build errors.
    pub const Phase = enum { created, ready, failed };

    /// Returns the bytes of shared metadata `id` attached to this child, or null when it is not attached.
    /// The slice is read-only and stays valid until the view is detached or the child is destroyed.
    pub fn sharedMetadata(self: *const SubApp, id: SharedMetadataId) ?[]const u8 {
        for (self.metadata.items) |attachment| {
            if (attachment.id == id) return attachment.entry.bytes;
        }
        return null;
    }

    /// Allocates a child whose world uses `world_index` as its `WorldId.index` and as the high 32
    /// bits of its GUID namespace, so no two worlds of one process mint the same GUID.
    fn create(allocator: std.mem.Allocator, world_index: u32, owner_id: u64, options: SubAppOptions) !*SubApp {
        // Every fallible step comes before the struct literal, so no error path has to unwind
        // half-built subsystems. The remaining `*.init` calls cannot fail.
        var world = world_mod.World.init(allocator, .{ .index = world_index, .generation = 1 });
        errdefer world.deinit();
        try world.setGuidNamespace(world_index);
        const name = try allocator.dupe(u8, options.name);
        errdefer allocator.free(name);
        const child = try allocator.create(SubApp);
        errdefer allocator.destroy(child);

        var scheduler = scheduler_mod.Scheduler.init(allocator);
        scheduler.fixed_dt = options.fixed_dt;
        child.* = .{
            .allocator = allocator,
            .name = name,
            .run_mode = options.run_mode,
            .owner_id = owner_id,
            .world = world,
            .resources = resources_mod.ResourceRegistry.init(allocator),
            .scheduler = scheduler,
            .commands = commands_mod.CommandBuffer.init(allocator),
            .events = events_mod.EventBus.init(allocator, options.event_queue_capacity, options.event_overflow_policy),
            .observers = observers_mod.ObserverRegistry.init(allocator),
            .diagnostics = diagnostics_mod.Diagnostics.init(allocator, options.log_capacity),
            .checkpoint = .{
                .world = world_mod.World.Snapshot.init(allocator),
                .cursors = scheduler_mod.CursorSnapshot.init(allocator),
            },
            .transactional = options.transactional,
        };
        return child;
    }

    /// Runs `.shutdown` for a started child, releases every subsystem and shared-metadata view, then frees
    /// the child. Views are released first so the parent may free the blobs once this returns.
    fn destroy(self: *SubApp) void {
        std.debug.assert(!self.busy);
        if (self.phase == .ready) {
            var ctx = self.makeContext(0.0);
            self.scheduler.runStage(.shutdown, &ctx) catch {};
        }
        self.world.destroyEntities();
        self.observers.deinit();
        self.resources.deinit();
        self.events.deinit();
        self.commands.deinit();
        self.scheduler.deinit();
        self.world.deinit();
        self.diagnostics.deinit();
        self.checkpoint.world.deinit();
        self.checkpoint.cursors.deinit();
        for (self.metadata.items) |attachment| attachment.entry.attachments -= 1;
        self.metadata.deinit(self.allocator);
        const allocator = self.allocator;
        allocator.free(self.name);
        allocator.destroy(self);
    }

    /// Registers a system in the child's scheduler. Only allowed before the first tick.
    pub fn addSystem(self: *SubApp, desc: scheduler_mod.SystemDescriptor) !void {
        if (self.busy) return error.SubAppBusy;
        if (self.phase != .created) return error.SubAppAlreadyStarted;
        try self.scheduler.addSystem(desc);
    }

    /// Typed-parameter form of `addSystem`, mirroring `App.addTypedSystem`.
    pub fn addTypedSystem(self: *SubApp, options: system_params_mod.Options, comptime func: anytype) !void {
        try self.addSystem(system_params_mod.descriptor(func, options));
    }

    /// Runs one child frame of `frame_dt` seconds, building the schedules and running `.startup` on the first
    /// call. Only `manual` children accept it: the parent's frame never calls it, and the host gets
    /// `error.SubAppRunModeMismatch` for a `fixed_with_parent` child. Errors: `SubAppBusy` (also while the child is
    /// pending unload), `SubAppFailed`, `SubAppRunModeMismatch`, and the errors of the child's schedules. A transactional
    /// child is restored to the state after its last completed tick on such an error. Any other child keeps the writes
    /// its systems made before the error (see `SubAppOptions.transactional`).
    pub fn tick(self: *SubApp, frame_dt: f64) !void {
        if (self.busy or self.pending_unload) return error.SubAppBusy;
        if (self.run_mode != .manual) return error.SubAppRunModeMismatch;
        if (self.phase == .failed) return error.SubAppFailed;
        self.busy = true;
        defer self.busy = false;

        try self.ensureStarted(self.scheduler.fixed_dt);
        if (self.transactional) try self.captureCheckpoint();
        self.world.relations.removals_frozen = self.transactional;
        defer self.world.relations.removals_frozen = false;
        var ctx = self.makeContext(@floatCast(frame_dt));
        _ = self.scheduler.stepFrame(frame_dt, &ctx) catch |err| {
            if (self.transactional) self.restoreCheckpoint();
            return err;
        };
    }

    /// Records the state that a failed tick returns to. Runs after `ensureStarted`, so a successful startup is part of
    /// that state. Fails with `error.OutOfMemory` before any system runs, so a tick never runs without a way back.
    fn captureCheckpoint(self: *SubApp) !void {
        try self.checkpoint.world.capture(&self.world);
        try self.scheduler.captureCursors(&self.checkpoint.cursors);
    }

    /// Returns the child world and scheduler cursors to the state that `captureCheckpoint` recorded. Infallible.
    fn restoreCheckpoint(self: *SubApp) void {
        self.checkpoint.world.restore(&self.world);
        self.scheduler.restoreCursors(&self.checkpoint.cursors);
    }

    /// Builds the schedules and runs `.startup` once, on the first tick of either run mode. `fixed_dt` is the
    /// fixed delta the startup systems see. A failure here leaves the child `.failed` for good.
    fn ensureStarted(self: *SubApp, fixed_dt: f64) !void {
        if (self.phase != .created) return;
        self.scheduler.buildAll() catch |err| {
            self.phase = .failed;
            return err;
        };
        var startup = self.makeContext(0.0);
        startup.fixed_dt = @floatCast(fixed_dt);
        self.scheduler.runStage(.startup, &startup) catch |err| {
            self.phase = .failed;
            return err;
        };
        self.phase = .ready;
    }

    /// One parent fixed step of a `fixed_with_parent` child: starts it on the first call, then runs its fixed
    /// domain once at `fixed_dt`. Only `Registry.tickParentSteps` calls it, inside the parent's fixed loop.
    /// Errors: `SubAppBusy`, `SubAppFailed`, and the errors of the child's schedules. On a schedule error the child is
    /// restored to the state after its last completed step. See `Registry.tickParentSteps`.
    fn tickParentStep(self: *SubApp, fixed_dt: f64) !void {
        if (self.busy) return error.SubAppBusy;
        if (self.phase == .failed) return error.SubAppFailed;
        self.busy = true;
        defer self.busy = false;

        try self.ensureStarted(fixed_dt);
        if (self.transactional) try self.captureCheckpoint();
        self.world.relations.removals_frozen = self.transactional;
        defer self.world.relations.removals_frozen = false;
        var ctx = self.makeContext(@floatCast(fixed_dt));
        self.scheduler.stepFixedTickWith(fixed_dt, &ctx, null) catch |err| {
            if (self.transactional) self.restoreCheckpoint();
            return err;
        };
    }

    /// Runs the extractor against `parent`, then applies its staged commands to the child world.
    /// The parent is reachable only through the const `ParentView`, and the child only through the staged
    /// `CommandBuffer`. If the extractor returns an error, or `CommandBuffer.apply` fails (schema errors are
    /// caught in its preflight, out-of-memory in its reserve steps), the child world, its event queue and its
    /// tick stay as they were. Errors: `SubAppBusy` (also while the child is pending unload), `MissingSubAppExtractor`,
    /// the extractor's error, `error.OutOfMemory`, and the errors of `CommandBuffer.apply`.
    pub fn extract(self: *SubApp, parent: ParentView) !void {
        if (self.busy or self.pending_unload) return error.SubAppBusy;
        const extractor = self.extractor orelse return error.MissingSubAppExtractor;
        self.busy = true;
        defer self.busy = false;

        var staging = commands_mod.CommandBuffer.init(self.allocator);
        defer staging.deinit();
        try extractor(parent, &staging);
        try staging.apply(&self.world, &self.events);
    }

    fn makeContext(self: *SubApp, dt: f32) scheduler_mod.SystemContext {
        return .{
            .world = &self.world,
            .commands = &self.commands,
            .events = &self.events,
            .observers = &self.observers,
            .resources = &self.resources,
            .diagnostics = &self.diagnostics,
            .dt = dt,
            .fixed_dt = @floatCast(self.scheduler.fixed_dt),
        };
    }
};

/// Owns every child of one parent `App`. Slots are append-only, so an index is never reused and
/// `WorldId.index` values are never repeated within the parent.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,
    /// Next `WorldId.index` for a child. The parent's own world uses index 0.
    next_world_index: u32 = 1,

    /// One registry slot. `generation` is bumped on removal, so ids issued before it go stale.
    pub const Slot = struct {
        generation: u32,
        child: ?*SubApp,
    };

    /// Creates an empty registry for one parent app.
    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    /// True while any child is running or extracting, or while `parent_fixed_loop` is set and a `fixed_with_parent`
    /// child is live: the parent's fixed loop ticks such a child between steps, so it must not be unloaded then.
    /// Unload entry points (`App.tryShutdown`, `App.initialize`) refuse in that state.
    pub fn anyBusy(self: *const Registry, parent_fixed_loop: bool) bool {
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.busy or refusedByParentLoop(child, parent_fixed_loop)) return true;
        }
        return false;
    }

    /// Destroys every live child and retires its id. The ids stay stale; the registry can still be used.
    /// Callers must not run this while a child is on the stack: `App` refuses shutdown in that case.
    pub fn destroyAll(self: *Registry) void {
        for (self.slots.items) |*slot| {
            const child = slot.child orelse continue;
            child.destroy();
            slot.child = null;
            slot.generation +%= 1;
        }
    }

    /// Destroys every live child and frees the slot list. Called from `App.deinit`.
    pub fn deinit(self: *Registry) void {
        self.destroyAll();
        self.slots.deinit(self.allocator);
    }

    /// Creates a child owned by `owner_id` (0 for the app itself) and returns its id.
    pub fn create(self: *Registry, options: SubAppOptions, owner_id: u64) !SubAppId {
        if (self.next_world_index == std.math.maxInt(u32)) return error.TooManySubApps;
        const index: u32 = std.math.cast(u32, self.slots.items.len) orelse return error.TooManySubApps;
        const child = try SubApp.create(self.allocator, self.next_world_index, owner_id, options);
        errdefer child.destroy();
        try self.slots.append(self.allocator, .{ .generation = 1, .child = child });
        self.next_world_index += 1;
        return .{ .index = index, .generation = 1 };
    }

    /// Returns the live child for `id`, or null when the id is stale or was never issued.
    pub fn find(self: *Registry, id: SubAppId) ?*SubApp {
        if (id.index >= self.slots.items.len) return null;
        const slot = self.slots.items[id.index];
        if (slot.generation != id.generation) return null;
        return slot.child;
    }

    /// Destroys every child created by plugin `owner_id` and retires their ids, returning how many were
    /// destroyed. Owner 0 (the app itself) matches nothing. Returns `error.SubAppBusy` without removing
    /// anything when one of those children is running or extracting, or is `fixed_with_parent` while the
    /// parent's fixed loop runs (`parent_fixed_loop`).
    pub fn removeOwnedBy(self: *Registry, owner_id: u64, parent_fixed_loop: bool) !usize {
        if (owner_id == 0) return 0;
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.owner_id == owner_id and (child.busy or refusedByParentLoop(child, parent_fixed_loop))) {
                return error.SubAppBusy;
            }
        }
        var removed: usize = 0;
        for (self.slots.items) |*slot| {
            const child = slot.child orelse continue;
            if (child.owner_id != owner_id) continue;
            child.destroy();
            slot.child = null;
            slot.generation +%= 1;
            removed += 1;
        }
        return removed;
    }

    /// Marks every live child of plugin `owner_id` as pending unload, instead of destroying it, and returns how many
    /// were marked. This is the cleanup path's fallback when `removeOwnedBy` refuses: that path cannot return an
    /// error. A marked child takes no more ticks and is destroyed by `flushDeferredRemovals`. Owner 0 matches nothing.
    pub fn deferOwnedRemoval(self: *Registry, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        var marked: usize = 0;
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.owner_id != owner_id) continue;
            child.pending_unload = true;
            marked += 1;
        }
        return marked;
    }

    /// Destroys every child marked by `deferOwnedRemoval` that is idle and outside the parent's fixed loop
    /// (`parent_fixed_loop` false), and retires its id. A child that is still running, or inside the loop, stays
    /// marked for the next call. `App` calls it when a tick ends, so a deferred child is removed exactly once.
    pub fn flushDeferredRemovals(self: *Registry, parent_fixed_loop: bool) void {
        for (self.slots.items) |*slot| {
            const child = slot.child orelse continue;
            if (!child.pending_unload or child.busy or refusedByParentLoop(child, parent_fixed_loop)) continue;
            child.destroy();
            slot.child = null;
            slot.generation +%= 1;
        }
    }

    /// Destroys the child and retires its id. Refused with `SubAppBusy` while the child is running or extracting,
    /// and while the child is `fixed_with_parent` and the parent's fixed loop runs (`parent_fixed_loop`).
    /// Errors: `StaleSubAppId`, `SubAppBusy`.
    pub fn remove(self: *Registry, id: SubAppId, parent_fixed_loop: bool) !void {
        const child = self.find(id) orelse return error.StaleSubAppId;
        if (child.busy or refusedByParentLoop(child, parent_fixed_loop)) return error.SubAppBusy;
        child.destroy();
        const slot = &self.slots.items[id.index];
        slot.child = null;
        slot.generation +%= 1;
    }

    /// Ticks every live `fixed_with_parent` child once, in slot order, for one parent fixed step of `fixed_dt`.
    /// Called by the parent's fixed loop through `fixedStepHook`, on the host thread, after that step's
    /// `.fixed_update` systems. The first child that fails ends the loop: its error is returned, so the parent's
    /// remaining fixed steps and its `update` entries of that frame do not run. Earlier children of that step
    /// keep their tick. A transactional child (`SubAppOptions.transactional`) is restored to the state after its last
    /// completed step, so it stays readable and its next successful step starts from that state:
    ///   - the child's world is restored: entity lifetimes, component values, change and removal records, GUIDs and
    ///     pool storage. Direct writes made by systems earlier in the failed step are undone too, as are spawns and
    ///     component adds or removes. `SubApp` captures the checkpoint before each step, which costs one copy of the
    ///     child's world on every step, failing or not (see `World.Snapshot`);
    ///   - relation edges: a transactional step refuses every removal, so only the edges it added are undone. A despawn
    ///     of an entity with edges fails with `error.RelationRemovalRefused` and changes nothing;
    ///   - the scheduler's change cursors and `Local` state are restored with it, so the next step does not skip
    ///     or replay changes;
    ///   - not restored: resources, observer callbacks and other side effects outside the world.
    ///     Events queued before the failure stay queued and are dispatched by the child's next successful step;
    ///   - the failing lane's staged commands are discarded by the scheduler, as before.
    /// A child that is not transactional (the default) keeps the direct writes of the failed step and pays no capture.
    /// Errors: `SubAppBusy`, `SubAppFailed`, and the errors of the child's schedules.
    pub fn tickParentSteps(self: *Registry, fixed_dt: f64) !void {
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.run_mode != .fixed_with_parent) continue;
            // A child whose owner unloaded in this loop is not stepped again; it is destroyed when the tick ends.
            if (child.pending_unload) continue;
            try child.tickParentStep(fixed_dt);
        }
    }

    /// Returns the hook that `App` passes to `Scheduler.stepFrameHooked` and `Scheduler.stepFixedTickWith`, so
    /// the parent's fixed loop calls `tickParentSteps`. The hook borrows `self`, which must not move while it runs.
    pub fn fixedStepHook(self: *Registry) scheduler_mod.FixedStepHook {
        return .{ .context = self, .run = runFixedStepHook };
    }

    fn runFixedStepHook(context: *anyopaque, fixed_dt: f64) anyerror!void {
        const registry: *Registry = @ptrCast(@alignCast(context));
        try registry.tickParentSteps(fixed_dt);
    }
};

/// True when removing `child` now would take it out from under the parent's fixed loop. Only
/// `fixed_with_parent` children are tied to that loop; `manual` children may be removed at any time they are idle.
fn refusedByParentLoop(child: *const SubApp, parent_fixed_loop: bool) bool {
    return parent_fixed_loop and child.run_mode == .fixed_with_parent;
}

/// Owns the shared metadata blobs of one parent `App`. A child keeps a pointer to each blob it has a view of,
/// so the parent must destroy its children before `deinit`; `App.deinit` does that.
pub const SharedMetadataRegistry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,

    /// One registry slot. `generation` is bumped on removal, so ids issued before it go stale.
    const Slot = struct {
        generation: u32,
        entry: ?*SharedMetadataEntry,
    };

    /// Creates an empty registry for one parent app.
    pub fn init(allocator: std.mem.Allocator) SharedMetadataRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees every blob and the slot list. Every view must already be released; the parent guarantees it by
    /// destroying its children first.
    pub fn deinit(self: *SharedMetadataRegistry) void {
        for (self.slots.items) |*slot| {
            const entry = slot.entry orelse continue;
            std.debug.assert(entry.attachments == 0);
            self.allocator.free(entry.bytes);
            self.allocator.destroy(entry);
            slot.entry = null;
        }
        self.slots.deinit(self.allocator);
    }

    /// Copies `bytes` into parent-owned storage and returns its id. The blob is read-only for children and lives
    /// until `remove` or `deinit`. Errors: `OutOfMemory`, `TooManySharedMetadata`.
    pub fn create(self: *SharedMetadataRegistry, bytes: []const u8) !SharedMetadataId {
        const index = std.math.cast(u32, self.slots.items.len) orelse return error.TooManySharedMetadata;
        const copy = try self.allocator.dupe(u8, bytes);
        errdefer self.allocator.free(copy);
        const entry = try self.allocator.create(SharedMetadataEntry);
        errdefer self.allocator.destroy(entry);
        entry.* = .{ .bytes = copy };
        try self.slots.append(self.allocator, .{ .generation = 1, .entry = entry });
        return .{ .index = index, .generation = 1 };
    }

    /// Frees blob `id`. Refused with `SharedMetadataInUse` while any child still holds a view.
    /// Errors: `StaleSharedMetadataId`, `SharedMetadataInUse`.
    pub fn remove(self: *SharedMetadataRegistry, id: SharedMetadataId) !void {
        const entry = self.find(id) orelse return error.StaleSharedMetadataId;
        if (entry.attachments != 0) return error.SharedMetadataInUse;
        self.allocator.free(entry.bytes);
        self.allocator.destroy(entry);
        const slot = &self.slots.items[id.index];
        slot.entry = null;
        slot.generation +%= 1;
    }

    /// Gives `child` a read-only view of blob `id`. Errors: `StaleSharedMetadataId`, `SharedMetadataAlreadyAttached`,
    /// `OutOfMemory`. The caller checks that the child is not running.
    pub fn attachTo(self: *SharedMetadataRegistry, child: *SubApp, id: SharedMetadataId) !void {
        const entry = self.find(id) orelse return error.StaleSharedMetadataId;
        if (child.sharedMetadata(id) != null) return error.SharedMetadataAlreadyAttached;
        try child.metadata.append(child.allocator, .{ .id = id, .entry = entry });
        entry.attachments += 1;
    }

    /// Releases the view of blob `id` that `child` holds. Errors: `SharedMetadataNotAttached`. The caller checks
    /// that the child is not running.
    pub fn detachFrom(child: *SubApp, id: SharedMetadataId) !void {
        for (child.metadata.items, 0..) |attachment, index| {
            if (attachment.id != id) continue;
            attachment.entry.attachments -= 1;
            _ = child.metadata.swapRemove(index);
            return;
        }
        return error.SharedMetadataNotAttached;
    }

    /// Returns the live blob for `id`, or null when the id is stale or was never issued.
    fn find(self: *SharedMetadataRegistry, id: SharedMetadataId) ?*SharedMetadataEntry {
        if (id.index >= self.slots.items.len) return null;
        const slot = self.slots.items[id.index];
        if (slot.generation != id.generation) return null;
        return slot.entry;
    }
};
