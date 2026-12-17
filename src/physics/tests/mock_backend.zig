//! Deterministic in-memory Zig reference backend for testing the Physics Core contract.
//!
//! Supports separate bodies and colliders, gravity scaling, mass, velocities,
//! forces, impulses, AABB/sphere collision + sensor events, and spatial queries
//! (`raycast`, `raycast_all`, `overlap_sphere`) with collision layer filtering.

const std = @import("std");
const engine = @import("engine");
const physics = @import("physics");

const BodyState = struct {
    id: u64,
    entity: engine.EntityHandle,
    pose: physics.BodyPose,
    body_type: physics.RigidBodyType,
    mass: f32,
    gravity_scale: f32,
    linear_damping: f32,
    locked_axes: physics.LockedAxes,
    velocity: physics.Velocity = .{},
    accumulated_force: [3]f32 = .{ 0, 0, 0 },
    is_sleeping: bool = false,
    is_enabled: bool = true,
};

const ColliderState = struct {
    id: u64,
    body_id: u64,
    desc: physics.ColliderDesc,
};

const PairKey = struct {
    collider_a: u64,
    collider_b: u64,
    is_sensor: bool,
};

const ActivePairInfo = struct {
    body_a: u64,
    body_b: u64,
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    collider_entity_a: engine.EntityHandle,
    collider_entity_b: engine.EntityHandle,
};

