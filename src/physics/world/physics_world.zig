//! Host-facing `PhysicsService` (`engine.physics/1`) managing exclusive backend
//! ownership, validated descriptors, generational handles, multi-collider registries,
//! shape assets, joints, backend extensions, substep-invariant forces, multi-owner
//! contact hooks, capability-checked queries, and the `ZengyPhysicsApi` C consumer ABI.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const capabilities = @import("../capabilities.zig");
const components = @import("../components.zig");
const config_mod = @import("../config.zig");
const validation = @import("../validation.zig");
const events = @import("../collision/events.zig");
const queries = @import("../queries/queries.zig");
const interface = @import("../backend/interface.zig");
const cabi = @import("../backend/cabi.zig");

/// Default owner ID used when callers invoke `initWithBackend`.
pub const DEFAULT_OWNER_ID: u64 = 1;

const PendingForce = struct {
    force: [3]f32,
    torque: [3]f32,
};

const PendingPointForce = struct {
    body_id: u64,
    force: [3]f32,
    point: [3]f32,
};

const RegisteredContactHook = struct {
    id: u64,
    owner_id: u64,
    hook: interface.ContactHook,
};

const JointBodyPair = struct {
    body_a: u64,
    body_b: u64,
};

/// Metadata for a backend-specific extension service registered with `PhysicsService`.
pub const BackendExtension = struct {
    name: []u8,
    owner_id: u64,
    version: u32,
    ptr: *anyopaque,
    size: usize,
    deinit_fn: ?*const fn (*anyopaque) void = null,
};

/// Reason an entity failed physics body creation/sync in the current epoch.
pub const FailureReason = enum {
    waiting_for_collider,
    invalid_hierarchy_or_scale,
    invalid_descriptor,
    backend_failure,
    /// The joint had already broken when one of its bodies was rebuilt, so it is not created again.
    joint_broken,
};

/// Record tracking why an entity or joint failed creation/sync in `epoch`.
pub const FailedEntityRecord = struct {
    epoch: u32,
    reason: FailureReason,
};

/// Events posted on `EventBus` during the current frame, bounded by `PhysicsConfig.max_bus_events`.
pub const BusBudget = struct {
    /// `Time.frame_count` the counters belong to.
    frame: u64 = 0,
    used: usize = 0,
    /// Whether this frame, and the last frame before it with a physics step, ran out of budget.
    exceeded: bool = false,
    was_exceeded: bool = false,

    /// Starts new counters when `frame` is not the current one.
    pub fn beginStep(self: *BusBudget, frame: u64) void {
        if (frame == self.frame) return;
        self.* = .{ .frame = frame, .was_exceeded = self.exceeded };
    }

    /// Reserves `count` events when they all fit in `limit`.
    pub fn take(self: *BusBudget, count: usize, limit: usize) bool {
        if (count > limit -| self.used) return false;
        self.used += count;
        return true;
    }
};

/// Removes `key` from one of the `PhysicsService.pending_*` retry maps. Entity keys are never reused and Zig's hash
/// map neither regrows nor reclaims the tombstone a removal leaves, so churn would end with no free slot and every
/// missed lookup probing the whole table. These maps are empty whenever no backend operation is waiting for a
/// retry, so the tombstones are dropped once the map becomes empty; an empty map has no order that could change.
pub fn forgetPending(map: anytype, key: engine.EntityHandle) void {
    if (map.remove(key) and map.count() == 0) map.clearRetainingCapacity();
}

