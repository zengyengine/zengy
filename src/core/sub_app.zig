//! Minimal `SubApp`: an isolated child container (world, resources, scheduler, buffers) owned by a
//! parent `App`. Children are addressed by `SubAppId`, run only when the host calls `App.tickSubApp`,
//! and share nothing implicitly. Nesting is not representable: `SubApp` exposes no way to create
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

/// Execution policy of a child. Only host-driven execution exists in 0.4.
pub const SubAppRunMode = enum {
    /// The child runs only when the host calls `App.tickSubApp`; parent frames never tick it.
    manual,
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

/// Configuration for `App.createSubApp`. The child copies `name`.
pub const SubAppOptions = struct {
    name: []const u8,
    run_mode: SubAppRunMode = .manual,
    fixed_dt: f64 = 1.0 / 60.0,
    event_queue_capacity: usize = 1024,
    event_overflow_policy: events_mod.OverflowPolicy = .drop_newest,
    log_capacity: usize = 256,
};

/// Read-only view of the parent that an extractor receives. Components are read through the
/// const accessors of `World`; the parent's resources and command buffers are not exposed.
pub const ParentView = struct {
    world: *const world_mod.World,
};

/// Copies data from the parent into the child. Every write goes to `staging`, which the child
/// applies only after the extractor returns without error. On error the child is left unchanged.
pub const Extractor = *const fn (parent: ParentView, staging: *commands_mod.CommandBuffer) anyerror!void;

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
    /// Plugin owner that created the child; 0 when the app itself did. See `Registry.removeOwnedBy`.
    owner_id: u64 = 0,
    /// Read-only views of parent-owned shared metadata. Released by `destroy`.
    metadata: std.ArrayList(MetadataAttachment) = .empty,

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

    /// Runs one child frame of `frame_dt` seconds, building the schedules and running `.startup`
    /// on the first call. The parent's frame never calls this on its own.
    pub fn tick(self: *SubApp, frame_dt: f64) !void {
        if (self.busy) return error.SubAppBusy;
        if (self.phase == .failed) return error.SubAppFailed;
        self.busy = true;
        defer self.busy = false;

        if (self.phase == .created) {
            self.scheduler.buildAll() catch |err| {
                self.phase = .failed;
                return err;
            };
            var startup = self.makeContext(0.0);
            self.scheduler.runStage(.startup, &startup) catch |err| {
                self.phase = .failed;
                return err;
            };
            self.phase = .ready;
        }
        var ctx = self.makeContext(@floatCast(frame_dt));
        _ = try self.scheduler.stepFrame(frame_dt, &ctx);
    }

    /// Runs the extractor against `parent`, then applies its staged commands to the child world.
    /// The parent is reachable only through the const `ParentView`, and the child only through the staged
    /// `CommandBuffer`. If the extractor returns an error, or `CommandBuffer.apply` fails (schema errors are
    /// caught in its preflight, out-of-memory in its reserve steps), the child world, its event queue and its
    /// tick stay as they were. Errors: `SubAppBusy`, `MissingSubAppExtractor`, the extractor's error,
    /// `error.OutOfMemory`, and the errors of `CommandBuffer.apply`.
    pub fn extract(self: *SubApp, parent: ParentView) !void {
        if (self.busy) return error.SubAppBusy;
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

    /// True while any child is running or extracting. Unload entry points refuse in that state.
    pub fn anyBusy(self: *const Registry) bool {
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.busy) return true;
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
    /// anything when one of those children is running or extracting.
    pub fn removeOwnedBy(self: *Registry, owner_id: u64) !usize {
        if (owner_id == 0) return 0;
        for (self.slots.items) |slot| {
            const child = slot.child orelse continue;
            if (child.owner_id == owner_id and child.busy) return error.SubAppBusy;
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

    /// Destroys the child and retires its id. Refused while the child is running or extracting.
    pub fn remove(self: *Registry, id: SubAppId) !void {
        const child = self.find(id) orelse return error.StaleSubAppId;
        if (child.busy) return error.SubAppBusy;
        child.destroy();
        const slot = &self.slots.items[id.index];
        slot.child = null;
        slot.generation +%= 1;
    }
};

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
