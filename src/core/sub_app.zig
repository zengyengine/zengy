//! Minimal `SubApp`: an isolated child container (world, resources, scheduler, buffers) owned by a
//! parent `App`. Children are addressed by `SubAppId` and share nothing implicitly. A `manual` child runs
//! only when the host calls `App.tickSubApp`; a `fixed_with_parent` child is ticked by the parent's fixed
//! steps (see `SubAppRunMode`). Nesting is not representable: `SubApp` exposes no way to create
//! children, so only the parent owns the child list.
//!
//! Two kinds of data cross the parent/child boundary, both explicit:
//!   - read-only metadata: the parent creates a blob, attaches it to a child, and the child reads it through
//!     `SubApp.sharedMetadata`. The parent keeps the bytes alive until every view is released;
//!   - resource leases: the parent leases one of its resources to a child (`App.leaseResourceToSubApp`). The child
//!     gets its own copy, refreshed by every extract, and a `handoff` lease also publishes the copy back after each
//!     successful child tick. A live lease blocks shutdown (`App.tryShutdown`), and removing the child ends its leases.
//!     A leased resource type stays in the parent: `App.removeResource` returns `error.ResourceLeasedToSubApp` while any
//!     child holds a lease on it. The check is on that path only. A raw `App.resources.remove` is not checked, and the
//!     holding child's next extract or tick then fails with `error.LeasedResourceMissing`.
//!
//! Plugin unload (the choice): a plugin's children are destroyed by its stop or rollback, and the entry points that unload
//! plugins refuse before any stop runs. `App.tryShutdown` and `App.initialize` return `error.SubAppBusy` while a child is
//! running or extracting, or while a `fixed_with_parent` child is live during the parent's fixed loop. They return
//! `error.SubAppLeaseHeld` while a child holds a lease. The stop path cannot return an error, so there an idle child is
//! destroyed at once. A child that is running is marked `pending_unload` instead: it takes no more ticks and is destroyed
//! when its tick or the parent's frame ends (`Registry.flushDeferredRemovals`). A child's leases end with the child, so no
//! consumer of a plugin outlives the plugin.
//!
//! Nested runs (the choice): a run never starts while another child is running. `App.tick`, `App.tickFixed`,
//! `App.tickSubApp` and `App.extractSubApp` return `error.SubAppBusy` while any child is inside a tick or an extract, so a
//! child's system cannot run a sibling child or a parent frame. Only the parent creates children (see the header above),
//! so a child never owns another child.
const std = @import("std");
const world_mod = @import("world.zig");
const scheduler_mod = @import("scheduler.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const observers_mod = @import("observers.zig");
const resources_mod = @import("resources.zig");
const diagnostics_mod = @import("diagnostics.zig");
const system_params_mod = @import("system_params.zig");

/// Generational handle to a child `SubApp`. Retired slots may be reused, but old ids stay stale.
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

/// How a leased parent resource reaches its child. Both policies give the child its own copy, refreshed by every
/// `App.extractSubApp`; they differ in whether the child's writes return to the parent.
pub const SubAppSyncPolicy = enum {
    /// The child reads a copy taken at extract time. Its writes are never published, and the next extract replaces them.
    read_only_snapshot,
    /// The child may write its copy during its tick. The parent receives the copy only when that tick completes without
    /// error, so during the tick the parent still holds its own value. The parent must not write the resource between an
    /// extract and the child's next tick: that tick's publish overwrites the parent value.
    handoff,
};

/// Generational handle to a lease that a parent holds on one resource type for one child. Released lease
/// slots are reused with a higher generation, so a released lease's id stays stale. Created by `App.leaseResourceToSubApp`.
pub const SubAppLeaseId = packed struct(u64) {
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
    /// True once `destroy` has started so reentrant operations cannot mutate or destroy the child again.
    destroying: bool = false,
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
        std.debug.assert(!self.busy and !self.destroying);
        self.destroying = true;
        self.busy = true;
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
        if (self.busy or self.destroying) return error.SubAppBusy;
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
        if (self.busy or self.destroying or self.pending_unload) return error.SubAppBusy;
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
        if (self.busy or self.destroying) return error.SubAppBusy;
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
        if (self.busy or self.destroying or self.pending_unload) return error.SubAppBusy;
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

/// Copy operations of one leased resource type. `LeaseAdapter(T)` generates them, so the registry copies values
/// without knowing `T`. Only `attach` allocates. Every other copy runs right after a check that both sides hold the
/// resource, so a failure there means the host removed a copy behind the lease's back.
const LeaseOps = struct {
    /// True when the parent holds the leased resource.
    parent_has: *const fn (parent: *const resources_mod.ResourceRegistry) bool,
    /// True when the child holds its copy.
    child_has: *const fn (child: *const resources_mod.ResourceRegistry) bool,
    /// Inserts the child's copy from the parent. Called once, when the lease is created.
    attach: *const fn (parent: *const resources_mod.ResourceRegistry, child: *resources_mod.ResourceRegistry) anyerror!void,
    /// Overwrites the child's copy with the parent value. Called after every extract.
    refresh: *const fn (parent: *const resources_mod.ResourceRegistry, child: *resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void,
    /// Overwrites the parent value with the child's copy. Called after every successful handoff tick.
    publish: *const fn (parent: *resources_mod.ResourceRegistry, child: *const resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void,
    /// Removes the child's copy.
    detach: *const fn (child: *resources_mod.ResourceRegistry) void,
};

/// Builds the `LeaseOps` of resource type `T`. A leased type is copied by value, so it must not own memory: a
/// `deinit` would mean two owners of the same allocation after a copy.
fn LeaseAdapter(comptime T: type) type {
    if (@hasDecl(T, "deinit")) {
        @compileError("a leased resource is copied by value, so it must not have deinit: " ++ @typeName(T));
    }
    return struct {
        const ops: LeaseOps = .{
            .parent_has = parentHas,
            .child_has = childHas,
            .attach = attach,
            .refresh = refresh,
            .publish = publish,
            .detach = detach,
        };

        fn parentHas(parent: *const resources_mod.ResourceRegistry) bool {
            return parent.contains(T);
        }

        fn childHas(child: *const resources_mod.ResourceRegistry) bool {
            return child.contains(T);
        }

        fn attach(parent: *const resources_mod.ResourceRegistry, child: *resources_mod.ResourceRegistry) anyerror!void {
            const source = parent.getConst(T) orelse return error.LeasedResourceMissing;
            try child.insert(T, source.*);
        }

        fn refresh(parent: *const resources_mod.ResourceRegistry, child: *resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void {
            const source = parent.getConst(T) orelse return error.LeasedResourceMissing;
            const target = child.get(T) orelse return error.LeasedResourceMissing;
            target.* = source.*;
        }

        fn publish(parent: *resources_mod.ResourceRegistry, child: *const resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void {
            const source = child.getConst(T) orelse return error.LeasedResourceMissing;
            const target = parent.get(T) orelse return error.LeasedResourceMissing;
            target.* = source.*;
        }

        fn detach(child: *resources_mod.ResourceRegistry) void {
            _ = child.remove(T);
        }
    };
}

/// One live lease: `child` holds a copy of the parent's resource type, kept in step under `policy`.
const Lease = struct {
    child: SubAppId,
    policy: SubAppSyncPolicy,
    type_key: u64,
    /// `@typeName` of the leased type. Static, so the lease does not own it.
    type_name: []const u8,
    ops: *const LeaseOps,
};

/// Sentinel stored in `LeaseSlot.next_free` and `Registry.free_lease_head` when the free list ends.
const no_free_lease: u32 = std.math.maxInt(u32);

/// One lease slot. `generation` is bumped when the lease ends, so ids issued before that go stale.
const LeaseSlot = struct {
    generation: u32,
    lease: ?Lease,
    next_free: u32 = no_free_lease,
};

/// Owns every child of one parent `App`. Child slots are recycled generationally; WorldId indices
/// remain monotonic and are never repeated within the parent.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(Slot) = .empty,
    free_slot_head: u32 = no_free_lease,
    /// Next `WorldId.index` for a child. The parent's own world uses index 0.
    next_world_index: u32 = 1,
    /// Resource leases held by children. Released slots are recycled through `free_lease_head` while generational
    /// handles keep old ids stale. A lease ends when its child is destroyed or when `releaseLease` ends it.
    leases: std.ArrayList(LeaseSlot) = .empty,
    /// Head index of the intrusive free list of released `leases` slots, or `no_free_lease` when empty.
    free_lease_head: u32 = no_free_lease,
    /// Number of live entries in `leases`. Shutdown is refused while it is non-zero (`hasLeases`).
    live_leases: usize = 0,
    /// Number of `SubApp` destructions currently on the stack. Prevents reentrant ticks, extracts, or shutdowns.
    active_destructions: usize = 0,

    /// One registry slot. `generation` is bumped on removal, so ids issued before it go stale.
    pub const Slot = struct {
        generation: u32,
        child: ?*SubApp,
        next_free: u32 = no_free_lease,
    };

    /// Creates an empty registry for one parent app.
    pub fn init(allocator: std.mem.Allocator) Registry {
        return .{ .allocator = allocator };
    }

    /// True while any child is running, extracting, or being destroyed, or while `parent_fixed_loop` is set and a
    /// `fixed_with_parent` child is live: the parent's fixed loop ticks such a child between steps, so it must not be
    /// unloaded then. Unload entry points (`App.tryShutdown`, `App.initialize`) refuse in that state.
    pub fn anyBusy(self: *const Registry, parent_fixed_loop: bool) bool {
        if (self.active_destructions != 0) return true;
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.busy or child.destroying or refusedByParentLoop(child, parent_fixed_loop)) return true;
        }
        return false;
    }

    /// Destroys every live child, ends their leases, and retires their ids. The ids stay stale; the registry can still
    /// be used. Callers must not run this while a child is on the stack: `App` refuses shutdown in that case.
    pub fn destroyAll(self: *Registry) void {
        while (true) {
            var index: usize = 0;
            while (index < self.slots.items.len and self.slots.items[index].child == null) : (index += 1) {}
            if (index == self.slots.items.len) break;
            self.destroySlot(index);
        }
    }

    /// Destroys every live child and frees the slot and lease lists. Called from `App.deinit`.
    pub fn deinit(self: *Registry) void {
        self.destroyAll();
        self.slots.deinit(self.allocator);
        self.leases.deinit(self.allocator);
    }

    /// Destroys the live child in slot `index`, ends its leases, and retires its id before `.shutdown` runs so
    /// reentrant lookups or removals cannot observe or destroy the child a second time. The caller checks that the
    /// child is idle. Its leased copies go with it, so they are not removed one by one.
    fn destroySlot(self: *Registry, index: usize) void {
        const slot = &self.slots.items[index];
        const child = slot.child orelse return;
        std.debug.assert(!child.busy and !child.destroying);
        const child_id: SubAppId = .{ .index = @intCast(index), .generation = slot.generation };
        // Retire the slot and end leases before `child.destroy()` runs `.shutdown` callbacks (which could create
        // new children and reallocate `slots`, or attempt to remove or tick the same id again).
        slot.child = null;
        const reusable = slot.generation != std.math.maxInt(u32);
        slot.generation = if (reusable) slot.generation + 1 else 0;
        self.dropLeasesOf(child_id);
        self.active_destructions += 1;
        defer self.active_destructions -= 1;
        child.destroy();
        // Publish the free-list entry only after teardown returns. A shutdown callback can create
        // children, but it cannot reuse the slot whose destructor is currently on the stack.
        if (reusable) {
            const retired = &self.slots.items[index];
            retired.next_free = self.free_slot_head;
            self.free_slot_head = @intCast(index);
        }
    }

    /// Creates a child owned by `owner_id` (0 for the app itself) and returns its id.
    pub fn create(self: *Registry, options: SubAppOptions, owner_id: u64) !SubAppId {
        if (self.next_world_index == std.math.maxInt(u32)) return error.TooManySubApps;
        const reuse_slot = self.free_slot_head != no_free_lease;
        const index: u32 = if (reuse_slot)
            self.free_slot_head
        else
            (std.math.cast(u32, self.slots.items.len) orelse return error.TooManySubApps);
        const child = try SubApp.create(self.allocator, self.next_world_index, owner_id, options);
        errdefer child.destroy();
        if (reuse_slot) {
            const slot = &self.slots.items[index];
            std.debug.assert(slot.child == null and slot.generation != 0);
            self.free_slot_head = slot.next_free;
            slot.next_free = no_free_lease;
            slot.child = child;
        } else {
            try self.slots.append(self.allocator, .{ .generation = 1, .child = child });
        }
        self.next_world_index += 1;
        return .{ .index = index, .generation = self.slots.items[index].generation };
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
    /// anything when one of those children is running, extracting, or being destroyed, or is `fixed_with_parent`
    /// while the parent's fixed loop runs (`parent_fixed_loop`).
    pub fn removeOwnedBy(self: *Registry, owner_id: u64, parent_fixed_loop: bool) !usize {
        if (owner_id == 0) return 0;
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.owner_id == owner_id and (child.busy or child.destroying or refusedByParentLoop(child, parent_fixed_loop))) {
                return error.SubAppBusy;
            }
        }
        var removed: usize = 0;
        const initial_len = self.slots.items.len;
        var index: usize = 0;
        while (index < initial_len) : (index += 1) {
            const slot = self.slots.items[index];
            const child = slot.child orelse continue;
            if (child.owner_id != owner_id) continue;
            if (child.busy or child.destroying or refusedByParentLoop(child, parent_fixed_loop)) continue;
            self.destroySlot(index);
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
        var index: usize = 0;
        while (index < self.slots.items.len) : (index += 1) {
            const slot = self.slots.items[index];
            const child = slot.child orelse continue;
            if (!child.pending_unload or child.busy or child.destroying or refusedByParentLoop(child, parent_fixed_loop)) continue;
            self.destroySlot(index);
        }
    }

    /// Destroys the child, ends its leases, and retires its id. Refused with `SubAppBusy` while the child is running,
    /// extracting, or being destroyed, and while the child is `fixed_with_parent` and the parent's fixed loop runs
    /// (`parent_fixed_loop`). Errors: `StaleSubAppId`, `SubAppBusy`.
    pub fn remove(self: *Registry, id: SubAppId, parent_fixed_loop: bool) !void {
        const child = self.find(id) orelse return error.StaleSubAppId;
        if (child.busy or child.destroying or refusedByParentLoop(child, parent_fixed_loop)) return error.SubAppBusy;
        self.destroySlot(id.index);
    }

    /// True while any child holds a resource lease. `App.tryShutdown` refuses in that state, so a parent unload never
    /// leaves a child with a copy of a resource that is going away.
    pub fn hasLeases(self: *const Registry) bool {
        return self.live_leases != 0;
    }

    /// True while any child holds a lease on resource type `T`, whichever policy it has. `App.removeResource` refuses to
    /// remove such a type, so the parent never loses the value a child copies.
    pub fn leasesType(self: *const Registry, comptime T: type) bool {
        const type_key = resources_mod.typeId(T);
        for (self.leases.items) |slot| {
            const lease = slot.lease orelse continue;
            if (lease.type_key == type_key and std.mem.eql(u8, lease.type_name, @typeName(T))) return true;
        }
        return false;
    }

    /// Leases the parent's resource `T` to child `child_id` under `policy`, and returns the lease id. `parent` is the
    /// parent's resource registry. The child gets its own copy now, and every `checkLeases`-guarded extract refreshes it.
    /// The child must not already hold a resource `T` of its own. Errors: `StaleSubAppId`, `SubAppBusy` (the child is
    /// running, extracting, being destroyed, or pending unload), `SubAppLeaseAlreadyHeld`, `LeaseResourceConflict` (the
    /// child holds its own `T`), `LeasedResourceMissing` (the parent holds no `T`), `TooManySubAppLeases`, `OutOfMemory`.
    pub fn leaseResource(self: *Registry, parent: *resources_mod.ResourceRegistry, child_id: SubAppId, comptime T: type, policy: SubAppSyncPolicy) !SubAppLeaseId {
        const child = self.find(child_id) orelse return error.StaleSubAppId;
        if (child.busy or child.destroying or child.pending_unload) return error.SubAppBusy;
        const type_key = resources_mod.typeId(T);
        if (self.leaseIndexOf(child_id, type_key, @typeName(T)) != null) return error.SubAppLeaseAlreadyHeld;
        if (child.resources.contains(T)) return error.LeaseResourceConflict;
        const ops = &LeaseAdapter(T).ops;
        const lease: Lease = .{
            .child = child_id,
            .policy = policy,
            .type_key = type_key,
            .type_name = @typeName(T),
            .ops = ops,
        };
        if (self.free_lease_head != no_free_lease) {
            const index = self.free_lease_head;
            const slot = &self.leases.items[index];
            std.debug.assert(slot.lease == null);
            try ops.attach(parent, &child.resources);
            self.free_lease_head = slot.next_free;
            slot.next_free = no_free_lease;
            slot.lease = lease;
            self.live_leases += 1;
            return .{ .index = index, .generation = slot.generation };
        }
        if (self.leases.items.len >= no_free_lease) return error.TooManySubAppLeases;
        const index: u32 = @intCast(self.leases.items.len);
        // Reserve the slot before the copy: a failure after `attach` would otherwise leave a copy with no lease.
        try self.leases.ensureUnusedCapacity(self.allocator, 1);
        try ops.attach(parent, &child.resources);
        self.leases.appendAssumeCapacity(.{
            .generation = 1,
            .lease = lease,
        });
        self.live_leases += 1;
        return .{ .index = index, .generation = 1 };
    }

    /// Ends lease `id` and removes the child's copy. Refused with `SubAppBusy` while the child is running, extracting,
    /// or being destroyed, since the copy is in use. Errors: `StaleSubAppLeaseId`, `SubAppBusy`.
    pub fn releaseLease(self: *Registry, id: SubAppLeaseId) !void {
        const slot = self.leaseSlot(id) orelse return error.StaleSubAppLeaseId;
        const lease = slot.lease.?;
        if (self.find(lease.child)) |child| {
            if (child.busy or child.destroying) return error.SubAppBusy;
            lease.ops.detach(&child.resources);
        }
        self.endLease(id.index);
    }

    /// Checks that every lease of child `child_id` still has both its parent resource and its copy. Run before an extract
    /// or a tick, so a broken lease refuses the call before any state changes. Errors: `LeasedResourceMissing`.
    pub fn checkLeases(self: *Registry, child_id: SubAppId, parent: *const resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void {
        const child = self.find(child_id) orelse return;
        for (self.leases.items) |slot| {
            const lease = slot.lease orelse continue;
            if (lease.child != child_id) continue;
            if (!lease.ops.parent_has(parent) or !lease.ops.child_has(&child.resources)) return error.LeasedResourceMissing;
        }
    }

    /// Refreshes the copy of every lease of child `child_id` from the parent. Run after a successful extract.
    /// Errors: `LeasedResourceMissing` (see `checkLeases`).
    pub fn refreshLeases(self: *Registry, child_id: SubAppId, parent: *const resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void {
        const child = self.find(child_id) orelse return;
        for (self.leases.items) |slot| {
            const lease = slot.lease orelse continue;
            if (lease.child != child_id) continue;
            try lease.ops.refresh(parent, &child.resources);
        }
    }

    /// Publishes the copy of every `handoff` lease of child `child_id` back to the parent. Run after a child tick
    /// completes without error. All or nothing: every lease is checked before the first write. Errors:
    /// `LeasedResourceMissing`, when the child removed its copy during the tick; the parent is then unchanged.
    pub fn publishHandoffs(self: *Registry, child_id: SubAppId, parent: *resources_mod.ResourceRegistry) error{LeasedResourceMissing}!void {
        const child = self.find(child_id) orelse return;
        try self.checkLeases(child_id, parent);
        for (self.leases.items) |slot| {
            const lease = slot.lease orelse continue;
            if (lease.policy != .handoff or lease.child != child_id) continue;
            try lease.ops.publish(parent, &child.resources);
        }
    }

    /// Ends every lease that child `child_id` holds. The child's copies go with the child, so they are not removed here.
    fn dropLeasesOf(self: *Registry, child_id: SubAppId) void {
        for (self.leases.items, 0..) |slot, index| {
            const lease = slot.lease orelse continue;
            if (lease.child == child_id) self.endLease(index);
        }
    }

    /// Marks lease slot `index` as ended, bumps its generation, and pushes it onto the free list.
    fn endLease(self: *Registry, index: usize) void {
        const slot = &self.leases.items[index];
        if (slot.lease == null) return;
        slot.lease = null;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        slot.next_free = self.free_lease_head;
        self.free_lease_head = @intCast(index);
        self.live_leases -= 1;
    }

    /// Returns the live lease slot for `id`, or null when the id is stale or was never issued.
    fn leaseSlot(self: *Registry, id: SubAppLeaseId) ?*LeaseSlot {
        if (id.index >= self.leases.items.len) return null;
        const slot = &self.leases.items[id.index];
        if (slot.generation != id.generation or slot.lease == null) return null;
        return slot;
    }

    /// Index of the lease that child `child_id` holds on the type with `type_key` and `type_name`, or null.
    fn leaseIndexOf(self: *const Registry, child_id: SubAppId, type_key: u64, type_name: []const u8) ?usize {
        for (self.leases.items, 0..) |slot, index| {
            const lease = slot.lease orelse continue;
            if (lease.child == child_id and lease.type_key == type_key and std.mem.eql(u8, lease.type_name, type_name)) {
                return index;
            }
        }
        return null;
    }

    /// Ticks every live `fixed_with_parent` child present at step entry once, in slot order, for one parent fixed step
    /// of `fixed_dt`. Any `fixed_with_parent` child created while this loop runs starts stepping on the next parent
    /// fixed step.
    /// Called by the parent's fixed loop through `FixedLoop.hook`, on the host thread, after that step's
    /// `.fixed_update` systems. `parent` is the parent's resource registry, used by the leases of each child: a child's
    /// handoff copies are published after its completed step, and a broken lease stops the step before it runs.
    /// The first child that fails ends the loop: its error is returned, so the parent's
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
    /// Errors: `SubAppBusy`, `SubAppFailed`, `LeasedResourceMissing`, and the errors of the child's schedules.
    pub fn tickParentSteps(self: *Registry, fixed_dt: f64, parent: *resources_mod.ResourceRegistry) !void {
        const initial_len = self.slots.items.len;
        var index: usize = 0;
        while (index < initial_len) : (index += 1) {
            const slot = self.slots.items[index];
            const child = slot.child orelse continue;
            if (child.run_mode != .fixed_with_parent) continue;
            // A child whose owner unloaded in this loop is not stepped again; it is destroyed when the tick ends.
            if (child.pending_unload or child.destroying) continue;
            const child_id: SubAppId = .{ .index = @intCast(index), .generation = slot.generation };
            try self.checkLeases(child_id, parent);
            try child.tickParentStep(fixed_dt);
            try self.publishHandoffs(child_id, parent);
        }
    }

    /// Binds this registry to the parent's resources for one parent fixed loop. `App` keeps the result on its stack
    /// while the loop runs and passes `FixedLoop.hook` to the scheduler.
    pub fn fixedLoop(self: *Registry, parent: *resources_mod.ResourceRegistry) FixedLoop {
        return .{ .registry = self, .parent = parent };
    }
};

/// One parent fixed loop, bound to the parent's resources so that handoff copies can be published after each child step.
pub const FixedLoop = struct {
    registry: *Registry,
    parent: *resources_mod.ResourceRegistry,

    /// Returns the hook that `Scheduler.stepFrameHooked` and `Scheduler.stepFixedTickWith` run once per parent fixed
    /// step, which calls `Registry.tickParentSteps`. The hook borrows `self`, which must not move while it runs.
    pub fn hook(self: *FixedLoop) scheduler_mod.FixedStepHook {
        return .{ .context = self, .run = run };
    }

    fn run(context: *anyopaque, fixed_dt: f64) anyerror!void {
        const loop: *FixedLoop = @ptrCast(@alignCast(context));
        try loop.registry.tickParentSteps(fixed_dt, loop.parent);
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