pub const MockBackend = struct {
    allocator: std.mem.Allocator,
    next_body_id: u64 = 1,
    next_collider_id: u64 = 1,
    next_shape_id: u64 = 1,
    next_joint_id: u64 = 1,
    fail_create: bool = false,
    create_body_calls: u32 = 0,
    destroy_body_calls: u32 = 0,
    create_collider_calls: u32 = 0,
    destroy_collider_calls: u32 = 0,
    force_calls: u32 = 0,
    impulse_calls: u32 = 0,
    step_calls: u32 = 0,
    fail_next_update_collider: bool = false,
    fail_next_update_joint: bool = false,
    fail_next_update_body: bool = false,
    fail_next_set_pose: bool = false,
    fail_next_velocity: bool = false,
    fail_next_sleep: bool = false,
    fail_next_wake_up: bool = false,
    fail_next_set_body_enabled: bool = false,
    last_dt: f32 = 0,
    last_gravity: [3]f32 = .{ 0, 0, 0 },
    caps: physics.BackendCapabilities = .{
        .rigid_bodies = true,
        .sensors = true,
        .raycast = true,
        .overlap = true,
        .collision_events = true,
        .contact_hooks = true,
    },
    bodies: std.AutoHashMapUnmanaged(u64, BodyState) = .empty,
    colliders: std.AutoHashMapUnmanaged(u64, ColliderState) = .empty,
    shapes: std.AutoHashMapUnmanaged(u64, physics.ShapeAssetDesc) = .empty,
    joints: std.AutoHashMapUnmanaged(u64, struct { body_a: u64, body_b: u64, joint: physics.Joint, broken: bool = false }) = .empty,
    active_pairs: std.AutoHashMapUnmanaged(PairKey, ActivePairInfo) = .empty,
    pending_events: std.ArrayList(physics.CollisionEvent) = .empty,
    hooks: physics.PhysicsHooks = .{},

    pub fn init(allocator: std.mem.Allocator) MockBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *MockBackend) void {
        self.bodies.deinit(self.allocator);
        self.colliders.deinit(self.allocator);
        self.shapes.deinit(self.allocator);
        self.joints.deinit(self.allocator);
        self.active_pairs.deinit(self.allocator);
        self.pending_events.deinit(self.allocator);
    }

    pub fn vtable() *const physics.PhysicsBackendVTable {
        return &vtable_impl;
    }

    pub fn capabilities(self: *const MockBackend) physics.BackendCapabilities {
        return self.caps;
    }

    pub fn createBody(self: *MockBackend, desc: physics.BodyDesc) anyerror!u64 {
        return cbCreateBody(self, desc);
    }

    pub fn destroyBody(self: *MockBackend, body_id: u64) void {
        cbDestroyBody(self, body_id);
    }

    pub fn setPose(self: *MockBackend, body_id: u64, pose: physics.BodyPose) void {
        cbSetPose(self, body_id, pose);
    }

    pub fn getPose(self: *MockBackend, body_id: u64) ?physics.BodyPose {
        return cbGetPose(self, body_id);
    }

    pub fn step(self: *MockBackend, dt: f32, gravity: [3]f32) anyerror!void {
        return cbStep(self, dt, gravity);
    }

    pub fn raycast(self: *MockBackend, desc: physics.RaycastDesc) ?physics.RaycastHit {
        return cbRaycast(self, desc);
    }

    pub fn raycastAll(self: *MockBackend, desc: physics.RaycastDesc, out_hits: []physics.RaycastHit) physics.RaycastAllResult {
        return cbRaycastAll(self, desc, out_hits);
    }

    pub fn overlapSphere(
        self: *MockBackend,
        center: [3]f32,
        radius: f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        return cbOverlapSphere(self, center, radius, filter, out_hits);
    }

    pub fn createShape(self: *MockBackend, desc: physics.ShapeAssetDesc) anyerror!u64 {
        return cbCreateShape(self, desc);
    }

    pub fn destroyShape(self: *MockBackend, shape_id: u64) void {
        cbDestroyShape(self, shape_id);
    }

    pub fn sleep(self: *MockBackend, body_id: u64) void {
        cbSleep(self, body_id);
    }

    pub fn wakeUp(self: *MockBackend, body_id: u64) void {
        cbWakeUp(self, body_id);
    }

    pub fn isSleeping(self: *MockBackend, body_id: u64) ?bool {
        return cbIsSleeping(self, body_id);
    }

    pub fn getBodyBounds(self: *MockBackend, body_id: u64) ?physics.Aabb {
        return cbGetBodyBounds(self, body_id);
    }

    pub fn setBodyEnabled(self: *MockBackend, body_id: u64, enabled: bool) void {
        cbSetBodyEnabled(self, body_id, enabled);
    }

    pub fn getBodyState(self: *MockBackend, body_id: u64) ?physics.BodyState {
        return cbGetBodyState(self, body_id);
    }

    pub fn createJoint(self: *MockBackend, body_a_id: u64, body_b_id: u64, joint: physics.Joint) anyerror!u64 {
        return cbCreateJoint(self, body_a_id, body_b_id, joint);
    }

    pub fn destroyJoint(self: *MockBackend, joint_id: u64) void {
        cbDestroyJoint(self, joint_id);
    }

    pub fn updateJoint(self: *MockBackend, joint_id: u64, joint: physics.Joint) anyerror!void {
        return cbUpdateJoint(self, joint_id, joint);
    }

    pub fn isJointBroken(self: *MockBackend, joint_id: u64) ?bool {
        return cbIsJointBroken(self, joint_id);
    }

    pub fn debugDraw(self: *MockBackend, out_lines: []physics.DebugLine) usize {
        return cbDebugDraw(self, out_lines);
    }

    pub fn drainEvents(self: *MockBackend, out_events: []physics.CollisionEvent) usize {
        return cbDrainEvents(self, out_events);
    }

    pub fn setHooks(self: *MockBackend, hooks: physics.PhysicsHooks) void {
        cbSetHooks(self, hooks);
    }

    pub fn clearEvents(self: *MockBackend) usize {
        const dropped = self.pending_events.items.len;
        self.pending_events.clearRetainingCapacity();
        return dropped;
    }

    pub fn liveBodyCount(self: *const MockBackend) usize {
        return self.bodies.count();
    }

    pub fn liveColliderCount(self: *const MockBackend) usize {
        return self.colliders.count();
    }

    fn halfExtents(shape: physics.ColliderShape) [3]f32 {
        return switch (shape) {
            .box => |b| .{ b.half_x, b.half_y, b.half_z },
            .sphere => |s| .{ s.radius, s.radius, s.radius },
            .capsule => |c| .{ c.radius, c.half_height + c.radius, c.radius },
            .cylinder => |c| .{ c.radius, c.half_height, c.radius },
            .asset => .{ 0.5, 0.5, 0.5 },
        };
    }

    const ColliderBounds = struct {
        min: [3]f32,
        max: [3]f32,
        layers: physics.CollisionLayers,
        is_sensor: bool,
    };

    fn colliderBounds(body: BodyState, col: ColliderState) ColliderBounds {
        const he = halfExtents(col.desc.shape);
        const c = [3]f32{
            body.pose.pos[0] + col.desc.local_translation[0],
            body.pose.pos[1] + col.desc.local_translation[1],
            body.pose.pos[2] + col.desc.local_translation[2],
        };
        return .{
            .min = .{ c[0] - he[0], c[1] - he[1], c[2] - he[2] },
            .max = .{ c[0] + he[0], c[1] + he[1], c[2] + he[2] },
            .layers = col.desc.layers,
            .is_sensor = col.desc.is_sensor,
        };
    }

    fn cbCapabilities(ctx: *anyopaque) physics.BackendCapabilities {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        return self.caps;
    }

    fn cbCreateBody(ctx: *anyopaque, desc: physics.BodyDesc) anyerror!u64 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.create_body_calls += 1;
        if (self.fail_create) return error.BackendRefused;

        const id = self.next_body_id;
        self.next_body_id += 1;
        try self.bodies.put(self.allocator, id, .{
            .id = id,
            .entity = desc.entity,
            .pose = desc.pose,
            .body_type = desc.body.body_type,
            .mass = if (desc.mass_properties.mass > 0) desc.mass_properties.mass else 1.0,
            .gravity_scale = desc.gravity_scale.scale,
            .linear_damping = desc.body.linear_damping,
            .locked_axes = desc.locked_axes,
        });
        if (desc.initial_collider) |ic| {
            _ = try cbCreateCollider(ctx, id, ic);
        }
        return id;
    }

    fn cbDestroyBody(ctx: *anyopaque, body_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.destroy_body_calls += 1;

        var dead_pairs: std.ArrayList(PairKey) = .empty;
        defer dead_pairs.deinit(self.allocator);
        var pit = self.active_pairs.iterator();
        while (pit.next()) |entry| {
            const pk = entry.key_ptr.*;
            if (entry.value_ptr.body_a == body_id or entry.value_ptr.body_b == body_id) {
                self.pending_events.append(self.allocator, .{
                    .entity_a = entry.value_ptr.entity_a,
                    .entity_b = entry.value_ptr.entity_b,
                    .collider_entity_a = entry.value_ptr.collider_entity_a,
                    .collider_entity_b = entry.value_ptr.collider_entity_b,
                    .phase = .ended,
                    .is_sensor = pk.is_sensor,
                }) catch {};
                dead_pairs.append(self.allocator, pk) catch {};
            }
        }
        for (dead_pairs.items) |pk| _ = self.active_pairs.remove(pk);

        _ = self.bodies.remove(body_id);

        var to_remove: std.ArrayList(u64) = .empty;
        defer to_remove.deinit(self.allocator);
        var it = self.colliders.valueIterator();
        while (it.next()) |col| {
            if (col.body_id == body_id) {
                to_remove.append(self.allocator, col.id) catch {};
            }
        }
        for (to_remove.items) |cid| {
            _ = self.colliders.remove(cid);
        }
    }

    fn cbUpdateBody(ctx: *anyopaque, body_id: u64, update: physics.BodyUpdate) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.body_type = update.body_type;
            b.mass = if (update.mass_properties.mass > 0) update.mass_properties.mass else 1.0;
            b.gravity_scale = update.gravity_scale;
            b.linear_damping = update.linear_damping;
            b.locked_axes = update.locked_axes;
        }
    }

    fn cbUpdateBodyChecked(ctx: *anyopaque, body_id: u64, update: physics.BodyUpdate) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_update_body) {
            self.fail_next_update_body = false;
            return error.BackendFailed;
        }
        cbUpdateBody(ctx, body_id, update);
    }

    fn cbCreateCollider(ctx: *anyopaque, body_id: u64, desc: physics.ColliderDesc) anyerror!u64 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.create_collider_calls += 1;
        if (!self.bodies.contains(body_id)) return error.InvalidBodyHandle;
        const cid = self.next_collider_id;
        self.next_collider_id += 1;
        try self.colliders.put(self.allocator, cid, .{
            .id = cid,
            .body_id = body_id,
            .desc = desc,
        });
        return cid;
    }

    fn cbDestroyCollider(ctx: *anyopaque, collider_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.destroy_collider_calls += 1;
        _ = self.colliders.remove(collider_id);
    }

    fn cbUpdateCollider(ctx: *anyopaque, collider_id: u64, update: physics.ColliderUpdate) anyerror!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_update_collider) {
            self.fail_next_update_collider = false;
            return error.BackendFailed;
        }
        if (self.colliders.getPtr(collider_id)) |c| {
            if (update.shape) |s| c.desc.shape = s;
            c.desc.local_translation = update.local_translation;
            c.desc.local_rotation = update.local_rotation;
            c.desc.material = update.material;
            c.desc.layers = update.layers;
            c.desc.is_sensor = update.is_sensor;
        }
    }

    fn cbSetPose(ctx: *anyopaque, body_id: u64, pose: physics.BodyPose) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.pose = pose;
    }

    fn cbSetPoseChecked(ctx: *anyopaque, body_id: u64, pose: physics.BodyPose) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_set_pose) {
            self.fail_next_set_pose = false;
            return error.BackendFailed;
        }
        cbSetPose(ctx, body_id, pose);
    }

    fn cbGetPose(ctx: *anyopaque, body_id: u64) ?physics.BodyPose {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.pose else null;
    }

    fn cbSetVelocityChecked(ctx: *anyopaque, body_id: u64, vel: physics.Velocity) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_velocity) {
            self.fail_next_velocity = false;
            return error.BackendFailed;
        }
        cbSetVelocity(ctx, body_id, vel);
    }

    fn cbSetVelocity(ctx: *anyopaque, body_id: u64, vel: physics.Velocity) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.velocity = vel;
    }

    fn cbGetVelocity(ctx: *anyopaque, body_id: u64) ?physics.Velocity {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.velocity else null;
    }

    fn cbApplyForce(ctx: *anyopaque, body_id: u64, force: [3]f32, _: [3]f32) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.force_calls += 1;
        if (self.bodies.getPtr(body_id)) |b| {
            b.accumulated_force[0] += force[0];
            b.accumulated_force[1] += force[1];
            b.accumulated_force[2] += force[2];
        }
    }

    fn cbApplyImpulse(ctx: *anyopaque, body_id: u64, impulse: [3]f32, _: [3]f32) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.impulse_calls += 1;
        if (self.bodies.getPtr(body_id)) |b| {
            if (b.body_type != .dynamic) return;
            const inv_m = 1.0 / b.mass;
            b.velocity.linear[0] += impulse[0] * inv_m;
            b.velocity.linear[1] += impulse[1] * inv_m;
            b.velocity.linear[2] += impulse[2] * inv_m;
        }
    }

    fn cbStep(ctx: *anyopaque, dt: f32, gravity: [3]f32) anyerror!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.step_calls += 1;
        self.last_dt = dt;
        self.last_gravity = gravity;

        // 1. Integrate kinematic velocity and dynamic bodies.
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (b.body_type == .kinematic) {
                b.pose.pos[0] += b.velocity.linear[0] * dt;
                b.pose.pos[1] += b.velocity.linear[1] * dt;
                b.pose.pos[2] += b.velocity.linear[2] * dt;
                continue;
            }
            if (b.body_type != .dynamic) continue;
            const inv_m = 1.0 / b.mass;
            const ax = gravity[0] * b.gravity_scale + b.accumulated_force[0] * inv_m;
            const ay = gravity[1] * b.gravity_scale + b.accumulated_force[1] * inv_m;
            const az = gravity[2] * b.gravity_scale + b.accumulated_force[2] * inv_m;
            b.accumulated_force = .{ 0, 0, 0 };

            b.velocity.linear[0] += ax * dt;
            b.velocity.linear[1] += ay * dt;
            b.velocity.linear[2] += az * dt;

            const damp = @max(0.0, 1.0 - b.linear_damping * dt);
            b.velocity.linear[0] *= damp;
            b.velocity.linear[1] *= damp;
            b.velocity.linear[2] *= damp;

            if (!b.locked_axes.lock_translation_x) b.pose.pos[0] += b.velocity.linear[0] * dt else b.velocity.linear[0] = 0;
            if (!b.locked_axes.lock_translation_y) b.pose.pos[1] += b.velocity.linear[1] * dt else b.velocity.linear[1] = 0;
            if (!b.locked_axes.lock_translation_z) b.pose.pos[2] += b.velocity.linear[2] * dt else b.velocity.linear[2] = 0;
        }

        // 2. Pairwise AABB contact resolution and event generation.
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(self.allocator);
        var key_it = self.bodies.keyIterator();
        while (key_it.next()) |k| try ids.append(self.allocator, k.*);
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));

        var current_pairs: std.AutoHashMapUnmanaged(PairKey, ActivePairInfo) = .empty;
        defer current_pairs.deinit(self.allocator);

        for (ids.items, 0..) |id_a, i| {
            for (ids.items[i + 1 ..]) |id_b| {
                const ba = self.bodies.getPtr(id_a) orelse continue;
                const bb = self.bodies.getPtr(id_b) orelse continue;
                if (ba.body_type == .static and bb.body_type == .static) continue;

                var cit_a = self.colliders.valueIterator();
                while (cit_a.next()) |col_a| {
                    if (col_a.body_id != id_a) continue;
                    const bounds_a = colliderBounds(ba.*, col_a.*);

                    var cit_b = self.colliders.valueIterator();
                    while (cit_b.next()) |col_b| {
                        if (col_b.body_id != id_b) continue;
                        const bounds_b = colliderBounds(bb.*, col_b.*);

                        if (!physics.CollisionLayers.interacts(bounds_a.layers, bounds_b.layers)) continue;

                        const overlap_x = @min(bounds_a.max[0], bounds_b.max[0]) - @max(bounds_a.min[0], bounds_b.min[0]);
                        const overlap_y = @min(bounds_a.max[1], bounds_b.max[1]) - @max(bounds_a.min[1], bounds_b.min[1]);
                        const overlap_z = @min(bounds_a.max[2], bounds_b.max[2]) - @max(bounds_a.min[2], bounds_b.min[2]);
                        if (overlap_x <= 0 or overlap_y <= 0 or overlap_z <= 0) continue;

                        if (self.hooks.filter_contact) |filter_fn| {
                            if (self.hooks.context) |hctx| {
                                if (!filter_fn(hctx, ba.entity, bb.entity)) continue;
                            }
                        }

                        const is_sensor = bounds_a.is_sensor or bounds_b.is_sensor;
                        const col_a_ent = if (col_a.desc.entity.isValid()) col_a.desc.entity else ba.entity;
                        const col_b_ent = if (col_b.desc.entity.isValid()) col_b.desc.entity else bb.entity;
                        const sensor_ent = if (bounds_a.is_sensor) ba.entity else bb.entity;
                        const other_ent = if (bounds_a.is_sensor) bb.entity else ba.entity;
                        const sensor_col = if (bounds_a.is_sensor) col_a_ent else col_b_ent;
                        const other_col = if (bounds_a.is_sensor) col_b_ent else col_a_ent;
                        const info: ActivePairInfo = .{
                            .body_a = id_a,
                            .body_b = id_b,
                            .entity_a = if (is_sensor) sensor_ent else ba.entity,
                            .entity_b = if (is_sensor) other_ent else bb.entity,
                            .collider_entity_a = if (is_sensor) sensor_col else col_a_ent,
                            .collider_entity_b = if (is_sensor) other_col else col_b_ent,
                        };
                        const pkey: PairKey = .{ .collider_a = col_a.id, .collider_b = col_b.id, .is_sensor = is_sensor };
                        const first_this_step = !current_pairs.contains(pkey);
                        try current_pairs.put(self.allocator, pkey, info);

                        if (!is_sensor) {
                            if (ba.body_type == .dynamic and bb.body_type == .static) {
                                ba.pose.pos[1] += overlap_y;
                                if (ba.velocity.linear[1] < 0) ba.velocity.linear[1] = 0;
                            } else if (bb.body_type == .dynamic and ba.body_type == .static) {
                                bb.pose.pos[1] += overlap_y;
                                if (bb.velocity.linear[1] < 0) bb.velocity.linear[1] = 0;
                            }
                        }

                        if (first_this_step and !self.active_pairs.contains(pkey)) {
                            try self.pending_events.append(self.allocator, .{
                                .entity_a = info.entity_a,
                                .entity_b = info.entity_b,
                                .collider_entity_a = info.collider_entity_a,
                                .collider_entity_b = info.collider_entity_b,
                                .phase = .started,
                                .normal = .{ 0, 1, 0 },
                                .is_sensor = is_sensor,
                            });
                        }
                    }
                }
            }
        }

        // Emit ended events for separated pairs using recorded sensor/other entity order.
        var prev_it = self.active_pairs.iterator();
        while (prev_it.next()) |entry| {
            const pk = entry.key_ptr.*;
            if (!current_pairs.contains(pk)) {
                try self.pending_events.append(self.allocator, .{
                    .entity_a = entry.value_ptr.entity_a,
                    .entity_b = entry.value_ptr.entity_b,
                    .collider_entity_a = entry.value_ptr.collider_entity_a,
                    .collider_entity_b = entry.value_ptr.collider_entity_b,
                    .phase = .ended,
                    .is_sensor = pk.is_sensor,
                });
            }
        }

        self.active_pairs.clearRetainingCapacity();
        var cur_it = current_pairs.iterator();
        while (cur_it.next()) |entry| {
            try self.active_pairs.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
        }
    }

    fn intersectRayAabb(origin: [3]f32, dir: [3]f32, max_dist: f32, bmin: [3]f32, bmax: [3]f32) ?struct { dist: f32, normal: [3]f32 } {
        var tmin: f32 = 0.0;
        var tmax: f32 = max_dist;
        var hit_normal: [3]f32 = .{ 0, 1, 0 };

        inline for (0..3) |axis| {
            if (@abs(dir[axis]) < 1e-6) {
                if (origin[axis] < bmin[axis] or origin[axis] > bmax[axis]) return null;
            } else {
                const inv_d = 1.0 / dir[axis];
                var t1 = (bmin[axis] - origin[axis]) * inv_d;
                var t2 = (bmax[axis] - origin[axis]) * inv_d;
                var n: [3]f32 = .{ 0, 0, 0 };
                n[axis] = if (inv_d >= 0) -1.0 else 1.0;
                if (t1 > t2) {
                    const tmp = t1;
                    t1 = t2;
                    t2 = tmp;
                }
                if (t1 > tmin) {
                    tmin = t1;
                    hit_normal = n;
                }
                if (t2 < tmax) tmax = t2;
                if (tmin > tmax) return null;
            }
        }
        if (tmin < 0 or tmin > max_dist) return null;
        return .{ .dist = tmin, .normal = hit_normal };
    }

    fn cbRaycast(ctx: *anyopaque, desc: physics.RaycastDesc) ?physics.RaycastHit {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        var best: ?physics.RaycastHit = null;

        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| {
                if (std.meta.eql(ex, b.entity)) continue;
            }
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                const bounds = colliderBounds(b.*, col.*);
                if (!desc.filter.include_sensors and bounds.is_sensor) continue;
                if ((bounds.layers.memberships & desc.filter.layers) == 0) continue;

                if (intersectRayAabb(desc.origin, desc.direction, desc.max_distance, bounds.min, bounds.max)) |hit| {
                    if (best == null or hit.dist < best.?.distance) {
                        const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                        best = .{
                            .entity = b.entity,
                            .collider_entity = col_ent,
                            .distance = hit.dist,
                            .point = .{
                                desc.origin[0] + desc.direction[0] * hit.dist,
                                desc.origin[1] + desc.direction[1] * hit.dist,
                                desc.origin[2] + desc.direction[2] * hit.dist,
                            },
                            .normal = hit.normal,
                        };
                    }
                }
            }
        }
        return best;
    }

    fn cbRaycastAll(ctx: *anyopaque, desc: physics.RaycastDesc, out_hits: []physics.RaycastHit) physics.RaycastAllResult {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        var written: usize = 0;

        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| {
                if (std.meta.eql(ex, b.entity)) continue;
            }
            var best_hit: ?physics.RaycastHit = null;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                const bounds = colliderBounds(b.*, col.*);
                if (!desc.filter.include_sensors and bounds.is_sensor) continue;
                if ((bounds.layers.memberships & desc.filter.layers) == 0) continue;

                if (intersectRayAabb(desc.origin, desc.direction, desc.max_distance, bounds.min, bounds.max)) |hit| {
                    if (best_hit == null or hit.dist < best_hit.?.distance) {
                        const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                        best_hit = .{
                            .entity = b.entity,
                            .collider_entity = col_ent,
                            .distance = hit.dist,
                            .point = .{
                                desc.origin[0] + desc.direction[0] * hit.dist,
                                desc.origin[1] + desc.direction[1] * hit.dist,
                                desc.origin[2] + desc.direction[2] * hit.dist,
                            },
                            .normal = hit.normal,
                        };
                    }
                }
            }
            if (best_hit) |bh| {
                total += 1;
                if (out_hits.len > 0) {
                    if (written < out_hits.len) {
                        out_hits[written] = bh;
                        written += 1;
                        // Keep `out_hits[0..written]` sorted by ascending distance.
                        var k = written - 1;
                        while (k > 0 and out_hits[k].distance < out_hits[k - 1].distance) : (k -= 1) {
                            const tmp = out_hits[k - 1];
                            out_hits[k - 1] = out_hits[k];
                            out_hits[k] = tmp;
                        }
                    } else if (bh.distance < out_hits[written - 1].distance) {
                        out_hits[written - 1] = bh;
                        var k = written - 1;
                        while (k > 0 and out_hits[k].distance < out_hits[k - 1].distance) : (k -= 1) {
                            const tmp = out_hits[k - 1];
                            out_hits[k - 1] = out_hits[k];
                            out_hits[k] = tmp;
                        }
                    }
                }
            }
        }

        return .{
            .count = written,
            .truncated = total > out_hits.len,
        };
    }

    fn cbOverlapSphere(
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        const r2 = radius * radius;
        var total: usize = 0;
        var written: usize = 0;

        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (filter.exclude_entity) |ex| {
                if (std.meta.eql(ex, b.entity)) continue;
            }
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                const bounds = colliderBounds(b.*, col.*);
                if (!filter.include_sensors and bounds.is_sensor) continue;
                if ((bounds.layers.memberships & filter.layers) == 0) continue;

                var dist2: f32 = 0;
                inline for (0..3) |axis| {
                    const v = center[axis];
                    if (v < bounds.min[axis]) {
                        const d = bounds.min[axis] - v;
                        dist2 += d * d;
                    } else if (v > bounds.max[axis]) {
                        const d = v - bounds.max[axis];
                        dist2 += d * d;
                    }
                }
                if (dist2 <= r2) {
                    const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                    if (written < out_hits.len) {
                        out_hits[written] = .{ .entity = b.entity, .collider_entity = col_ent };
                        written += 1;
                    }
                    total += 1;
                    break;
                }
            }
        }
        return .{
            .count = written,
            .truncated = total > out_hits.len,
        };
    }

    fn cbDrainEvents(ctx: *anyopaque, out_events: []physics.CollisionEvent) usize {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const n = @min(self.pending_events.items.len, out_events.len);
        for (0..n) |i| out_events[i] = self.pending_events.items[i];
        if (n > 0) {
            const rem = self.pending_events.items.len - n;
            std.mem.copyForwards(physics.CollisionEvent, self.pending_events.items[0..rem], self.pending_events.items[n..]);
            self.pending_events.shrinkRetainingCapacity(rem);
        }
        return n;
    }

    fn cbSetHooks(ctx: *anyopaque, hooks: physics.PhysicsHooks) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        self.hooks = hooks;
    }

    fn cbCreateShape(ctx: *anyopaque, desc: physics.ShapeAssetDesc) anyerror!u64 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const id = self.next_shape_id;
        self.next_shape_id += 1;
        try self.shapes.put(self.allocator, id, desc);
        return id;
    }

    fn cbDestroyShape(ctx: *anyopaque, shape_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        _ = self.shapes.remove(shape_id);
    }

    fn cbSleep(ctx: *anyopaque, body_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.is_sleeping = true;
    }

    fn cbSleepChecked(ctx: *anyopaque, body_id: u64) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_sleep) {
            self.fail_next_sleep = false;
            return error.BackendFailed;
        }
        cbSleep(ctx, body_id);
    }

    fn cbWakeUp(ctx: *anyopaque, body_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.is_sleeping = false;
    }

    fn cbWakeUpChecked(ctx: *anyopaque, body_id: u64) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_wake_up) {
            self.fail_next_wake_up = false;
            return error.BackendFailed;
        }
        cbWakeUp(ctx, body_id);
    }

    fn cbIsSleeping(ctx: *anyopaque, body_id: u64) ?bool {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.is_sleeping else null;
    }

    fn cbGetBodyBounds(ctx: *anyopaque, body_id: u64) ?physics.Aabb {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        const b = self.bodies.get(body_id) orelse return null;
        var has_col = false;
        var out: physics.Aabb = .{};
        var cit = self.colliders.valueIterator();
        while (cit.next()) |col| {
            if (col.body_id != body_id) continue;
            const bounds = colliderBounds(b, col.*);
            if (!has_col) {
                out = .{ .min = bounds.min, .max = bounds.max };
                has_col = true;
            } else {
                inline for (0..3) |axis| {
                    out.min[axis] = @min(out.min[axis], bounds.min[axis]);
                    out.max[axis] = @max(out.max[axis], bounds.max[axis]);
                }
            }
        }
        return if (has_col) out else .{ .min = b.pose.pos, .max = b.pose.pos };
    }

    fn cbSetBodyEnabled(ctx: *anyopaque, body_id: u64, enabled: bool) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.is_enabled = enabled;
    }

    fn cbSetBodyEnabledChecked(ctx: *anyopaque, body_id: u64, enabled: bool) physics.capabilities.PhysicsError!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_set_body_enabled) {
            self.fail_next_set_body_enabled = false;
            return error.BackendFailed;
        }
        cbSetBodyEnabled(ctx, body_id, enabled);
    }

    fn cbGetBodyState(ctx: *anyopaque, body_id: u64) ?physics.BodyState {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        const b = self.bodies.get(body_id) orelse return null;
        return .{
            .pose = b.pose,
            .velocity = b.velocity,
            .is_sleeping = b.is_sleeping,
            .is_enabled = b.is_enabled,
        };
    }

    fn cbCreateJoint(ctx: *anyopaque, body_a_id: u64, body_b_id: u64, joint: physics.Joint) anyerror!u64 {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        const jid = self.next_joint_id;
        self.next_joint_id += 1;
        try self.joints.put(self.allocator, jid, .{ .body_a = body_a_id, .body_b = body_b_id, .joint = joint });
        return jid;
    }

    fn cbDestroyJoint(ctx: *anyopaque, joint_id: u64) void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        _ = self.joints.remove(joint_id);
    }

    fn cbUpdateJoint(ctx: *anyopaque, joint_id: u64, joint: physics.Joint) anyerror!void {
        const self: *MockBackend = @ptrCast(@alignCast(ctx));
        if (self.fail_next_update_joint) {
            self.fail_next_update_joint = false;
            return error.BackendFailed;
        }
        if (self.joints.getPtr(joint_id)) |j| j.joint = joint;
    }

    fn cbIsJointBroken(ctx: *anyopaque, joint_id: u64) ?bool {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        return if (self.joints.get(joint_id)) |j| j.broken else null;
    }

    fn cbDebugDraw(ctx: *anyopaque, out_lines: []physics.DebugLine) usize {
        const self: *const MockBackend = @ptrCast(@alignCast(ctx));
        var n: usize = 0;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (n >= out_lines.len) break;
            out_lines[n] = .{
                .start = b.pose.pos,
                .end = .{ b.pose.pos[0], b.pose.pos[1] + 1.0, b.pose.pos[2] },
            };
            n += 1;
        }
        return n;
    }

    const vtable_impl = physics.PhysicsBackendVTable{
        .capabilities = cbCapabilities,
        .create_body = cbCreateBody,
        .destroy_body = cbDestroyBody,
        .update_body = cbUpdateBody,
        .update_body_checked = cbUpdateBodyChecked,
        .create_collider = cbCreateCollider,
        .destroy_collider = cbDestroyCollider,
        .update_collider = cbUpdateCollider,
        .create_shape = cbCreateShape,
        .destroy_shape = cbDestroyShape,
        .set_pose = cbSetPose,
        .set_pose_checked = cbSetPoseChecked,
        .get_pose = cbGetPose,
        .set_velocity = cbSetVelocity,
        .set_velocity_checked = cbSetVelocityChecked,
        .get_velocity = cbGetVelocity,
        .apply_force = cbApplyForce,
        .apply_impulse = cbApplyImpulse,
        .sleep = cbSleep,
        .wake_up = cbWakeUp,
        .sleep_checked = cbSleepChecked,
        .wake_up_checked = cbWakeUpChecked,
        .is_sleeping = cbIsSleeping,
        .get_body_bounds = cbGetBodyBounds,
        .set_body_enabled = cbSetBodyEnabled,
        .set_body_enabled_checked = cbSetBodyEnabledChecked,
        .get_body_state = cbGetBodyState,
        .step = cbStep,
        .raycast = cbRaycast,
        .raycast_all = cbRaycastAll,
        .overlap_sphere = cbOverlapSphere,
        .create_joint = cbCreateJoint,
        .destroy_joint = cbDestroyJoint,
        .update_joint = cbUpdateJoint,
        .is_joint_broken = cbIsJointBroken,
        .drain_events = cbDrainEvents,
        .set_hooks = cbSetHooks,
        .debug_draw = cbDebugDraw,
    };
};