/// Host-facing physics service (`engine.physics/1`).
pub const PhysicsService = struct {
    allocator: std.mem.Allocator,
    config: config_mod.PhysicsConfig = .{},
    backend: ?interface.BackendInstance = null,
    /// C-ABI attachment point for dynamically loaded backend plugins. Bound to `self` via `bindSlot()`.
    slot: cabi.Slot = .{},
    /// C-ABI consumer API exposed as `engine.physics.c_api/2`. Bound to `self` via `bindCApi()`.
    c_api: cabi.ZengyPhysicsApi = .{},
    step_count: u64 = 0,
    active_step_count: u64 = 0,
    last_dt: f32 = 0,
    /// Authoritative body id -> owning entity map.
    live_bodies: std.AutoHashMapUnmanaged(u64, engine.EntityHandle) = .empty,
    /// Authoritative entity -> body id map (visible immediately within the same stage).
    entity_to_body: std.AutoHashMapUnmanaged(engine.EntityHandle, u64) = .empty,
    /// Per-body-id generation counter incremented whenever a native body id is destroyed.
    body_generations: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Authoritative collider entity -> backend collider id map.
    entity_to_collider: std.AutoHashMapUnmanaged(engine.EntityHandle, u64) = .empty,
    /// Authoritative backend collider id -> collider entity map (rejects duplicate backend ids).
    live_colliders: std.AutoHashMapUnmanaged(u64, engine.EntityHandle) = .empty,
    /// Per-collider-id generation counter incremented whenever a native collider id is destroyed.
    collider_generations: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Collider entity -> owning body id so colliders are reaped when their parent body dies.
    collider_to_body: std.AutoHashMapUnmanaged(engine.EntityHandle, u64) = .empty,
    /// Inverse index: owning body id -> list of attached collider entities for O(k) body destruction.
    body_to_colliders: std.AutoHashMapUnmanaged(u64, std.ArrayList(engine.EntityHandle)) = .empty,
    /// Live shape asset ids created via `createShape`.
    live_shapes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Per-shape-id generation counter incremented when a shape asset is destroyed.
    shape_generations: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Reference counts for live shape assets currently used by bodies or colliders.
    shape_ref_counts: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Body id -> shape asset id for bodies using `initial_collider.shape == .asset`.
    body_shape_assets: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Collider id -> shape asset id for colliders using `.asset` shape.
    collider_shape_assets: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    /// Authoritative joint entity -> backend joint id map.
    entity_to_joint: std.AutoHashMapUnmanaged(engine.EntityHandle, u64) = .empty,
    /// Authoritative backend joint id -> joint entity map.
    live_joints: std.AutoHashMapUnmanaged(u64, engine.EntityHandle) = .empty,
    /// Per-joint-id generation counter incremented whenever a native joint id is destroyed.
    joint_generations: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Backend joint id -> connected backend body ids.
    joint_bodies: std.AutoHashMapUnmanaged(u64, JointBodyPair) = .empty,
    /// Entities whose `createBody` failed in the current epoch, with recoverable reason.
    failed_entities: std.AutoHashMapUnmanaged(engine.EntityHandle, FailedEntityRecord) = .empty,
    /// Entities whose `createJoint` failed in the current epoch.
    failed_joints: std.AutoHashMapUnmanaged(engine.EntityHandle, FailedEntityRecord) = .empty,
    /// Entities whose transactional collider rebuild or update failed and should be retried on subsequent ticks.
    pending_collider_retries: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    /// Entities whose joint update failed and should be retried on subsequent ticks.
    pending_joint_retries: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    /// Entities whose fallible body synchronization operations failed transiently. Bits are owned by
    /// `physics.systems.sync` and cleared on success, body destruction, or backend replacement.
    pending_body_retries: std.AutoHashMapUnmanaged(engine.EntityHandle, u8) = .empty,
    /// Absolute velocity awaiting backend acknowledgement, including collider rebuilds.
    pending_velocity: std.AutoHashMapUnmanaged(engine.EntityHandle, components.Velocity) = .empty,
    /// Last velocity pulled from the solver so gameplay `Velocity` edits can be detected.
    last_solver_velocity: std.AutoHashMapUnmanaged(engine.EntityHandle, components.Velocity) = .empty,
    /// Continuous per-tick forces applied across every substep in `step(dt)`.
    pending_forces: std.AutoHashMapUnmanaged(u64, PendingForce) = .empty,
    /// Continuous per-tick torques applied across every substep in `step(dt)`.
    pending_torques: std.AutoHashMapUnmanaged(u64, [3]f32) = .empty,
    /// Continuous per-tick world-space point forces applied across every substep in `step(dt)`.
    pending_point_forces: std.ArrayList(PendingPointForce) = .empty,
    /// Reusable scratch buffer for joint cleanup during body destruction.
    scratch_joint_ids: std.ArrayList(u64) = .empty,
    /// Reusable dirty sets populated during `physics.sync_in` (avoids per-tick heap churn).
    dirty_bodies: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    dirty_poses: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    dirty_colliders: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    dirty_sleeping: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    dirty_enabled: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    dirty_joints: std.AutoHashMapUnmanaged(engine.EntityHandle, void) = .empty,
    /// Multi-owner contact hooks bridged to the active backend.
    contact_hooks: std.ArrayList(RegisteredContactHook) = .empty,
    next_hook_id: u64 = 1,
    /// Backend extension services registered by the active backend owner.
    extensions: std.ArrayList(BackendExtension) = .empty,
    /// Incremented whenever backend extensions are registered or unregistered.
    extension_epoch: u32 = 0,
    /// Non-destructive per-tick physics event buffer populated by `physics.events`.
    tick_events: std.ArrayList(events.CollisionEvent) = .empty,
    tick_events_overflowed: bool = false,
    dropped_tick_events: usize = 0,
    /// Events never posted on `EventBus` because the frame's budget (`PhysicsConfig.max_bus_events`) was used up, since
    /// the service was created. The records themselves are still in `tickEvents` for the step that produced them.
    dropped_bus_events: u64 = 0,
    bus_budget: BusBudget = .{},
    /// Optional ECS world bound by `official.physics` so C-API setters stay synchronized with ECS state.
    world: ?*engine.World = null,
    /// Bumped whenever the backend changes or detaches; invalidates handles from the previous backend.
    backend_epoch: u32 = 0,
    skipped_static_count: usize = 0,
    skipped_unchanged_dynamic: usize = 0,

    /// Initializes a `PhysicsService` with default `PhysicsConfig` and no active backend.
    pub fn init(allocator: std.mem.Allocator) PhysicsService {
        return .{ .allocator = allocator };
    }

    /// Initializes a `PhysicsService` with the supplied `config` and no active backend.
    pub fn initWithConfig(allocator: std.mem.Allocator, config: config_mod.PhysicsConfig) PhysicsService {
        return .{
            .allocator = allocator,
            .config = config,
        };
    }

    /// Initializes a `PhysicsService` and attaches a validated Zig backend under `DEFAULT_OWNER_ID`.
    pub fn initWithBackend(
        allocator: std.mem.Allocator,
        vtable: *const interface.PhysicsBackendVTable,
        backend_ctx: *anyopaque,
    ) capabilities.PhysicsError!PhysicsService {
        try validateBackendVTable(vtable, backend_ctx);
        var svc = PhysicsService.init(allocator);
        svc.backend = .{
            .owner_id = DEFAULT_OWNER_ID,
            .vtable = vtable,
            .context = backend_ctx,
        };
        svc.slot.owner_id = DEFAULT_OWNER_ID;
        return svc;
    }

    /// Binds an ECS world so `ZengyPhysicsApi` setters (`set_pose`, `set_velocity`) keep ECS state synchronized.
    pub fn bindWorld(self: *PhysicsService, world: *engine.World) void {
        self.world = world;
    }

    /// Binds `slot` host callbacks, `config`, and `c_api` to `self` so dynamic C-ABI
    /// attach/detach notifies `PhysicsService` and plugins receive the host's `PhysicsConfig`.
    pub fn bindSlot(self: *PhysicsService) void {
        self.slot.host_ctx = self;
        self.slot.attach_fn = hostSlotAttach;
        self.slot.detach_fn = hostSlotDetach;
        self.slot.config = cabi.Config.fromPhysicsConfig(self.config);
        self.bindCApi();
    }

    /// Binds the `ZengyPhysicsApi` C consumer struct to `self`.
    pub fn bindCApi(self: *PhysicsService) void {
        self.c_api = .{
            .abi_version = cabi.C_API_ABI_VERSION,
            .struct_size = @sizeOf(cabi.ZengyPhysicsApi),
            .context = self,
            .raycast = cApiRaycast,
            .raycast_all = cApiRaycastAll,
            .shape_cast = cApiShapeCast,
            .overlap_sphere = cApiOverlapSphere,
            .apply_impulse = cApiApplyImpulse,
            .apply_impulse_at_point = cApiApplyImpulseAtPoint,
            .apply_force = cApiApplyForce,
            .apply_force_at_point = cApiApplyForceAtPoint,
            .get_pose = cApiGetPose,
            .set_pose = cApiSetPose,
            .set_velocity = cApiSetVelocity,
            .get_velocity = cApiGetVelocity,
            .is_sleeping = cApiIsSleeping,
            .wake_up = cApiWakeUp,
            .sleep = cApiSleep,
        };
    }

    /// Releases bookkeeping and destroys all bodies, colliders, joints, shapes, and extensions.
    pub fn deinit(self: *PhysicsService) void {
        self.cleanupActiveBackend();
        for (self.extensions.items) |ext| {
            if (ext.deinit_fn) |dfn| dfn(ext.ptr);
            self.allocator.free(ext.name);
        }
        self.extensions.deinit(self.allocator);
        self.live_bodies.deinit(self.allocator);
        self.entity_to_body.deinit(self.allocator);
        self.body_generations.deinit(self.allocator);
        self.entity_to_collider.deinit(self.allocator);
        self.live_colliders.deinit(self.allocator);
        self.collider_generations.deinit(self.allocator);
        self.collider_to_body.deinit(self.allocator);
        var b2c_it = self.body_to_colliders.valueIterator();
        while (b2c_it.next()) |list| list.deinit(self.allocator);
        self.body_to_colliders.deinit(self.allocator);
        self.live_shapes.deinit(self.allocator);
        self.shape_generations.deinit(self.allocator);
        self.shape_ref_counts.deinit(self.allocator);
        self.body_shape_assets.deinit(self.allocator);
        self.collider_shape_assets.deinit(self.allocator);
        self.entity_to_joint.deinit(self.allocator);
        self.live_joints.deinit(self.allocator);
        self.joint_generations.deinit(self.allocator);
        self.joint_bodies.deinit(self.allocator);
        self.failed_entities.deinit(self.allocator);
        self.failed_joints.deinit(self.allocator);
        self.pending_collider_retries.deinit(self.allocator);
        self.pending_joint_retries.deinit(self.allocator);
        self.pending_body_retries.deinit(self.allocator);
        self.pending_velocity.deinit(self.allocator);
        self.last_solver_velocity.deinit(self.allocator);
        self.pending_forces.deinit(self.allocator);
        self.pending_torques.deinit(self.allocator);
        self.pending_point_forces.deinit(self.allocator);
        self.scratch_joint_ids.deinit(self.allocator);
        self.dirty_bodies.deinit(self.allocator);
        self.dirty_poses.deinit(self.allocator);
        self.dirty_colliders.deinit(self.allocator);
        self.dirty_sleeping.deinit(self.allocator);
        self.dirty_enabled.deinit(self.allocator);
        self.dirty_joints.deinit(self.allocator);
        self.contact_hooks.deinit(self.allocator);
        self.tick_events.deinit(self.allocator);
    }

    fn deinitBodies(self: *PhysicsService) void {
        var j_it = self.live_joints.keyIterator();
        while (j_it.next()) |jid| self.destroyBackendJoint(jid.*);
        self.entity_to_joint.clearRetainingCapacity();
        self.live_joints.clearRetainingCapacity();
        self.joint_generations.clearRetainingCapacity();
        self.joint_bodies.clearRetainingCapacity();
        self.failed_joints.clearRetainingCapacity();

        var col_it = self.entity_to_collider.valueIterator();
        while (col_it.next()) |cid| self.destroyBackendCollider(cid.*);
        self.entity_to_collider.clearRetainingCapacity();
        self.live_colliders.clearRetainingCapacity();
        self.collider_to_body.clearRetainingCapacity();
        var b2c_it = self.body_to_colliders.valueIterator();
        while (b2c_it.next()) |list| list.deinit(self.allocator);
        self.body_to_colliders.clearRetainingCapacity();

        var it = self.live_bodies.keyIterator();
        while (it.next()) |id| self.destroyBackendBody(id.*);
        self.live_bodies.clearRetainingCapacity();
        self.entity_to_body.clearRetainingCapacity();

        var sh_it = self.live_shapes.keyIterator();
        while (sh_it.next()) |sid| self.destroyBackendShape(sid.*);
        self.live_shapes.clearRetainingCapacity();
        self.shape_generations.clearRetainingCapacity();
        self.shape_ref_counts.clearRetainingCapacity();
        self.body_shape_assets.clearRetainingCapacity();
        self.collider_shape_assets.clearRetainingCapacity();

        // Safe to clear generation maps because `backend_epoch` is bumped below.
        self.body_generations.clearRetainingCapacity();
        self.collider_generations.clearRetainingCapacity();
        self.failed_entities.clearRetainingCapacity();
        self.pending_collider_retries.clearRetainingCapacity();
        self.pending_joint_retries.clearRetainingCapacity();
        self.pending_body_retries.clearRetainingCapacity();
        self.pending_velocity.clearRetainingCapacity();
        self.last_solver_velocity.clearRetainingCapacity();
        self.pending_forces.clearRetainingCapacity();
        self.pending_torques.clearRetainingCapacity();
        self.pending_point_forces.clearRetainingCapacity();
        self.tick_events.clearRetainingCapacity();
        self.tick_events_overflowed = false;
        self.dropped_tick_events = 0;
        self.backend_epoch +%= 1;
    }

    /// Centralizes teardown for the currently active Zig or C-ABI backend:
    /// clears backend solver hooks (and C-ABI hook slots), destroys all bodies/colliders/joints/shapes,
    /// resets contact hooks and retry/ref-count bookkeeping, unregisters owner extensions, and clears backend references.
    fn cleanupActiveBackend(self: *PhysicsService) void {
        if (self.hasPluginBackend()) {
            if (self.slot.vtable) |vt| {
                if (self.slot.ctx) |ctx| {
                    if (vt.set_hooks) |set_hooks_fn| {
                        const empty_hooks: cabi.Hooks = .{};
                        set_hooks_fn(ctx, &empty_hooks);
                    }
                    cabi.clearHooksForContext(ctx);
                }
            }
        } else if (self.backend) |b| {
            if (b.vtable.set_hooks) |f| {
                f(b.context, .{});
            }
        }

        const owner_id = self.activeOwnerId();
        self.deinitBodies();
        self.contact_hooks.clearRetainingCapacity();
        if (owner_id != 0) {
            _ = self.unregisterExtensionsByOwner(owner_id);
        }

        self.backend = null;
        self.slot.vtable = null;
        self.slot.ctx = null;
        self.slot.owner_id = 0;
    }

    fn destroyBackendBody(self: *PhysicsService, body_id: u64) void {
        if (self.hasPluginBackend()) return cabi.hostDestroyBody(&self.slot, body_id);
        if (self.backend) |b| b.vtable.destroy_body(b.context, body_id);
    }

    fn destroyBackendCollider(self: *PhysicsService, collider_id: u64) void {
        if (self.hasPluginBackend()) return cabi.hostDestroyCollider(&self.slot, collider_id);
        if (self.backend) |b| {
            if (b.vtable.destroy_collider) |f| f(b.context, collider_id);
        }
    }

    fn destroyBackendShape(self: *PhysicsService, shape_id: u64) void {
        if (self.hasPluginBackend()) return cabi.hostDestroyShape(&self.slot, shape_id);
        if (self.backend) |b| {
            if (b.vtable.destroy_shape) |f| f(b.context, shape_id);
        }
    }

    fn destroyBackendJoint(self: *PhysicsService, joint_id: u64) void {
        if (self.hasPluginBackend()) return cabi.hostDestroyJoint(&self.slot, joint_id);
        if (self.backend) |b| {
            if (b.vtable.destroy_joint) |f| f(b.context, joint_id);
        }
    }

    fn hostSlotAttach(raw_self: *anyopaque, owner_id: u64, vt: *const cabi.Backend, ctx: *anyopaque) callconv(.c) i32 {
        const self: *PhysicsService = @ptrCast(@alignCast(raw_self));
        if (owner_id == 0) return cabi.INVALID_OWNER;
        if (!cabi.isCompatible(vt)) return cabi.FAILED;
        if (!cabi.hasRequiredOps(vt, ctx)) return cabi.INCOMPLETE_VTABLE;
        if (self.hasBackend() or self.slot.owner_id != 0) return cabi.ALREADY_ATTACHED;
        self.slot.owner_id = owner_id;
        self.slot.vtable = vt;
        self.slot.ctx = ctx;
        self.syncCompositeHooks();
        return cabi.OK;
    }

    fn hostSlotDetach(raw_self: *anyopaque, owner_id: u64) callconv(.c) i32 {
        const self: *PhysicsService = @ptrCast(@alignCast(raw_self));
        if (owner_id == 0 or self.slot.owner_id != owner_id or !self.hasPluginBackend()) {
            return cabi.INVALID_OWNER;
        }
        self.cleanupActiveBackend();
        return cabi.OK;
    }

    fn validateBackendVTable(vtable: *const interface.PhysicsBackendVTable, backend_ctx: *anyopaque) capabilities.PhysicsError!void {
        // Inseparable lifecycle and velocity operation groups.
        if ((vtable.create_collider != null) != (vtable.destroy_collider != null)) {
            return error.IncompleteBackendVTable;
        }
        if (vtable.update_collider != null and vtable.create_collider == null) {
            return error.IncompleteBackendVTable;
        }
        if ((vtable.create_shape != null) != (vtable.destroy_shape != null)) {
            return error.IncompleteBackendVTable;
        }
        if ((vtable.create_joint != null) != (vtable.destroy_joint != null)) {
            return error.IncompleteBackendVTable;
        }
        if (vtable.update_joint != null and vtable.create_joint == null) {
            return error.IncompleteBackendVTable;
        }
        if ((vtable.set_velocity != null) != (vtable.get_velocity != null)) {
            return error.IncompleteBackendVTable;
        }
        const caps = vtable.capabilities(backend_ctx);
        if ((caps.raycast and vtable.raycast == null) or
            (caps.raycast_all and vtable.raycast_all == null) or
            (caps.shape_cast and vtable.shape_cast == null) or
            (caps.shape_cast_all and vtable.shape_cast_all == null) or
            (caps.overlap and vtable.overlap_sphere == null) or
            (caps.closest_point and vtable.closest_point == null) or
            (caps.intersects and vtable.intersects == null) or
            (caps.shape_assets and (vtable.create_shape == null or vtable.destroy_shape == null)) or
            (caps.joints and (vtable.create_joint == null or vtable.destroy_joint == null or vtable.update_joint == null)) or
            (caps.point_forces and (vtable.apply_force_at_point == null or
                vtable.apply_impulse_at_point == null or
                vtable.apply_torque == null or
                vtable.get_point_velocity == null)) or
            (caps.body_bounds and vtable.get_body_bounds == null) or
            ((caps.collision_events or caps.sensors or caps.sensor_events) and vtable.drain_events == null) or
            ((caps.contact_hooks or caps.contact_modification) and vtable.set_hooks == null) or
            (caps.debug_draw and vtable.debug_draw == null))
        {
            return error.IncompleteBackendVTable;
        }
    }

    /// Exclusively registers a Zig backend under `owner_id`.
    /// Rejects registration if another Zig or C-ABI backend is already active,
    /// or if the backend advertises inconsistent capabilities.
    pub fn registerBackend(
        self: *PhysicsService,
        owner_id: u64,
        vtable: *const interface.PhysicsBackendVTable,
        backend_ctx: *anyopaque,
    ) capabilities.PhysicsError!void {
        if (owner_id == 0) return error.InvalidBackendOwner;
        try validateBackendVTable(vtable, backend_ctx);
        self.bindSlot();
        if (self.hasBackend()) return error.BackendAlreadyRegistered;
        self.backend = .{
            .owner_id = owner_id,
            .vtable = vtable,
            .context = backend_ctx,
        };
        self.slot.owner_id = owner_id;
        self.syncCompositeHooks();
    }

    /// Unregisters the active Zig or C-ABI backend only if `owner_id` matches the registered owner.
    /// Automatically cleans up active hooks, bodies/colliders/joints/shapes, and backend extensions registered under `owner_id`.
    /// Backend lifecycle transitions must occur at a safe scheduler point with no concurrent physics operations in flight.
    pub fn unregisterBackend(self: *PhysicsService, owner_id: u64) capabilities.PhysicsError!void {
        if (owner_id == 0) return error.InvalidBackendOwner;
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.activeOwnerId() != owner_id) return error.InvalidBackendOwner;
        self.cleanupActiveBackend();
    }

    /// Owner-validated atomic backend replacement: validates the new backend before
    /// tearing down the currently active backend.
    /// Backend lifecycle transitions must occur at a safe scheduler point with no concurrent physics operations in flight.
    pub fn replaceBackend(
        self: *PhysicsService,
        expected_owner_id: u64,
        new_owner_id: u64,
        vtable: *const interface.PhysicsBackendVTable,
        backend_ctx: *anyopaque,
    ) capabilities.PhysicsError!void {
        if (new_owner_id == 0) return error.InvalidBackendOwner;
        try validateBackendVTable(vtable, backend_ctx);
        if (self.hasBackend()) {
            if (self.activeOwnerId() != expected_owner_id) return error.InvalidBackendOwner;
            try self.unregisterBackend(expected_owner_id);
        } else if (expected_owner_id != 0) {
            return error.MissingPhysicsBackend;
        }
        try self.registerBackend(new_owner_id, vtable, backend_ctx);
    }

    /// Returns `true` if either a Zig backend or a C-ABI plugin backend is attached.
    pub fn hasBackend(self: *const PhysicsService) bool {
        return self.backend != null or self.hasPluginBackend();
    }

    /// Returns `true` if a C-ABI plugin backend is currently attached to `slot`.
    pub fn hasPluginBackend(self: *const PhysicsService) bool {
        return self.slot.vtable != null and self.slot.ctx != null;
    }

    /// Returns the owner ID of the active backend, or `0` if no backend is attached.
    pub fn activeOwnerId(self: *const PhysicsService) u64 {
        if (self.hasPluginBackend()) return self.slot.owner_id;
        if (self.backend) |b| return b.owner_id;
        return 0;
    }

    /// Returns the `BackendCapabilities` advertised by the active backend, or empty flags if detached.
    pub fn getCapabilities(self: *const PhysicsService) capabilities.BackendCapabilities {
        if (self.hasPluginBackend()) return cabi.hostCapabilities(&self.slot);
        if (self.backend) |b| return b.vtable.capabilities(b.context);
        return .{};
    }

    /// Validates that an active backend is attached and satisfies all `reqs.required` flags.
    pub fn requireCapabilities(
        self: *const PhysicsService,
        reqs: capabilities.PhysicsCapabilityRequirements,
    ) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        try reqs.validate(self.getCapabilities());
    }

    /// Returns `true` if the active backend implements `create_collider` for standalone child colliders.
    pub fn supportsSeparateColliders(self: *const PhysicsService) bool {
        if (self.hasPluginBackend()) {
            const vt = self.slot.vtable orelse return false;
            return vt.create_collider != null;
        }
        if (self.backend) |b| return b.vtable.create_collider != null;
        return false;
    }

    // -----------------------------------------------------------------------------------------
    // Backend Extension Services
    // -----------------------------------------------------------------------------------------

    /// Registers a backend-specific extension service (e.g., `"jolt.vehicle_api"`) under `owner_id`.
    /// Requires `owner_id` to match `activeOwnerId()`.
    pub fn registerExtension(
        self: *PhysicsService,
        owner_id: u64,
        name: []const u8,
        version: u32,
        ptr: *anyopaque,
        size: usize,
        deinit_fn: ?*const fn (*anyopaque) void,
    ) capabilities.PhysicsError!void {
        if (owner_id == 0 or !self.hasBackend() or owner_id != self.activeOwnerId()) {
            return error.InvalidBackendOwner;
        }
        if (name.len == 0) return error.InvalidDescriptor;
        for (self.extensions.items) |ext| {
            if (std.mem.eql(u8, ext.name, name)) return error.ExtensionAlreadyRegistered;
        }
        const dup_name = self.allocator.dupe(u8, name) catch return error.BackendFailed;
        errdefer self.allocator.free(dup_name);
        self.extensions.append(self.allocator, .{
            .name = dup_name,
            .owner_id = owner_id,
            .version = version,
            .ptr = ptr,
            .size = size,
            .deinit_fn = deinit_fn,
        }) catch return error.BackendFailed;
        self.extension_epoch +%= 1;
    }

    /// Unregisters a named backend extension service if `owner_id` matches.
    pub fn unregisterExtension(
        self: *PhysicsService,
        name: []const u8,
        owner_id: u64,
    ) capabilities.PhysicsError!void {
        if (owner_id == 0) return error.InvalidBackendOwner;
        for (self.extensions.items, 0..) |ext, idx| {
            if (std.mem.eql(u8, ext.name, name)) {
                if (ext.owner_id != owner_id) return error.InvalidBackendOwner;
                if (ext.deinit_fn) |dfn| dfn(ext.ptr);
                self.allocator.free(ext.name);
                _ = self.extensions.orderedRemove(idx);
                self.extension_epoch +%= 1;
                return;
            }
        }
        return error.ExtensionNotFound;
    }

    /// Looks up a typed backend extension service by `name` and `version`, verifying `version` and `@sizeOf(T) <= record.size`.
    /// Returns a temporary borrow valid only while the backend remains attached and within the same scheduler/frame lifecycle;
    /// callers must not retain the returned pointer across backend detachment, replacement, or cross-frame boundaries.
    pub fn getExtension(self: *const PhysicsService, comptime T: type, name: []const u8, version: u32) ?*T {
        for (self.extensions.items) |ext| {
            if (std.mem.eql(u8, ext.name, name)) {
                if (ext.version != version or ext.size < @sizeOf(T)) return null;
                return @ptrCast(@alignCast(ext.ptr));
            }
        }
        return null;
    }

    /// Removes all backend extensions owned by `owner_id`, invoking each extension's `deinit_fn` if present.
    pub fn unregisterExtensionsByOwner(self: *PhysicsService, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.extensions.items.len) {
            if (self.extensions.items[i].owner_id == owner_id) {
                const ext = self.extensions.items[i];
                if (ext.deinit_fn) |dfn| dfn(ext.ptr);
                self.allocator.free(ext.name);
                _ = self.extensions.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) self.extension_epoch +%= 1;
        return removed;
    }

    // -----------------------------------------------------------------------------------------
    // Generational Handle Validation
    // -----------------------------------------------------------------------------------------

    /// Validates a generational `PhysicsBodyHandle` against `backend_epoch`, per-id `generation`, and `live_bodies`.
    pub fn validateBodyHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!u64 {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (handle.id == 0 or handle.id == components.PhysicsBodyHandle.failed_id or handle.epoch != self.backend_epoch) {
            return error.InvalidBodyHandle;
        }
        if (!self.live_bodies.contains(handle.id)) return error.InvalidBodyHandle;
        const expected_gen = self.body_generations.get(handle.id) orelse 0;
        if (handle.generation != expected_gen) return error.InvalidBodyHandle;
        return handle.id;
    }

    /// Validates a generational `PhysicsColliderHandle` against `backend_epoch`, per-id `generation`, and `live_colliders`.
    pub fn validateColliderHandle(self: *const PhysicsService, handle: components.PhysicsColliderHandle) capabilities.PhysicsError!u64 {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (handle.id == 0 or handle.epoch != self.backend_epoch) return error.InvalidColliderHandle;
        if (!self.live_colliders.contains(handle.id)) return error.InvalidColliderHandle;
        const expected_gen = self.collider_generations.get(handle.id) orelse 0;
        if (handle.generation != expected_gen) return error.InvalidColliderHandle;
        return handle.id;
    }

    /// Validates a generational `PhysicsShapeHandle` against `backend_epoch`, per-id `generation`, and `live_shapes`.
    pub fn validateShapeHandle(self: *const PhysicsService, handle: components.PhysicsShapeHandle) capabilities.PhysicsError!u64 {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (handle.id == 0 or handle.id == components.PhysicsShapeHandle.failed_id or handle.epoch != self.backend_epoch) {
            return error.InvalidShapeHandle;
        }
        if (!self.live_shapes.contains(handle.id)) return error.InvalidShapeHandle;
        const expected_gen = self.shape_generations.get(handle.id) orelse 0;
        if (handle.generation != expected_gen) return error.InvalidShapeHandle;
        return handle.id;
    }

    /// Validates a generational `PhysicsJointHandle` against `backend_epoch`, per-id `generation`, and `live_joints`.
    pub fn validateJointHandle(self: *const PhysicsService, handle: components.PhysicsJointHandle) capabilities.PhysicsError!u64 {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (handle.id == 0 or handle.id == components.PhysicsJointHandle.failed_id or handle.epoch != self.backend_epoch) {
            return error.InvalidJointHandle;
        }
        if (!self.live_joints.contains(handle.id)) return error.InvalidJointHandle;
        const expected_gen = self.joint_generations.get(handle.id) orelse 0;
        if (handle.generation != expected_gen) return error.InvalidJointHandle;
        return handle.id;
    }

    /// Returns a current-epoch generational handle for `entity`, if one exists.
    pub fn bodyHandleFor(self: *const PhysicsService, entity: engine.EntityHandle) ?components.PhysicsBodyHandle {
        const id = self.entity_to_body.get(entity) orelse return null;
        return .{
            .id = id,
            .generation = self.body_generations.get(id) orelse 0,
            .epoch = self.backend_epoch,
        };
    }

    /// Returns a current-epoch generational collider handle for `entity`, if one exists.
    pub fn colliderHandleFor(self: *const PhysicsService, entity: engine.EntityHandle) ?components.PhysicsColliderHandle {
        const id = self.entity_to_collider.get(entity) orelse return null;
        return .{
            .id = id,
            .generation = self.collider_generations.get(id) orelse 0,
            .epoch = self.backend_epoch,
        };
    }

    /// Returns a current-epoch generational joint handle for `entity`, if one exists.
    pub fn jointHandleFor(self: *const PhysicsService, entity: engine.EntityHandle) ?components.PhysicsJointHandle {
        const id = self.entity_to_joint.get(entity) orelse return null;
        return .{
            .id = id,
            .generation = self.joint_generations.get(id) orelse 0,
            .epoch = self.backend_epoch,
        };
    }

    /// Returns the native backend body ID associated with `entity`, if one exists.
    pub fn bodyIdFor(self: *const PhysicsService, entity: engine.EntityHandle) ?u64 {
        return self.entity_to_body.get(entity);
    }

    /// Returns the native backend collider ID associated with `entity`, if one exists.
    pub fn colliderIdFor(self: *const PhysicsService, entity: engine.EntityHandle) ?u64 {
        return self.entity_to_collider.get(entity);
    }

    /// Returns the native backend joint ID associated with `entity`, if one exists.
    pub fn jointIdFor(self: *const PhysicsService, entity: engine.EntityHandle) ?u64 {
        return self.entity_to_joint.get(entity);
    }

    // -----------------------------------------------------------------------------------------
    // Shape Assets
    // -----------------------------------------------------------------------------------------

    /// Creates a reusable baked/complex shape asset on the active backend.
    pub fn createShape(self: *PhysicsService, desc: interface.ShapeAssetDesc) !components.PhysicsShapeHandle {
        try validation.validateShapeAssetDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.getCapabilities().shape_assets) return error.UnsupportedPhysicsCapability;

        const id = if (self.hasPluginBackend())
            try cabi.hostCreateShape(&self.slot, desc)
        else if (self.backend) |b| blk: {
            const f = b.vtable.create_shape orelse return error.UnsupportedPhysicsCapability;
            break :blk try f(b.context, desc);
        } else return error.MissingPhysicsBackend;

        if (id == 0 or id == components.PhysicsShapeHandle.failed_id or self.live_shapes.contains(id)) {
            if (id != 0 and id != components.PhysicsShapeHandle.failed_id and !self.live_shapes.contains(id)) {
                self.destroyBackendShape(id);
            }
            return error.BackendFailed;
        }
        errdefer self.destroyBackendShape(id);

        try self.live_shapes.put(self.allocator, id, {});
        errdefer _ = self.live_shapes.remove(id);
        const gen = self.shape_generations.get(id) orelse 0;
        try self.shape_generations.put(self.allocator, id, gen);
        return .{ .id = id, .generation = gen, .epoch = self.backend_epoch };
    }

    /// Destroys a shape asset created via `createShape` and bumps its handle generation.
    /// Returns `error.ShapeInUse` if any live body or collider still references the shape.
    pub fn destroyShape(self: *PhysicsService, handle: components.PhysicsShapeHandle) capabilities.PhysicsError!void {
        const id = try self.validateShapeHandle(handle);
        if ((self.shape_ref_counts.get(id) orelse 0) > 0) return error.ShapeInUse;
        _ = self.live_shapes.remove(id);
        _ = self.shape_ref_counts.remove(id);
        const next_gen = (self.shape_generations.get(id) orelse 0) +% 1;
        self.shape_generations.put(self.allocator, id, next_gen) catch {};
        self.destroyBackendShape(id);
    }

    // -----------------------------------------------------------------------------------------
    // Bodies & Colliders
    // -----------------------------------------------------------------------------------------

    fn validateShapeIfAsset(self: *const PhysicsService, shape: components.ColliderShape) capabilities.PhysicsError!void {
        switch (shape) {
            .asset => |h| _ = try self.validateShapeHandle(h),
            else => {},
        }
    }

    fn retainShapeAsset(self: *PhysicsService, shape_id: u64) capabilities.PhysicsError!void {
        const entry = self.shape_ref_counts.getOrPut(self.allocator, shape_id) catch return error.BackendFailed;
        entry.value_ptr.* = if (entry.found_existing) entry.value_ptr.* + 1 else 1;
    }

    fn releaseShapeAsset(self: *PhysicsService, shape_id: u64) void {
        if (self.shape_ref_counts.getPtr(shape_id)) |cnt| {
            if (cnt.* > 1) {
                cnt.* -= 1;
            } else {
                _ = self.shape_ref_counts.remove(shape_id);
            }
        }
    }

    /// Validates `desc`, rejects duplicate entities and duplicate backend ids, and creates a rigid body.
    pub fn createBody(self: *PhysicsService, desc: interface.BodyDesc) !components.PhysicsBodyHandle {
        try validation.validateBodyDesc(desc);
        if (desc.initial_collider) |ic| try self.validateShapeIfAsset(ic.shape);
        if (self.entity_to_body.contains(desc.entity)) return error.BodyAlreadyExists;

        try self.live_bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.entity_to_body.ensureUnusedCapacity(self.allocator, 1);
        try self.body_generations.ensureUnusedCapacity(self.allocator, 1);
        if (desc.initial_collider) |ic| {
            switch (ic.shape) {
                .asset => {
                    self.shape_ref_counts.ensureUnusedCapacity(self.allocator, 1) catch return error.BackendFailed;
                    try self.body_shape_assets.ensureUnusedCapacity(self.allocator, 1);
                },
                else => {},
            }
        }

        const id = try self.createBackendBody(desc);
        if (id == 0 or id == components.PhysicsBodyHandle.failed_id or self.live_bodies.contains(id)) {
            if (id != 0 and id != components.PhysicsBodyHandle.failed_id and !self.live_bodies.contains(id)) {
                self.destroyBackendBody(id);
            }
            return error.BackendFailed;
        }
        errdefer self.destroyBackendBody(id);

        self.live_bodies.putAssumeCapacity(id, desc.entity);
        self.entity_to_body.putAssumeCapacity(desc.entity, id);
        const gen = self.body_generations.get(id) orelse 0;
        self.body_generations.putAssumeCapacity(id, gen);

        if (desc.initial_collider) |ic| {
            switch (ic.shape) {
                .asset => |h| {
                    try self.retainShapeAsset(h.id);
                    self.body_shape_assets.putAssumeCapacity(id, h.id);
                },
                else => {},
            }
        }
        return .{ .id = id, .generation = gen, .epoch = self.backend_epoch };
    }

    fn createBackendBody(self: *PhysicsService, desc: interface.BodyDesc) !u64 {
        if (self.hasPluginBackend()) return cabi.hostCreateBody(&self.slot, desc);
        if (self.backend) |b| return b.vtable.create_body(b.context, desc);
        return error.MissingPhysicsBackend;
    }

    /// Transactional body replacement: creates the new backend body BEFORE destroying `old_body_id`,
    /// preserving the original body if backend creation fails.
    ///
    /// Forces, torques and point forces queued for this tick move to the new body. Joints of the old body are destroyed:
    /// `physicsSyncInSystem` creates them again on the new body in the same tick, except those that had already broken,
    /// which stay recorded in `failed_joints` until their `Joint` changes. The caller reapplies velocity, sleep and
    /// enabled state.
    pub fn replaceBodyInternal(self: *PhysicsService, old_body_id: u64, desc: interface.BodyDesc) !components.PhysicsBodyHandle {
        try validation.validateBodyDesc(desc);
        try self.failed_joints.ensureUnusedCapacity(self.allocator, self.joint_bodies.count());
        try self.pending_forces.ensureUnusedCapacity(self.allocator, 1);
        try self.pending_torques.ensureUnusedCapacity(self.allocator, 1);
        if (desc.initial_collider) |ic| try self.validateShapeIfAsset(ic.shape);
        if (!self.live_bodies.contains(old_body_id)) return error.InvalidBodyHandle;

        try self.live_bodies.ensureUnusedCapacity(self.allocator, 1);
        try self.body_generations.ensureUnusedCapacity(self.allocator, 1);
        try self.entity_to_body.ensureUnusedCapacity(self.allocator, 1);
        if (desc.initial_collider) |ic| {
            switch (ic.shape) {
                .asset => {
                    self.shape_ref_counts.ensureUnusedCapacity(self.allocator, 1) catch return error.BackendFailed;
                    try self.body_shape_assets.ensureUnusedCapacity(self.allocator, 1);
                },
                else => {},
            }
        }

        const new_id = try self.createBackendBody(desc);
        if (new_id == 0 or new_id == components.PhysicsBodyHandle.failed_id or self.live_bodies.contains(new_id)) {
            if (new_id != 0 and new_id != components.PhysicsBodyHandle.failed_id and !self.live_bodies.contains(new_id)) {
                self.destroyBackendBody(new_id);
            }
            return error.BackendFailed;
        }
        errdefer self.destroyBackendBody(new_id);

        self.live_bodies.putAssumeCapacity(new_id, desc.entity);
        const gen = self.body_generations.get(new_id) orelse 0;
        self.body_generations.putAssumeCapacity(new_id, gen);

        if (desc.initial_collider) |ic| {
            switch (ic.shape) {
                .asset => |h| {
                    try self.retainShapeAsset(h.id);
                    self.body_shape_assets.putAssumeCapacity(new_id, h.id);
                },
                else => {},
            }
        }

        // New body is fully created and registered; now retire the old body safely.
        if (self.pending_forces.fetchRemove(old_body_id)) |kv| self.pending_forces.putAssumeCapacity(new_id, kv.value);
        if (self.pending_torques.fetchRemove(old_body_id)) |kv| self.pending_torques.putAssumeCapacity(new_id, kv.value);
        for (self.pending_point_forces.items) |*pf| {
            if (pf.body_id == old_body_id) pf.body_id = new_id;
        }
        self.retireBrokenJointsOf(old_body_id);
        self.destroyBodyInternal(old_body_id);
        self.entity_to_body.putAssumeCapacity(desc.entity, new_id);

        return .{ .id = new_id, .generation = gen, .epoch = self.backend_epoch };
    }

    /// Destroys the broken joints of `body_id` and records them in `failed_joints`, which must have room for them.
    fn retireBrokenJointsOf(self: *PhysicsService, body_id: u64) void {
        var it = self.joint_bodies.iterator();
        while (it.next()) |entry| {
            if (entry.value_ptr.body_a != body_id and entry.value_ptr.body_b != body_id) continue;
            const joint_id = entry.key_ptr.*;
            if (!((self.isJointBrokenInternal(joint_id) catch null) orelse false)) continue;
            const entity = self.live_joints.get(joint_id) orelse continue;
            // Removing the current entry does not move the others, so the iteration stays valid.
            self.destroyJointForEntity(entity);
            self.failed_joints.putAssumeCapacity(entity, .{ .epoch = self.backend_epoch, .reason = .joint_broken });
        }
    }

    /// O(k) internal body + child-collider + attached-joint cleanup.
    pub fn destroyBodyInternal(self: *PhysicsService, body_id: u64) void {
        _ = self.pending_forces.remove(body_id);
        _ = self.pending_torques.remove(body_id);
        var pf_i: usize = 0;
        while (pf_i < self.pending_point_forces.items.len) {
            if (self.pending_point_forces.items[pf_i].body_id == body_id) {
                _ = self.pending_point_forces.swapRemove(pf_i);
            } else {
                pf_i += 1;
            }
        }

        // Destroy any joints referencing this body before destroying the body itself.
        self.scratch_joint_ids.clearRetainingCapacity();
        var jbit = self.joint_bodies.iterator();
        while (jbit.next()) |entry| {
            if (entry.value_ptr.body_a == body_id or entry.value_ptr.body_b == body_id) {
                self.scratch_joint_ids.append(self.allocator, entry.key_ptr.*) catch {
                    if (self.live_joints.get(entry.key_ptr.*)) |entity| self.destroyJointForEntity(entity);
                    jbit = self.joint_bodies.iterator();
                    self.scratch_joint_ids.clearRetainingCapacity();
                };
            }
        }
        for (self.scratch_joint_ids.items) |jid| {
            if (self.live_joints.get(jid)) |je| {
                self.destroyJointForEntity(je);
            }
        }

        if (self.live_bodies.fetchRemove(body_id)) |kv| {
            const entity = kv.value;
            forgetPending(&self.pending_velocity, entity);
            _ = self.last_solver_velocity.remove(entity);
            _ = self.entity_to_body.remove(entity);
            forgetPending(&self.pending_collider_retries, entity);
            forgetPending(&self.pending_body_retries, entity);

            if (self.body_shape_assets.fetchRemove(body_id)) |skv| {
                self.releaseShapeAsset(skv.value);
            }

            const next_gen = (self.body_generations.get(body_id) orelse 0) +% 1;
            self.body_generations.put(self.allocator, body_id, next_gen) catch {};

            if (self.body_to_colliders.fetchRemove(body_id)) |bkv| {
                var list = bkv.value;
                for (list.items) |col_ent| {
                    _ = self.collider_to_body.remove(col_ent);
                    if (self.entity_to_collider.fetchRemove(col_ent)) |ckv| {
                        const cid = ckv.value;
                        _ = self.live_colliders.remove(cid);
                        if (self.collider_shape_assets.fetchRemove(cid)) |cskv| {
                            self.releaseShapeAsset(cskv.value);
                        }
                        const c_gen = (self.collider_generations.get(cid) orelse 0) +% 1;
                        self.collider_generations.put(self.allocator, cid, c_gen) catch {};
                        self.destroyBackendCollider(cid);
                    }
                }
                list.deinit(self.allocator);
            }
            self.destroyBackendBody(body_id);
        }
    }

    /// Generational body destruction.
    pub fn destroyBodyHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        self.destroyBodyInternal(id);
    }

    /// Creates a separate collider attached to `body_handle` and records it under `entity`.
    pub fn createCollider(
        self: *PhysicsService,
        entity: engine.EntityHandle,
        body_handle: components.PhysicsBodyHandle,
        desc: interface.ColliderDesc,
    ) !components.PhysicsColliderHandle {
        try validation.validateColliderDesc(desc);
        try self.validateShapeIfAsset(desc.shape);
        const body_id = try self.validateBodyHandle(body_handle);
        if (self.entity_to_collider.contains(entity)) return error.ColliderAlreadyExists;

        try self.live_colliders.ensureUnusedCapacity(self.allocator, 1);
        try self.entity_to_collider.ensureUnusedCapacity(self.allocator, 1);
        try self.collider_to_body.ensureUnusedCapacity(self.allocator, 1);
        try self.body_to_colliders.ensureUnusedCapacity(self.allocator, 1);
        try self.collider_generations.ensureUnusedCapacity(self.allocator, 1);
        switch (desc.shape) {
            .asset => {
                self.shape_ref_counts.ensureUnusedCapacity(self.allocator, 1) catch return error.BackendFailed;
                try self.collider_shape_assets.ensureUnusedCapacity(self.allocator, 1);
            },
            else => {},
        }

        var desc_with_entity = desc;
        if (!desc_with_entity.entity.isValid()) desc_with_entity.entity = entity;

        const cid = if (self.hasPluginBackend())
            try cabi.hostCreateCollider(&self.slot, body_id, desc_with_entity)
        else if (self.backend) |b| blk: {
            const f = b.vtable.create_collider orelse return error.UnsupportedPhysicsCapability;
            break :blk try f(b.context, body_id, desc_with_entity);
        } else return error.MissingPhysicsBackend;

        if (cid == 0 or self.live_colliders.contains(cid)) {
            if (cid != 0 and !self.live_colliders.contains(cid)) self.destroyBackendCollider(cid);
            return error.BackendFailed;
        }
        errdefer self.destroyBackendCollider(cid);

        const b2c_entry = self.body_to_colliders.getOrPutAssumeCapacity(body_id);
        if (!b2c_entry.found_existing) {
            b2c_entry.value_ptr.* = .empty;
        }
        try b2c_entry.value_ptr.append(self.allocator, entity);

        self.live_colliders.putAssumeCapacity(cid, entity);
        self.entity_to_collider.putAssumeCapacity(entity, cid);
        self.collider_to_body.putAssumeCapacity(entity, body_id);

        const gen = self.collider_generations.get(cid) orelse 0;
        self.collider_generations.putAssumeCapacity(cid, gen);

        switch (desc.shape) {
            .asset => |h| {
                try self.retainShapeAsset(h.id);
                self.collider_shape_assets.putAssumeCapacity(cid, h.id);
            },
            else => {},
        }
        return .{ .id = cid, .generation = gen, .epoch = self.backend_epoch };
    }

    /// Destroys the separate collider attached to `entity`, bumping its generation.
    pub fn destroyColliderForEntity(self: *PhysicsService, entity: engine.EntityHandle) void {
        forgetPending(&self.pending_collider_retries, entity);
        if (self.collider_to_body.fetchRemove(entity)) |bkv| {
            const bid = bkv.value;
            if (self.body_to_colliders.getPtr(bid)) |list| {
                for (list.items, 0..) |ce, i| {
                    if (std.meta.eql(ce, entity)) {
                        _ = list.swapRemove(i);
                        break;
                    }
                }
                if (list.items.len == 0) {
                    var removed = self.body_to_colliders.fetchRemove(bid).?;
                    removed.value.deinit(self.allocator);
                }
            }
        }
        if (self.entity_to_collider.fetchRemove(entity)) |kv| {
            const cid = kv.value;
            _ = self.live_colliders.remove(cid);
            if (self.collider_shape_assets.fetchRemove(cid)) |skv| {
                self.releaseShapeAsset(skv.value);
            }
            const next_gen = (self.collider_generations.get(cid) orelse 0) +% 1;
            self.collider_generations.put(self.allocator, cid, next_gen) catch {};
            self.destroyBackendCollider(cid);
        }
    }

    // -----------------------------------------------------------------------------------------
    // Joints
    // -----------------------------------------------------------------------------------------

    /// Creates a constraint joint connecting `joint.body_a` and `joint.body_b`, tracked under `entity`.
    pub fn createJoint(
        self: *PhysicsService,
        entity: engine.EntityHandle,
        joint: components.Joint,
    ) !components.PhysicsJointHandle {
        try validation.validateJoint(joint);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.getCapabilities().joints) return error.UnsupportedPhysicsCapability;
        if (self.entity_to_joint.contains(entity)) return error.JointAlreadyExists;

        const body_a_id = self.entity_to_body.get(joint.body_a) orelse return error.InvalidBodyHandle;
        const body_b_id = self.entity_to_body.get(joint.body_b) orelse return error.InvalidBodyHandle;

        const jid = if (self.hasPluginBackend())
            try cabi.hostCreateJoint(&self.slot, body_a_id, body_b_id, joint)
        else if (self.backend) |b| blk: {
            const f = b.vtable.create_joint orelse return error.UnsupportedPhysicsCapability;
            break :blk try f(b.context, body_a_id, body_b_id, joint);
        } else return error.MissingPhysicsBackend;

        if (jid == 0 or jid == components.PhysicsJointHandle.failed_id or self.live_joints.contains(jid)) {
            if (jid != 0 and jid != components.PhysicsJointHandle.failed_id and !self.live_joints.contains(jid)) {
                self.destroyBackendJoint(jid);
            }
            return error.BackendFailed;
        }
        errdefer self.destroyBackendJoint(jid);

        try self.live_joints.put(self.allocator, jid, entity);
        errdefer _ = self.live_joints.remove(jid);
        try self.entity_to_joint.put(self.allocator, entity, jid);
        errdefer _ = self.entity_to_joint.remove(entity);
        try self.joint_bodies.put(self.allocator, jid, .{ .body_a = body_a_id, .body_b = body_b_id });
        errdefer _ = self.joint_bodies.remove(jid);

        const gen = self.joint_generations.get(jid) orelse 0;
        try self.joint_generations.put(self.allocator, jid, gen);
        return .{ .id = jid, .generation = gen, .epoch = self.backend_epoch };
    }

    /// Destroys a joint by its generational handle.
    pub fn destroyJoint(self: *PhysicsService, handle: components.PhysicsJointHandle) capabilities.PhysicsError!void {
        const jid = try self.validateJointHandle(handle);
        if (self.live_joints.get(jid)) |entity| {
            self.destroyJointForEntity(entity);
        }
    }

    /// Destroys the joint associated with `entity`, bumping its handle generation.
    pub fn destroyJointForEntity(self: *PhysicsService, entity: engine.EntityHandle) void {
        _ = self.failed_joints.remove(entity);
        forgetPending(&self.pending_joint_retries, entity);
        if (self.entity_to_joint.fetchRemove(entity)) |kv| {
            const jid = kv.value;
            _ = self.live_joints.remove(jid);
            _ = self.joint_bodies.remove(jid);
            const next_gen = (self.joint_generations.get(jid) orelse 0) +% 1;
            self.joint_generations.put(self.allocator, jid, next_gen) catch {};
            self.destroyBackendJoint(jid);
        }
    }

    /// Transactionally replaces `old_joint_id` when its connected body endpoints changed.
    fn replaceJointInternal(
        self: *PhysicsService,
        old_joint_id: u64,
        entity: engine.EntityHandle,
        joint: components.Joint,
        body_a_id: u64,
        body_b_id: u64,
    ) capabilities.PhysicsError!void {
        const new_jid = if (self.hasPluginBackend())
            try cabi.hostCreateJoint(&self.slot, body_a_id, body_b_id, joint)
        else if (self.backend) |b| blk: {
            const f = b.vtable.create_joint orelse return error.UnsupportedPhysicsCapability;
            break :blk f(b.context, body_a_id, body_b_id, joint) catch return error.BackendFailed;
        } else return error.MissingPhysicsBackend;

        if (new_jid == 0 or new_jid == components.PhysicsJointHandle.failed_id or self.live_joints.contains(new_jid)) {
            if (new_jid != 0 and new_jid != components.PhysicsJointHandle.failed_id and !self.live_joints.contains(new_jid)) {
                self.destroyBackendJoint(new_jid);
            }
            return error.BackendFailed;
        }
        errdefer self.destroyBackendJoint(new_jid);

        self.live_joints.put(self.allocator, new_jid, entity) catch return error.BackendFailed;
        errdefer _ = self.live_joints.remove(new_jid);
        self.joint_bodies.put(self.allocator, new_jid, .{ .body_a = body_a_id, .body_b = body_b_id }) catch return error.BackendFailed;
        errdefer _ = self.joint_bodies.remove(new_jid);
        const gen = self.joint_generations.get(new_jid) orelse 0;
        self.joint_generations.put(self.allocator, new_jid, gen) catch return error.BackendFailed;

        // Retire old joint only after the replacement is fully registered.
        _ = self.live_joints.remove(old_joint_id);
        _ = self.joint_bodies.remove(old_joint_id);
        const old_next_gen = (self.joint_generations.get(old_joint_id) orelse 0) +% 1;
        self.joint_generations.put(self.allocator, old_joint_id, old_next_gen) catch {};
        self.destroyBackendJoint(old_joint_id);

        self.entity_to_joint.put(self.allocator, entity, new_jid) catch return error.BackendFailed;
    }

    /// Updates parameters of an existing joint, or rebuilds it transactionally if `body_a` or `body_b` changed.
    pub fn updateJointInternal(self: *PhysicsService, joint_id: u64, joint: components.Joint) capabilities.PhysicsError!void {
        try validation.validateJoint(joint);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const entity = self.live_joints.get(joint_id) orelse return error.InvalidJointHandle;
        const pair = self.joint_bodies.get(joint_id) orelse return error.InvalidJointHandle;
        const new_body_a_id = self.entity_to_body.get(joint.body_a) orelse return error.InvalidBodyHandle;
        const new_body_b_id = self.entity_to_body.get(joint.body_b) orelse return error.InvalidBodyHandle;

        if (pair.body_a != new_body_a_id or pair.body_b != new_body_b_id) {
            return self.replaceJointInternal(joint_id, entity, joint, new_body_a_id, new_body_b_id);
        }

        if (self.hasPluginBackend()) {
            return cabi.hostUpdateJoint(&self.slot, joint_id, pair.body_a, pair.body_b, joint);
        }
        if (self.backend) |b| {
            const f = b.vtable.update_joint orelse return error.UnsupportedPhysicsCapability;
            f(b.context, joint_id, joint) catch |err| return switch (err) {
                error.UnsupportedPhysicsCapability => error.UnsupportedPhysicsCapability,
                error.InvalidJointHandle => error.InvalidJointHandle,
                error.InvalidBodyHandle => error.InvalidBodyHandle,
                error.InvalidDescriptor => error.InvalidDescriptor,
                else => error.BackendFailed,
            };
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Updates parameters of an existing joint via its generational handle, returning the current
    /// (possibly replaced) joint handle.
    pub fn updateJoint(self: *PhysicsService, handle: components.PhysicsJointHandle, joint: components.Joint) capabilities.PhysicsError!components.PhysicsJointHandle {
        const jid = try self.validateJointHandle(handle);
        const entity = self.live_joints.get(jid) orelse return error.InvalidJointHandle;
        try self.updateJointInternal(jid, joint);
        const current_jid = self.entity_to_joint.get(entity) orelse jid;
        return .{
            .id = current_jid,
            .generation = self.joint_generations.get(current_jid) orelse 0,
            .epoch = self.backend_epoch,
        };
    }

    /// Queries whether a breakable joint has broken.
    pub fn isJointBrokenInternal(self: *const PhysicsService, joint_id: u64) capabilities.PhysicsError!?bool {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostIsJointBroken(&self.slot, joint_id);
        if (self.backend) |b| {
            const f = b.vtable.is_joint_broken orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, joint_id);
        }
        return error.MissingPhysicsBackend;
    }

    /// Queries whether a breakable joint has broken via its generational handle.
    pub fn isJointBroken(self: *const PhysicsService, handle: components.PhysicsJointHandle) capabilities.PhysicsError!bool {
        const jid = try self.validateJointHandle(handle);
        return (try self.isJointBrokenInternal(jid)) orelse false;
    }

    // -----------------------------------------------------------------------------------------
    // Body / Collider Updates & Dynamics
    // -----------------------------------------------------------------------------------------

    /// Validates `update` and updates properties of native `body_id` on the active backend.
    pub fn updateBodyInternal(self: *PhysicsService, body_id: u64, update: interface.BodyUpdate) capabilities.PhysicsError!void {
        try validation.validateBodyUpdate(update);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostUpdateBody(&self.slot, body_id, update);
        if (self.backend) |b| {
            if (b.vtable.update_body_checked) |checked| return checked(b.context, body_id, update);
            const f = b.vtable.update_body orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, update);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and updates the body via `updateBodyInternal`.
    pub fn updateBodyHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, update: interface.BodyUpdate) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.updateBodyInternal(id, update);
    }

    /// Validates `update`, updates native `collider_id`, and adjusts shape-asset ref counts if the shape changed.
    pub fn updateColliderInternal(self: *PhysicsService, collider_id: u64, update: interface.ColliderUpdate) capabilities.PhysicsError!void {
        try validation.validateColliderUpdate(update);
        if (update.shape) |s| try self.validateShapeIfAsset(s);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (update.shape) |new_shape| {
            switch (new_shape) {
                .asset => {
                    self.shape_ref_counts.ensureUnusedCapacity(self.allocator, 1) catch return error.BackendFailed;
                    self.collider_shape_assets.ensureUnusedCapacity(self.allocator, 1) catch return error.BackendFailed;
                },
                else => {},
            }
        }
        if (self.hasPluginBackend()) {
            try cabi.hostUpdateCollider(&self.slot, collider_id, update);
        } else if (self.backend) |b| {
            const f = b.vtable.update_collider orelse return error.UnsupportedPhysicsCapability;
            f(b.context, collider_id, update) catch |err| return switch (err) {
                error.UnsupportedPhysicsCapability => error.UnsupportedPhysicsCapability,
                error.InvalidColliderHandle => error.InvalidColliderHandle,
                error.InvalidShapeHandle => error.InvalidShapeHandle,
                error.InvalidDescriptor => error.InvalidDescriptor,
                else => error.BackendFailed,
            };
        } else {
            return error.MissingPhysicsBackend;
        }

        if (update.shape) |new_shape| {
            if (self.collider_shape_assets.fetchRemove(collider_id)) |old_kv| {
                self.releaseShapeAsset(old_kv.value);
            }
            switch (new_shape) {
                .asset => |h| {
                    try self.retainShapeAsset(h.id);
                    self.collider_shape_assets.putAssumeCapacity(collider_id, h.id);
                },
                else => {},
            }
        }
    }

    /// Validates generational `handle` and updates the collider via `updateColliderInternal`.
    pub fn updateColliderHandle(self: *PhysicsService, handle: components.PhysicsColliderHandle, update: interface.ColliderUpdate) capabilities.PhysicsError!void {
        const id = try self.validateColliderHandle(handle);
        try self.updateColliderInternal(id, update);
    }

    /// Validates `pose` (finite position and unit quaternion) and sets the world-space pose of native `body_id`.
    pub fn setBodyPoseInternal(self: *PhysicsService, body_id: u64, pose: interface.BodyPose) capabilities.PhysicsError!void {
        try validation.validatePose(pose);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) {
            cabi.hostSetPose(&self.slot, body_id, pose);
            return;
        }
        if (self.backend) |b| {
            if (b.vtable.set_pose_checked) |checked| return checked(b.context, body_id, pose);
            b.vtable.set_pose(b.context, body_id, pose);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates `pose` and `dt`, then sets the kinematic target of `body_id` (falling back to `set_pose` if omitted).
    pub fn setKinematicTargetInternal(self: *PhysicsService, body_id: u64, pose: interface.BodyPose, dt: f32) capabilities.PhysicsError!void {
        try validation.validatePose(pose);
        try validation.validateDt(dt);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) {
            cabi.hostSetKinematicTarget(&self.slot, body_id, pose, dt);
            return;
        }
        if (self.backend) |b| {
            if (b.vtable.set_kinematic_target_checked) |checked| return checked(b.context, body_id, pose, dt);
            if (b.vtable.set_kinematic_target) |f| {
                f(b.context, body_id, pose, dt);
            } else {
                if (b.vtable.set_pose_checked) |checked| return checked(b.context, body_id, pose);
                b.vtable.set_pose(b.context, body_id, pose);
            }
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and sets the body's world-space pose via `setBodyPoseInternal`.
    pub fn setPoseHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, pose: interface.BodyPose) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.setBodyPoseInternal(id, pose);
    }

    /// Queries the world-space `BodyPose` of native `body_id` from the active backend.
    pub fn getBodyPoseInternal(self: *const PhysicsService, body_id: u64) ?interface.BodyPose {
        if (self.hasPluginBackend()) return cabi.hostGetPose(&self.slot, body_id);
        if (self.backend) |b| return b.vtable.get_pose(b.context, body_id);
        return null;
    }

    /// Validates generational `handle` and returns the body's world-space `BodyPose`.
    pub fn getPoseHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!?interface.BodyPose {
        const id = try self.validateBodyHandle(handle);
        return self.getBodyPoseInternal(id);
    }

    /// Validates `vel` and sets the linear and angular velocity of native `body_id`.
    pub fn setBodyVelocityInternal(self: *PhysicsService, body_id: u64, vel: components.Velocity) capabilities.PhysicsError!void {
        try validation.validateVelocity(vel);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostSetVelocity(&self.slot, body_id, vel);
        if (self.backend) |b| {
            if (b.vtable.set_velocity_checked) |checked| return checked(b.context, body_id, vel);
            const f = b.vtable.set_velocity orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, vel);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and sets the body's velocity via `setBodyVelocityInternal`.
    pub fn setVelocityHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, vel: components.Velocity) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.setBodyVelocityInternal(id, vel);
    }

    /// Atomically sets velocity on the backend, updates `last_solver_velocity`, and syncs `Velocity` in `world`.
    pub fn setEntityVelocity(self: *PhysicsService, world: *engine.World, entity: engine.EntityHandle, vel: components.Velocity) !void {
        try validation.validateVelocity(vel);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.setBodyVelocityInternal(body_id, vel);
        try self.last_solver_velocity.put(self.allocator, entity, vel);
        try world.set(entity, components.Velocity, vel);
    }

    /// Queries the linear and angular `Velocity` of native `body_id` from the active backend.
    pub fn getBodyVelocityInternal(self: *const PhysicsService, body_id: u64) ?components.Velocity {
        if (self.hasPluginBackend()) return cabi.hostGetVelocity(&self.slot, body_id);
        if (self.backend) |b| {
            if (b.vtable.get_velocity) |f| return f(b.context, body_id);
        }
        return null;
    }

    /// Validates generational `handle` and returns the body's current `Velocity`.
    pub fn getVelocityHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!?components.Velocity {
        const id = try self.validateBodyHandle(handle);
        return self.getBodyVelocityInternal(id);
    }

    fn dispatchBackendForce(self: *PhysicsService, body_id: u64, force: [3]f32, torque: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostApplyForce(&self.slot, body_id, force, torque);
        if (self.backend) |b| {
            const f = b.vtable.apply_force orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, force, torque);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Queues a continuous force/torque for the current tick so it acts across all substeps.
    pub fn applyForceInternal(self: *PhysicsService, body_id: u64, force: [3]f32, torque: [3]f32) capabilities.PhysicsError!void {
        try validation.validateVec3Pair(force, torque);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) {
            const vt = self.slot.vtable orelse return error.MissingPhysicsBackend;
            if (vt.apply_force == null) return error.UnsupportedPhysicsCapability;
        } else if (self.backend) |b| {
            if (b.vtable.apply_force == null) return error.UnsupportedPhysicsCapability;
        }
        const entry = self.pending_forces.getOrPut(self.allocator, body_id) catch return error.BackendFailed;
        if (!entry.found_existing) {
            entry.value_ptr.* = .{ .force = force, .torque = torque };
        } else {
            entry.value_ptr.force[0] += force[0];
            entry.value_ptr.force[1] += force[1];
            entry.value_ptr.force[2] += force[2];
            entry.value_ptr.torque[0] += torque[0];
            entry.value_ptr.torque[1] += torque[1];
            entry.value_ptr.torque[2] += torque[2];
        }
    }

    /// Validates generational `handle` and queues a substep-invariant force/torque via `applyForceInternal`.
    pub fn applyForceHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, force: [3]f32, torque: [3]f32) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.applyForceInternal(id, force, torque);
    }

    /// Validates `impulse` and `angular_impulse` and applies an instantaneous impulse to live native `body_id`.
    pub fn applyImpulseInternal(self: *PhysicsService, body_id: u64, impulse: [3]f32, angular_impulse: [3]f32) capabilities.PhysicsError!void {
        try validation.validateVec3Pair(impulse, angular_impulse);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostApplyImpulse(&self.slot, body_id, impulse, angular_impulse);
        if (self.backend) |b| {
            const f = b.vtable.apply_impulse orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, impulse, angular_impulse);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and applies an instantaneous impulse via `applyImpulseInternal`.
    pub fn applyImpulseHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, impulse: [3]f32, angular_impulse: [3]f32) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.applyImpulseInternal(id, impulse, angular_impulse);
    }

    /// Applies a linear impulse to `entity`.
    pub fn applyEntityImpulse(self: *PhysicsService, entity: engine.EntityHandle, impulse: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.applyImpulseInternal(body_id, impulse, .{ 0, 0, 0 });
    }

    /// Applies a linear force to `entity` across all substeps of this tick.
    pub fn applyEntityForce(self: *PhysicsService, entity: engine.EntityHandle, force: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.applyForceInternal(body_id, force, .{ 0, 0, 0 });
    }

    fn dispatchBackendForceAtPoint(self: *PhysicsService, body_id: u64, force: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostApplyForceAtPoint(&self.slot, body_id, force, point);
        if (self.backend) |b| {
            const f = b.vtable.apply_force_at_point orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, force, point);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Queues a continuous world-space point force for the current tick so it acts across all substeps.
    pub fn applyForceAtPointInternal(self: *PhysicsService, body_id: u64, force: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        try validation.validateVec3Pair(force, point);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) {
            const vt = self.slot.vtable orelse return error.MissingPhysicsBackend;
            if (vt.apply_force_at_point == null) return error.UnsupportedPhysicsCapability;
        } else if (self.backend) |b| {
            if (b.vtable.apply_force_at_point == null) return error.UnsupportedPhysicsCapability;
        }
        self.pending_point_forces.append(self.allocator, .{
            .body_id = body_id,
            .force = force,
            .point = point,
        }) catch return error.BackendFailed;
    }

    /// Validates generational `handle` and queues a substep-invariant world-space point force via `applyForceAtPointInternal`.
    pub fn applyForceAtPointHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, force: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.applyForceAtPointInternal(id, force, point);
    }

    /// Looks up `entity`'s body ID and queues a substep-invariant world-space point force for this tick.
    pub fn applyEntityForceAtPoint(self: *PhysicsService, entity: engine.EntityHandle, force: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.applyForceAtPointInternal(body_id, force, point);
    }

    /// Validates `impulse` and world-space `point` and applies an instantaneous point impulse to live native `body_id`.
    pub fn applyImpulseAtPointInternal(self: *PhysicsService, body_id: u64, impulse: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        try validation.validateVec3Pair(impulse, point);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostApplyImpulseAtPoint(&self.slot, body_id, impulse, point);
        if (self.backend) |b| {
            const f = b.vtable.apply_impulse_at_point orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, impulse, point);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and applies a world-space point impulse via `applyImpulseAtPointInternal`.
    pub fn applyImpulseAtPointHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, impulse: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.applyImpulseAtPointInternal(id, impulse, point);
    }

    /// Looks up `entity`'s body ID and applies an instantaneous world-space point impulse.
    pub fn applyEntityImpulseAtPoint(self: *PhysicsService, entity: engine.EntityHandle, impulse: [3]f32, point: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.applyImpulseAtPointInternal(body_id, impulse, point);
    }

    fn dispatchBackendTorque(self: *PhysicsService, body_id: u64, torque: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (self.hasPluginBackend()) return cabi.hostApplyTorque(&self.slot, body_id, torque);
        if (self.backend) |b| {
            const f = b.vtable.apply_torque orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, torque);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Queues a continuous torque for the current tick so it acts across all substeps.
    pub fn applyTorqueInternal(self: *PhysicsService, body_id: u64, torque: [3]f32) capabilities.PhysicsError!void {
        try validation.validateVec3(torque);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) {
            const vt = self.slot.vtable orelse return error.MissingPhysicsBackend;
            if (vt.apply_torque == null) return error.UnsupportedPhysicsCapability;
        } else if (self.backend) |b| {
            if (b.vtable.apply_torque == null) return error.UnsupportedPhysicsCapability;
        }
        const entry = self.pending_torques.getOrPut(self.allocator, body_id) catch return error.BackendFailed;
        if (!entry.found_existing) {
            entry.value_ptr.* = torque;
        } else {
            entry.value_ptr[0] += torque[0];
            entry.value_ptr[1] += torque[1];
            entry.value_ptr[2] += torque[2];
        }
    }

    /// Validates generational `handle` and queues a substep-invariant torque via `applyTorqueInternal`.
    pub fn applyTorqueHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, torque: [3]f32) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.applyTorqueInternal(id, torque);
    }

    /// Looks up `entity`'s body ID and queues a substep-invariant torque for the current tick.
    pub fn applyEntityTorque(self: *PhysicsService, entity: engine.EntityHandle, torque: [3]f32) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.applyTorqueInternal(body_id, torque);
    }

    /// Validates `point` and queries the world-space velocity at `point` on live native `body_id`.
    pub fn getPointVelocityInternal(self: *const PhysicsService, body_id: u64, point: [3]f32) capabilities.PhysicsError!?[3]f32 {
        try validation.validateVec3(point);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostGetPointVelocity(&self.slot, body_id, point);
        if (self.backend) |b| {
            const f = b.vtable.get_point_velocity orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, body_id, point);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and queries world-space velocity at `point` via `getPointVelocityInternal`.
    pub fn getPointVelocityHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle, point: [3]f32) capabilities.PhysicsError!?[3]f32 {
        const id = try self.validateBodyHandle(handle);
        return self.getPointVelocityInternal(id, point);
    }

    /// Looks up `entity`'s body ID and queries the world-space velocity at `point`.
    pub fn getPointVelocity(self: *const PhysicsService, entity: engine.EntityHandle, point: [3]f32) capabilities.PhysicsError!?[3]f32 {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        return self.getPointVelocityInternal(body_id, point);
    }

    /// Validates `mass_props` and updates mass, center of mass, and optional inertia diagonal on live native `body_id`.
    pub fn setMassPropertiesInternal(self: *PhysicsService, body_id: u64, mass_props: components.MassProperties) capabilities.PhysicsError!void {
        try validation.validateMassProperties(mass_props);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostSetMassProperties(&self.slot, body_id, mass_props);
        if (self.backend) |b| {
            const f = b.vtable.set_mass_properties orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, mass_props);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and updates mass properties via `setMassPropertiesInternal`.
    pub fn setMassPropertiesHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, mass_props: components.MassProperties) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.setMassPropertiesInternal(id, mass_props);
    }

    /// Looks up `entity`'s body ID and updates its mass properties.
    pub fn setMassProperties(self: *PhysicsService, entity: engine.EntityHandle, mass_props: components.MassProperties) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.setMassPropertiesInternal(body_id, mass_props);
    }

    /// Puts live native `body_id` to sleep on the active backend.
    pub fn sleepInternal(self: *PhysicsService, body_id: u64) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostSleep(&self.slot, body_id);
        if (self.backend) |b| {
            if (b.vtable.sleep_checked) |checked| return checked(b.context, body_id);
            const f = b.vtable.sleep orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and puts the body to sleep via `sleepInternal`.
    pub fn sleepHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.sleepInternal(id);
    }

    /// Looks up `entity`'s body ID and puts it to sleep.
    pub fn sleepEntity(self: *PhysicsService, entity: engine.EntityHandle) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.sleepInternal(body_id);
    }

    /// Wakes up live native `body_id` on the active backend.
    pub fn wakeUpInternal(self: *PhysicsService, body_id: u64) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostWakeUp(&self.slot, body_id);
        if (self.backend) |b| {
            if (b.vtable.wake_up_checked) |checked| return checked(b.context, body_id);
            const f = b.vtable.wake_up orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and wakes the body up via `wakeUpInternal`.
    pub fn wakeUpHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.wakeUpInternal(id);
    }

    /// Looks up `entity`'s body ID and wakes it up.
    pub fn wakeUpEntity(self: *PhysicsService, entity: engine.EntityHandle) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.wakeUpInternal(body_id);
    }

    /// Queries whether live native `body_id` is currently sleeping.
    pub fn isSleepingInternal(self: *const PhysicsService, body_id: u64) capabilities.PhysicsError!?bool {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostIsSleeping(&self.slot, body_id);
        if (self.backend) |b| {
            const f = b.vtable.is_sleeping orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, body_id);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and returns whether the body is sleeping via `isSleepingInternal`.
    pub fn isSleepingHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!?bool {
        const id = try self.validateBodyHandle(handle);
        return self.isSleepingInternal(id);
    }

    /// Looks up `entity`'s body ID and returns whether it is currently sleeping.
    pub fn isEntitySleeping(self: *const PhysicsService, entity: engine.EntityHandle) capabilities.PhysicsError!?bool {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        return self.isSleepingInternal(body_id);
    }

    /// Queries the world-space `Aabb` of live native `body_id`.
    pub fn getBodyBoundsInternal(self: *const PhysicsService, body_id: u64) capabilities.PhysicsError!?interface.Aabb {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostGetBodyBounds(&self.slot, body_id);
        if (self.backend) |b| {
            const f = b.vtable.get_body_bounds orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, body_id);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and returns the body's world-space `Aabb` via `getBodyBoundsInternal`.
    pub fn getBodyBoundsHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!?interface.Aabb {
        const id = try self.validateBodyHandle(handle);
        return self.getBodyBoundsInternal(id);
    }

    /// Looks up `entity`'s body ID and returns its world-space `Aabb`.
    pub fn getBodyBounds(self: *const PhysicsService, entity: engine.EntityHandle) capabilities.PhysicsError!?interface.Aabb {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        return self.getBodyBoundsInternal(body_id);
    }

    /// Enables or disables simulation participation for live native `body_id`.
    pub fn setBodyEnabledInternal(self: *PhysicsService, body_id: u64, enabled: bool) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostSetBodyEnabled(&self.slot, body_id, enabled);
        if (self.backend) |b| {
            if (b.vtable.set_body_enabled_checked) |checked| return checked(b.context, body_id, enabled);
            const f = b.vtable.set_body_enabled orelse return error.UnsupportedPhysicsCapability;
            f(b.context, body_id, enabled);
            return;
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and sets the body's enabled state via `setBodyEnabledInternal`.
    pub fn setBodyEnabledHandle(self: *PhysicsService, handle: components.PhysicsBodyHandle, enabled: bool) capabilities.PhysicsError!void {
        const id = try self.validateBodyHandle(handle);
        try self.setBodyEnabledInternal(id, enabled);
    }

    /// Looks up `entity`'s body ID and enables or disables it in the simulation.
    pub fn setBodyEnabled(self: *PhysicsService, entity: engine.EntityHandle, enabled: bool) capabilities.PhysicsError!void {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.setBodyEnabledInternal(body_id, enabled);
    }

    /// Queries the combined `BodyState` (pose, velocity, sleep/enabled flags) of live native `body_id`.
    pub fn getBodyStateInternal(self: *const PhysicsService, body_id: u64) capabilities.PhysicsError!?interface.BodyState {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.live_bodies.contains(body_id)) return error.InvalidBodyHandle;
        if (self.hasPluginBackend()) return cabi.hostGetBodyState(&self.slot, body_id);
        if (self.backend) |b| {
            const f = b.vtable.get_body_state orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, body_id);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates generational `handle` and returns the body's `BodyState` via `getBodyStateInternal`.
    pub fn getBodyStateHandle(self: *const PhysicsService, handle: components.PhysicsBodyHandle) capabilities.PhysicsError!?interface.BodyState {
        const id = try self.validateBodyHandle(handle);
        return self.getBodyStateInternal(id);
    }

    /// Looks up `entity`'s body ID and returns its combined `BodyState`.
    pub fn getBodyState(self: *const PhysicsService, entity: engine.EntityHandle) capabilities.PhysicsError!?interface.BodyState {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        return self.getBodyStateInternal(body_id);
    }

    /// Atomically teleports `entity` in the backend, updates `LocalTransform3D`, and resets
    /// `PhysicsInterpolation` history so neither `sync_in` nor interpolation snaps back.
    pub fn teleport(self: *PhysicsService, world: *engine.World, entity: engine.EntityHandle, pose: interface.BodyPose) !void {
        try validation.validatePose(pose);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const body_id = self.entity_to_body.get(entity) orelse return error.InvalidBodyHandle;
        try self.setBodyPoseInternal(body_id, pose);
        if (world.get(entity, LocalTransform3D)) |xf| {
            xf.translation = pose.pos;
            xf.rotation = pose.rot;
        }
        if (world.get(entity, components.PhysicsInterpolation)) |interp| {
            interp.previous_pos = pose.pos;
            interp.previous_rot = pose.rot;
            interp.current_pos = pose.pos;
            interp.current_rot = pose.rot;
            interp.interpolated_pos = pose.pos;
            interp.interpolated_rot = pose.rot;
            interp.initialized = true;
        }
    }

    /// Steps the active backend by `dt` split across `config.simulation_substeps`.
    /// Pending continuous forces are cleared even if validation or a substep fails.
    pub fn step(self: *PhysicsService, dt: f32) !void {
        errdefer {
            self.pending_forces.clearRetainingCapacity();
            self.pending_torques.clearRetainingCapacity();
            self.pending_point_forces.clearRetainingCapacity();
        }
        try validation.validateDt(dt);
        try validation.validateConfig(self.config);

        const substeps = self.config.simulation_substeps;
        const sub_dt = dt / @as(f32, @floatFromInt(substeps));
        var i: u32 = 0;
        while (i < substeps) : (i += 1) {
            if (self.hasBackend()) {
                var fit = self.pending_forces.iterator();
                while (fit.next()) |entry| {
                    try self.dispatchBackendForce(entry.key_ptr.*, entry.value_ptr.force, entry.value_ptr.torque);
                }
                var tit = self.pending_torques.iterator();
                while (tit.next()) |entry| {
                    try self.dispatchBackendTorque(entry.key_ptr.*, entry.value_ptr.*);
                }
                for (self.pending_point_forces.items) |pf| {
                    try self.dispatchBackendForceAtPoint(pf.body_id, pf.force, pf.point);
                }
            }
            if (self.hasPluginBackend()) {
                try cabi.hostStep(&self.slot, sub_dt, self.config.gravity);
                self.active_step_count += 1;
            } else if (self.backend) |b| {
                try b.vtable.step(b.context, sub_dt, self.config.gravity);
                self.active_step_count += 1;
            }
        }
        self.pending_forces.clearRetainingCapacity();
        self.pending_torques.clearRetainingCapacity();
        self.pending_point_forces.clearRetainingCapacity();
        self.step_count += 1;
        self.last_dt = dt;
    }

    // -----------------------------------------------------------------------------------------
    // Spatial Queries
    // -----------------------------------------------------------------------------------------

    fn normalizedRaycastDesc(desc: queries.RaycastDesc) queries.RaycastDesc {
        const d = desc.direction;
        const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        var out = desc;
        if (len > 1e-6) {
            out.direction = .{ d[0] / len, d[1] / len, d[2] / len };
        }
        return out;
    }

    fn normalizedShapeCastDesc(desc: queries.ShapeCastDesc) queries.ShapeCastDesc {
        const d = desc.direction;
        const len = @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
        var out = desc;
        if (len > 1e-6) {
            out.direction = .{ d[0] / len, d[1] / len, d[2] / len };
        }
        return out;
    }

    /// Validates `desc`, normalizes direction, and returns the closest raycast hit (or `null` on miss).
    pub fn raycast(self: *const PhysicsService, desc: queries.RaycastDesc) capabilities.PhysicsError!?queries.RaycastHit {
        try validation.validateRaycastDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.raycast) return error.UnsupportedPhysicsCapability;
        const norm_desc = normalizedRaycastDesc(desc);

        if (self.hasPluginBackend()) return cabi.hostRaycast(&self.slot, norm_desc);
        if (self.backend) |b| {
            const f = b.vtable.raycast orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, norm_desc);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates `desc`, normalizes direction, and collects all raycast hits into `out_hits`.
    pub fn raycastAll(
        self: *const PhysicsService,
        desc: queries.RaycastDesc,
        out_hits: []queries.RaycastHit,
    ) capabilities.PhysicsError!queries.RaycastAllResult {
        try validation.validateRaycastDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.raycast) return error.UnsupportedPhysicsCapability;
        const norm_desc = normalizedRaycastDesc(desc);

        if (self.hasPluginBackend()) return cabi.hostRaycastAll(&self.slot, norm_desc, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.raycast_all orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, norm_desc, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates `desc` (including any shape asset handle), normalizes direction, and returns the closest shape-cast hit.
    pub fn shapeCast(self: *const PhysicsService, desc: queries.ShapeCastDesc) capabilities.PhysicsError!?queries.ShapeCastHit {
        try validation.validateShapeCastDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.shape_cast) return error.UnsupportedPhysicsCapability;
        try self.validateShapeIfAsset(desc.shape);
        const norm_desc = normalizedShapeCastDesc(desc);

        if (self.hasPluginBackend()) return cabi.hostShapeCast(&self.slot, norm_desc);
        if (self.backend) |b| {
            const f = b.vtable.shape_cast orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, norm_desc);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates `desc` (including any shape asset handle), normalizes direction, and collects all shape-cast hits into `out_hits`.
    pub fn shapeCastAll(
        self: *const PhysicsService,
        desc: queries.ShapeCastDesc,
        out_hits: []queries.ShapeCastHit,
    ) capabilities.PhysicsError!queries.ShapeCastAllResult {
        try validation.validateShapeCastDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.shape_cast_all) return error.UnsupportedPhysicsCapability;
        try self.validateShapeIfAsset(desc.shape);
        const norm_desc = normalizedShapeCastDesc(desc);

        if (self.hasPluginBackend()) return cabi.hostShapeCastAll(&self.slot, norm_desc, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.shape_cast_all orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, norm_desc, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates sphere parameters and collects overlapping hits into `out_hits`.
    pub fn overlapSphere(
        self: *const PhysicsService,
        center: [3]f32,
        radius: f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) capabilities.PhysicsError!queries.OverlapResult {
        try validation.validateOverlapSphere(center, radius);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.overlap) return error.UnsupportedPhysicsCapability;

        if (self.hasPluginBackend()) return cabi.hostOverlapSphere(&self.slot, center, radius, filter, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.overlap_sphere orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, center, radius, filter, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates oriented box parameters and collects overlapping hits into `out_hits`.
    pub fn overlapBox(
        self: *const PhysicsService,
        center: [3]f32,
        half_extents: [3]f32,
        rotation: [4]f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) capabilities.PhysicsError!queries.OverlapResult {
        try validation.validateOverlapBox(center, half_extents, rotation);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.overlap) return error.UnsupportedPhysicsCapability;

        if (self.hasPluginBackend()) return cabi.hostOverlapBox(&self.slot, center, half_extents, rotation, filter, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.overlap_box orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, center, half_extents, rotation, filter, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates oriented capsule parameters and collects overlapping hits into `out_hits`.
    pub fn overlapCapsule(
        self: *const PhysicsService,
        center: [3]f32,
        radius: f32,
        half_height: f32,
        rotation: [4]f32,
        filter: queries.QueryFilter,
        out_hits: []queries.OverlapHit,
    ) capabilities.PhysicsError!queries.OverlapResult {
        try validation.validateOverlapCapsule(center, radius, half_height, rotation);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.overlap) return error.UnsupportedPhysicsCapability;

        if (self.hasPluginBackend()) return cabi.hostOverlapCapsule(&self.slot, center, radius, half_height, rotation, filter, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.overlap_capsule orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, center, radius, half_height, rotation, filter, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates `desc` (including any shape asset handle) and collects overlapping hits into `out_hits`.
    pub fn overlapShape(
        self: *const PhysicsService,
        desc: queries.OverlapShapeDesc,
        out_hits: []queries.OverlapHit,
    ) capabilities.PhysicsError!queries.OverlapResult {
        try validation.validateOverlapShapeDesc(desc);
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        const caps = self.getCapabilities();
        if (!caps.overlap) return error.UnsupportedPhysicsCapability;
        try self.validateShapeIfAsset(desc.shape);

        if (self.hasPluginBackend()) return cabi.hostOverlapShape(&self.slot, desc, out_hits);
        if (self.backend) |b| {
            const f = b.vtable.overlap_shape orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, desc, out_hits);
        }
        return error.UnsupportedPhysicsCapability;
    }

    /// Validates `point` and `max_distance` and returns the closest collider surface point within `max_distance`.
    pub fn closestPoint(
        self: *const PhysicsService,
        point: [3]f32,
        max_distance: f32,
        filter: queries.QueryFilter,
    ) capabilities.PhysicsError!?queries.ClosestPointResult {
        try validation.validateVec3(point);
        if (!std.math.isFinite(max_distance) or max_distance < 0) return error.InvalidDescriptor;
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.getCapabilities().closest_point) return error.UnsupportedPhysicsCapability;

        if (self.hasPluginBackend()) return cabi.hostClosestPoint(&self.slot, point, max_distance, filter);
        if (self.backend) |b| {
            const f = b.vtable.closest_point orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, point, max_distance, filter);
        }
        return error.MissingPhysicsBackend;
    }

    /// Validates `shape` and `transform` and returns `true` if the posed shape intersects any matching collider.
    pub fn intersects(
        self: *const PhysicsService,
        shape: components.ColliderShape,
        transform: queries.ShapeTransform,
        filter: queries.QueryFilter,
    ) capabilities.PhysicsError!bool {
        try validation.validateShape(shape);
        try validation.validatePose(.{ .pos = transform.position, .rot = transform.rotation });
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.getCapabilities().intersects) return error.UnsupportedPhysicsCapability;
        try self.validateShapeIfAsset(shape);

        if (self.hasPluginBackend()) return cabi.hostIntersects(&self.slot, shape, transform, filter);
        if (self.backend) |b| {
            const f = b.vtable.intersects orelse return error.UnsupportedPhysicsCapability;
            return f(b.context, shape, transform, filter);
        }
        return error.MissingPhysicsBackend;
    }

    /// Collects debug wireframe lines from the active backend into `out_lines`.
    pub fn collectDebugLines(self: *const PhysicsService, out_lines: []interface.DebugLine) capabilities.PhysicsError!usize {
        if (!self.hasBackend()) return error.MissingPhysicsBackend;
        if (!self.getCapabilities().debug_draw) return error.UnsupportedPhysicsCapability;
        if (self.hasPluginBackend()) return cabi.hostDebugDraw(&self.slot, out_lines);
        if (self.backend) |b| {
            const f = b.vtable.debug_draw orelse return error.UnsupportedPhysicsCapability;
            return @min(f(b.context, out_lines), out_lines.len);
        }
        return error.MissingPhysicsBackend;
    }

    // -----------------------------------------------------------------------------------------
    // Events & Contact Hooks
    // -----------------------------------------------------------------------------------------

    /// Drains pending `CollisionEvent` records from the active backend into `out_events`, returning the number written.
    pub fn drainEvents(self: *const PhysicsService, out_events: []events.CollisionEvent) usize {
        if (!self.hasBackend() or out_events.len == 0) return 0;
        const caps = self.getCapabilities();
        if (!caps.collision_events and !caps.sensors and !caps.sensor_events and !caps.contact_force_events and !caps.sleeping and !caps.joints) {
            return 0;
        }
        if (self.hasPluginBackend()) return cabi.hostDrainEvents(&self.slot, out_events);
        if (self.backend) |b| {
            if (b.vtable.drain_events) |f| {
                const raw = f(b.context, out_events);
                return @min(raw, out_events.len);
            }
        }
        return 0;
    }

    /// Discards queued backend events in O(1) when supported, returning the number dropped if known.
    pub fn clearEvents(self: *const PhysicsService) ?usize {
        if (!self.hasBackend()) return 0;
        if (self.hasPluginBackend()) return cabi.hostClearEvents(&self.slot);
        if (self.backend) |b| {
            if (b.vtable.clear_events) |f| return f(b.context);
        }
        return null;
    }

    /// Non-destructive view of physics events recorded during the latest fixed tick (`.fixed_update`).
    /// Frame-update consumers should subscribe to `EventBus` (`physics.collision`, `physics.sensor_entered`, etc.).
    ///
    /// The bus receives a bounded number of physics events per frame (`PhysicsConfig.max_bus_events`), so a consumer that
    /// needs every contact must read this buffer in a `.fixed_update` system of `SetAfterStep`: the next fixed step
    /// replaces it. `tick_events_overflowed` and `dropped_tick_events` tell when the buffer itself was incomplete.
    pub fn tickEvents(self: *const PhysicsService) []const events.CollisionEvent {
        return self.tick_events.items;
    }

    /// Registers a multi-owner contact hook. Removed automatically via `unregisterContactHooksByOwner`.
    pub fn registerContactHook(
        self: *PhysicsService,
        owner_id: u64,
        hook: interface.ContactHook,
    ) capabilities.PhysicsError!interface.ContactHookHandle {
        if (owner_id == 0) return error.InvalidBackendOwner;
        if (self.hasBackend()) {
            const caps = self.getCapabilities();
            if (!caps.contact_hooks and !caps.contact_modification) {
                return error.UnsupportedPhysicsCapability;
            }
        }
        const id = self.next_hook_id;
        self.next_hook_id += 1;
        self.contact_hooks.append(self.allocator, .{
            .id = id,
            .owner_id = owner_id,
            .hook = hook,
        }) catch return error.BackendFailed;
        self.syncCompositeHooks();
        return .{ .id = id, .owner_id = owner_id };
    }

    /// Registers a contact hook using the active plugin owner from `app.requirePluginRegistrationOwner()`
    /// and binds cleanup to `app.registerPluginCleanup` (runs during plugin cleanup/rollback).
    pub fn registerContactHookForApp(
        self: *PhysicsService,
        app: *engine.App,
        hook: interface.ContactHook,
    ) !interface.ContactHookHandle {
        const owner_id = try app.requirePluginRegistrationOwner();
        const handle = try self.registerContactHook(owner_id, hook);
        errdefer self.unregisterContactHook(handle) catch {};
        try app.registerPluginCleanup(self, cleanupPluginHooks);
        return handle;
    }

    fn cleanupPluginHooks(raw_self: *anyopaque, owner_id: u64) void {
        const self: *PhysicsService = @ptrCast(@alignCast(raw_self));
        _ = self.unregisterContactHooksByOwner(owner_id);
    }

    /// Unregisters a contact hook after verifying `handle.owner_id`, and syncs backend hooks.
    pub fn unregisterContactHook(self: *PhysicsService, handle: interface.ContactHookHandle) capabilities.PhysicsError!void {
        for (self.contact_hooks.items, 0..) |entry, idx| {
            if (entry.id == handle.id) {
                if (entry.owner_id != handle.owner_id) return error.InvalidBackendOwner;
                _ = self.contact_hooks.orderedRemove(idx);
                self.syncCompositeHooks();
                return;
            }
        }
        return error.HookNotFound;
    }

    /// Removes all contact hooks owned by `owner_id`, syncs backend hooks if any were removed, and returns the count removed.
    pub fn unregisterContactHooksByOwner(self: *PhysicsService, owner_id: u64) usize {
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.contact_hooks.items.len) {
            if (self.contact_hooks.items[i].owner_id == owner_id) {
                _ = self.contact_hooks.orderedRemove(i);
                removed += 1;
            } else {
                i += 1;
            }
        }
        if (removed > 0) self.syncCompositeHooks();
        return removed;
    }

    fn compositeFilterContact(raw_ctx: *anyopaque, a: engine.EntityHandle, b: engine.EntityHandle) bool {
        const self: *const PhysicsService = @ptrCast(@alignCast(raw_ctx));
        for (self.contact_hooks.items) |entry| {
            if (entry.hook.filter_contact) |f| {
                const ctx = entry.hook.context orelse raw_ctx;
                if (!f(ctx, a, b)) return false;
            }
        }
        return true;
    }

    fn compositeModifyContact(raw_ctx: *anyopaque, a: engine.EntityHandle, b: engine.EntityHandle, normal: *[3]f32) void {
        const self: *const PhysicsService = @ptrCast(@alignCast(raw_ctx));
        for (self.contact_hooks.items) |entry| {
            if (entry.hook.modify_contact) |f| {
                const ctx = entry.hook.context orelse raw_ctx;
                f(ctx, a, b, normal);
            }
        }
    }

    fn compositeModifyContactSettings(raw_ctx: *anyopaque, info: *const events.ContactModInfo, settings: *events.ContactSettings) void {
        const self: *const PhysicsService = @ptrCast(@alignCast(raw_ctx));
        for (self.contact_hooks.items) |entry| {
            if (entry.hook.modify_contact_settings) |f| {
                const ctx = entry.hook.context orelse raw_ctx;
                f(ctx, info, settings);
            }
        }
    }

    fn cCompositeFilterContact(raw_ctx: ?*anyopaque, a: u64, b: u64) callconv(.c) bool {
        const ctx = raw_ctx orelse return true;
        return compositeFilterContact(ctx, @bitCast(a), @bitCast(b));
    }

    fn cCompositeModifyContact(raw_ctx: ?*anyopaque, a: u64, b: u64, normal: *[3]f32) callconv(.c) void {
        const ctx = raw_ctx orelse return;
        compositeModifyContact(ctx, @bitCast(a), @bitCast(b), normal);
    }

    fn cCompositeModifyContactSettings(raw_ctx: ?*anyopaque, info: *const cabi.ContactModInfo, settings: *cabi.ContactSettings) callconv(.c) void {
        const ctx = raw_ctx orelse return;
        const z_info: events.ContactModInfo = .{
            .entity_a = @bitCast(info.entity_a),
            .entity_b = @bitCast(info.entity_b),
            .collider_entity_a = @bitCast(info.collider_entity_a),
            .collider_entity_b = @bitCast(info.collider_entity_b),
            .point = info.point,
            .normal = info.normal,
            .penetration_depth = info.penetration_depth,
            .is_sensor = info.is_sensor != 0,
        };
        var z_settings: events.ContactSettings = .{
            .friction = settings.friction,
            .restitution = settings.restitution,
            .surface_velocity = settings.surface_velocity,
            .mass_scale_a = settings.mass_scale_a,
            .mass_scale_b = settings.mass_scale_b,
            .is_sensor = settings.is_sensor != 0,
            .enabled = settings.enabled != 0,
        };
        compositeModifyContactSettings(ctx, &z_info, &z_settings);
        settings.* = .{
            .friction = z_settings.friction,
            .restitution = z_settings.restitution,
            .surface_velocity = z_settings.surface_velocity,
            .mass_scale_a = z_settings.mass_scale_a,
            .mass_scale_b = z_settings.mass_scale_b,
            .is_sensor = @intFromBool(z_settings.is_sensor),
            .enabled = @intFromBool(z_settings.enabled),
        };
    }

    fn syncCompositeHooks(self: *PhysicsService) void {
        if (!self.hasBackend()) return;
        const caps = self.getCapabilities();
        if (!caps.contact_hooks and !caps.contact_modification) return;
        if (self.hasPluginBackend()) {
            if (self.contact_hooks.items.len == 0) {
                cabi.hostSetHooks(&self.slot, .{});
            } else {
                cabi.hostSetHooks(&self.slot, .{
                    .filter_contact = cCompositeFilterContact,
                    .modify_contact = cCompositeModifyContact,
                    .modify_contact_settings = cCompositeModifyContactSettings,
                    .context = self,
                });
            }
            return;
        }
        if (self.backend) |b| {
            if (b.vtable.set_hooks) |f| {
                if (self.contact_hooks.items.len == 0) {
                    f(b.context, .{});
                } else {
                    f(b.context, .{
                        .filter_contact = compositeFilterContact,
                        .modify_contact = compositeModifyContact,
                        .modify_contact_settings = compositeModifyContactSettings,
                        .context = self,
                    });
                }
            }
        }
    }

    // -----------------------------------------------------------------------------------------
    // ZengyPhysicsApi C Consumer Callbacks (no panics across ABI boundary)
    // -----------------------------------------------------------------------------------------

    fn errToStatus(err: anyerror) i32 {
        return switch (err) {
            error.UnsupportedPhysicsCapability => cabi.UNSUPPORTED,
            error.InvalidBodyHandle, error.InvalidColliderHandle, error.InvalidShapeHandle, error.InvalidJointHandle => cabi.INVALID_HANDLE,
            else => cabi.FAILED,
        };
    }

    fn cApiSvc(ctx: ?*anyopaque) ?*PhysicsService {
        const ptr = ctx orelse return null;
        return @ptrCast(@alignCast(ptr));
    }

    fn cApiRaycast(ctx: ?*anyopaque, desc: *const cabi.RaycastDesc, out: *cabi.RaycastHit) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return -cabi.FAILED;
        const maybe_hit = svc.raycast(cabi.raycastDescFromC(desc.*)) catch |err| return -errToStatus(err);
        const hit = maybe_hit orelse return cabi.QUERY_MISS;
        out.* = .{
            .entity = @bitCast(hit.entity),
            .collider_entity = @bitCast(hit.collider_entity),
            .distance = hit.distance,
            .point = hit.point,
            .normal = hit.normal,
        };
        return cabi.OK;
    }

    fn cApiRaycastAll(
        ctx: ?*anyopaque,
        desc: *const cabi.RaycastDesc,
        out_hits: [*]cabi.RaycastHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        var stack_buf: [256]queries.RaycastHit = undefined;
        var heap_buf: ?[]queries.RaycastHit = null;
        defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

        const target: []queries.RaycastHit = if (out_cap <= stack_buf.len)
            stack_buf[0..out_cap]
        else blk: {
            heap_buf = std.heap.page_allocator.alloc(queries.RaycastHit, out_cap) catch return cabi.FAILED;
            break :blk heap_buf.?;
        };

        const res = svc.raycastAll(cabi.raycastDescFromC(desc.*), target) catch |err| return errToStatus(err);
        const n = @min(res.count, out_cap);
        for (0..n) |i| {
            out_hits[i] = .{
                .entity = @bitCast(target[i].entity),
                .collider_entity = @bitCast(target[i].collider_entity),
                .distance = target[i].distance,
                .point = target[i].point,
                .normal = target[i].normal,
            };
        }
        out_count.* = n;
        out_truncated.* = res.truncated;
        return cabi.OK;
    }

    fn cApiShapeCast(ctx: ?*anyopaque, desc: *const cabi.ShapeCastDesc, out: *cabi.ShapeCastHit) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return -cabi.FAILED;
        const maybe_hit = svc.shapeCast(.{
            .shape = cabi.shapeFromC(desc.shape),
            .origin = desc.origin,
            .rotation = desc.rotation,
            .direction = desc.direction,
            .max_distance = desc.max_distance,
            .filter = cabi.queryFilterFromC(desc.filter),
        }) catch |err| return -errToStatus(err);
        const hit = maybe_hit orelse return cabi.QUERY_MISS;
        out.* = .{
            .entity = @bitCast(hit.entity),
            .collider_entity = @bitCast(hit.collider_entity),
            .distance = hit.distance,
            .point = hit.point,
            .normal = hit.normal,
        };
        return cabi.OK;
    }

    fn cApiOverlapSphere(
        ctx: ?*anyopaque,
        center: *const [3]f32,
        radius: f32,
        filter: *const cabi.OverlapFilter,
        out_hits: [*]cabi.OverlapHit,
        out_cap: usize,
        out_count: *usize,
        out_truncated: *bool,
    ) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        var stack_buf: [256]queries.OverlapHit = undefined;
        var heap_buf: ?[]queries.OverlapHit = null;
        defer if (heap_buf) |hb| std.heap.page_allocator.free(hb);

        const target: []queries.OverlapHit = if (out_cap <= stack_buf.len)
            stack_buf[0..out_cap]
        else blk: {
            heap_buf = std.heap.page_allocator.alloc(queries.OverlapHit, out_cap) catch return cabi.FAILED;
            break :blk heap_buf.?;
        };

        const res = svc.overlapSphere(center.*, radius, cabi.overlapFilterFromC(filter.*), target) catch |err| return errToStatus(err);
        const n = @min(res.count, out_cap);
        for (0..n) |i| {
            out_hits[i] = .{
                .entity = @bitCast(target[i].entity),
                .collider_entity = @bitCast(target[i].collider_entity),
            };
        }
        out_count.* = n;
        out_truncated.* = res.truncated;
        return cabi.OK;
    }

    fn cApiApplyImpulse(ctx: ?*anyopaque, entity: u64, impulse: *const [3]f32, angular_impulse: *const [3]f32) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        const body_id = svc.entity_to_body.get(@bitCast(entity)) orelse return cabi.INVALID_HANDLE;
        svc.applyImpulseInternal(body_id, impulse.*, angular_impulse.*) catch |err| return errToStatus(err);
        return cabi.OK;
    }

    fn cApiApplyImpulseAtPoint(ctx: ?*anyopaque, entity: u64, impulse: *const [3]f32, point: *const [3]f32) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        svc.applyEntityImpulseAtPoint(@bitCast(entity), impulse.*, point.*) catch |err| return errToStatus(err);
        return cabi.OK;
    }

    fn cApiApplyForce(ctx: ?*anyopaque, entity: u64, force: *const [3]f32, torque: *const [3]f32) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        const body_id = svc.entity_to_body.get(@bitCast(entity)) orelse return cabi.INVALID_HANDLE;
        svc.applyForceInternal(body_id, force.*, torque.*) catch |err| return errToStatus(err);
        return cabi.OK;
    }

    fn cApiApplyForceAtPoint(ctx: ?*anyopaque, entity: u64, force: *const [3]f32, point: *const [3]f32) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        svc.applyEntityForceAtPoint(@bitCast(entity), force.*, point.*) catch |err| return errToStatus(err);
        return cabi.OK;
    }

    fn cApiGetPose(ctx: ?*anyopaque, entity: u64, out: *cabi.Transform) callconv(.c) bool {
        const svc = cApiSvc(ctx) orelse return false;
        const body_id = svc.entity_to_body.get(@bitCast(entity)) orelse return false;
        const pose = svc.getBodyPoseInternal(body_id) orelse return false;
        out.* = .{ .pos = pose.pos, .rot = pose.rot };
        return true;
    }

    fn cApiSetPose(ctx: ?*anyopaque, entity: u64, xf: *const cabi.Transform) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        const ent: engine.EntityHandle = @bitCast(entity);
        const body_id = svc.entity_to_body.get(ent) orelse return cabi.INVALID_HANDLE;
        const pose: interface.BodyPose = .{ .pos = xf.pos, .rot = xf.rot };
        svc.setBodyPoseInternal(body_id, pose) catch |err| return errToStatus(err);
        if (svc.world) |w| {
            if (w.isAlive(ent)) {
                if (w.get(ent, LocalTransform3D)) |lxf| {
                    lxf.translation = pose.pos;
                    lxf.rotation = pose.rot;
                }
                if (w.get(ent, components.PhysicsInterpolation)) |interp| {
                    interp.previous_pos = pose.pos;
                    interp.previous_rot = pose.rot;
                    interp.current_pos = pose.pos;
                    interp.current_rot = pose.rot;
                    interp.interpolated_pos = pose.pos;
                    interp.interpolated_rot = pose.rot;
                    interp.initialized = true;
                }
            }
        }
        return cabi.OK;
    }

    fn cApiSetVelocity(ctx: ?*anyopaque, entity: u64, vel: *const cabi.Velocity) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        const ent: engine.EntityHandle = @bitCast(entity);
        const body_id = svc.entity_to_body.get(ent) orelse return cabi.INVALID_HANDLE;
        const v: components.Velocity = .{ .linear = vel.linear, .angular = vel.angular };
        svc.setBodyVelocityInternal(body_id, v) catch |err| return errToStatus(err);
        svc.last_solver_velocity.put(svc.allocator, ent, v) catch return cabi.FAILED;
        if (svc.world) |w| {
            if (w.isAlive(ent)) {
                if (w.get(ent, components.Velocity)) |wvel| {
                    wvel.* = v;
                }
            }
        }
        return cabi.OK;
    }

    fn cApiGetVelocity(ctx: ?*anyopaque, entity: u64, out: *cabi.Velocity) callconv(.c) bool {
        const svc = cApiSvc(ctx) orelse return false;
        const body_id = svc.entity_to_body.get(@bitCast(entity)) orelse return false;
        const vel = svc.getBodyVelocityInternal(body_id) orelse return false;
        out.* = .{ .linear = vel.linear, .angular = vel.angular };
        return true;
    }

    fn cApiIsSleeping(ctx: ?*anyopaque, entity: u64, out_sleeping: *bool) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        const s = (svc.isEntitySleeping(@bitCast(entity)) catch |err| return errToStatus(err)) orelse return cabi.FAILED;
        out_sleeping.* = s;
        return cabi.OK;
    }

    fn cApiWakeUp(ctx: ?*anyopaque, entity: u64) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        svc.wakeUpEntity(@bitCast(entity)) catch |err| return errToStatus(err);
        return cabi.OK;
    }

    fn cApiSleep(ctx: ?*anyopaque, entity: u64) callconv(.c) i32 {
        const svc = cApiSvc(ctx) orelse return cabi.FAILED;
        svc.sleepEntity(@bitCast(entity)) catch |err| return errToStatus(err);
        return cabi.OK;
    }
};
