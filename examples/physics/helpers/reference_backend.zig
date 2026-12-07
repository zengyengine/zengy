//! Lightweight reference physics backend used by `examples/physics/` headless test scenes.
//!
//! Demonstrates implementing `physics.PhysicsBackendVTable` purely from outside `src/physics/`
//! using only the public `engine` and `physics` contracts.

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
    locked_axes: physics.LockedAxes = .{},
    velocity: physics.Velocity = .{},
    force: [3]f32 = .{ 0, 0, 0 },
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

pub const ReferenceBackend = struct {
    allocator: std.mem.Allocator,
    next_body_id: u64 = 1,
    next_collider_id: u64 = 1,
    bodies: std.AutoHashMapUnmanaged(u64, BodyState) = .empty,
    colliders: std.AutoHashMapUnmanaged(u64, ColliderState) = .empty,
    active_pairs: std.AutoHashMapUnmanaged(PairKey, ActivePairInfo) = .empty,
    pending_events: std.ArrayList(physics.CollisionEvent) = .empty,

    pub fn init(allocator: std.mem.Allocator) ReferenceBackend {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *ReferenceBackend) void {
        self.bodies.deinit(self.allocator);
        self.colliders.deinit(self.allocator);
        self.active_pairs.deinit(self.allocator);
        self.pending_events.deinit(self.allocator);
    }

    pub fn vtable() *const physics.PhysicsBackendVTable {
        return &vtable_impl;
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
        restitution: f32,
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
            .restitution = col.desc.material.restitution,
            .is_sensor = col.desc.is_sensor,
        };
    }

    fn cbCapabilities(_: *anyopaque) physics.BackendCapabilities {
        return .{
            .rigid_bodies = true,
            .sensors = true,
            .raycast = true,
            .overlap = true,
            .collision_events = true,
        };
    }

    fn cbCreateBody(ctx: *anyopaque, desc: physics.BodyDesc) anyerror!u64 {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        var dead_cols: std.ArrayList(u64) = .empty;
        defer dead_cols.deinit(self.allocator);
        var it = self.colliders.valueIterator();
        while (it.next()) |col| {
            if (col.body_id == body_id) dead_cols.append(self.allocator, col.id) catch {};
        }
        for (dead_cols.items) |cid| _ = self.colliders.remove(cid);
    }

    fn cbUpdateBody(ctx: *anyopaque, body_id: u64, update: physics.BodyUpdate) void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.body_type = update.body_type;
            b.mass = if (update.mass_properties.mass > 0) update.mass_properties.mass else 1.0;
            b.gravity_scale = update.gravity_scale;
            b.linear_damping = update.linear_damping;
            b.locked_axes = update.locked_axes;
        }
    }

    fn cbCreateCollider(ctx: *anyopaque, body_id: u64, desc: physics.ColliderDesc) anyerror!u64 {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        _ = self.colliders.remove(collider_id);
    }

    fn cbSetPose(ctx: *anyopaque, body_id: u64, pose: physics.BodyPose) void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.pose = pose;
    }

    fn cbGetPose(ctx: *anyopaque, body_id: u64) ?physics.BodyPose {
        const self: *const ReferenceBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.pose else null;
    }

    fn cbSetVelocity(ctx: *anyopaque, body_id: u64, vel: physics.Velocity) void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.velocity = vel;
    }

    fn cbGetVelocity(ctx: *anyopaque, body_id: u64) ?physics.Velocity {
        const self: *const ReferenceBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.velocity else null;
    }

    fn cbApplyForce(ctx: *anyopaque, body_id: u64, force: [3]f32, _: [3]f32) void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.force[0] += force[0];
            b.force[1] += force[1];
            b.force[2] += force[2];
        }
    }

    fn cbApplyImpulse(ctx: *anyopaque, body_id: u64, impulse: [3]f32, _: [3]f32) void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            if (b.body_type != .dynamic) return;
            const inv_m = 1.0 / b.mass;
            b.velocity.linear[0] += impulse[0] * inv_m;
            b.velocity.linear[1] += impulse[1] * inv_m;
            b.velocity.linear[2] += impulse[2] * inv_m;
        }
    }

    fn cbStep(ctx: *anyopaque, dt: f32, gravity: [3]f32) anyerror!void {
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));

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
            b.velocity.linear[0] += (gravity[0] * b.gravity_scale + b.force[0] * inv_m) * dt;
            b.velocity.linear[1] += (gravity[1] * b.gravity_scale + b.force[1] * inv_m) * dt;
            b.velocity.linear[2] += (gravity[2] * b.gravity_scale + b.force[2] * inv_m) * dt;
            b.force = .{ 0, 0, 0 };

            const damp = @max(0.0, 1.0 - b.linear_damping * dt);
            b.velocity.linear[0] *= damp;
            b.velocity.linear[1] *= damp;
            b.velocity.linear[2] *= damp;

            if (!b.locked_axes.lock_translation_x) b.pose.pos[0] += b.velocity.linear[0] * dt else b.velocity.linear[0] = 0;
            if (!b.locked_axes.lock_translation_y) b.pose.pos[1] += b.velocity.linear[1] * dt else b.velocity.linear[1] = 0;
            if (!b.locked_axes.lock_translation_z) b.pose.pos[2] += b.velocity.linear[2] * dt else b.velocity.linear[2] = 0;
        }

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

                        const ox = @min(bounds_a.max[0], bounds_b.max[0]) - @max(bounds_a.min[0], bounds_b.min[0]);
                        const oy = @min(bounds_a.max[1], bounds_b.max[1]) - @max(bounds_a.min[1], bounds_b.min[1]);
                        const oz = @min(bounds_a.max[2], bounds_b.max[2]) - @max(bounds_a.min[2], bounds_b.min[2]);
                        if (ox <= 0 or oy <= 0 or oz <= 0) continue;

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

                        const restitution = @max(bounds_a.restitution, bounds_b.restitution);
                        if (!is_sensor) {
                            const a_immovable = ba.body_type == .static or ba.body_type == .kinematic;
                            const b_immovable = bb.body_type == .static or bb.body_type == .kinematic;
                            if (ba.body_type == .dynamic and b_immovable) {
                                if (!ba.locked_axes.lock_translation_y) {
                                    if (ba.pose.pos[1] >= bb.pose.pos[1]) {
                                        ba.pose.pos[1] += oy;
                                        if (ba.velocity.linear[1] < 0) {
                                            ba.velocity.linear[1] = if (restitution > 0.05) -ba.velocity.linear[1] * restitution else 0;
                                        }
                                    } else {
                                        ba.pose.pos[1] -= oy;
                                        if (ba.velocity.linear[1] > 0) ba.velocity.linear[1] = 0;
                                    }
                                }
                            } else if (bb.body_type == .dynamic and a_immovable) {
                                if (!bb.locked_axes.lock_translation_y) {
                                    if (bb.pose.pos[1] >= ba.pose.pos[1]) {
                                        bb.pose.pos[1] += oy;
                                        if (bb.velocity.linear[1] < 0) {
                                            bb.velocity.linear[1] = if (restitution > 0.05) -bb.velocity.linear[1] * restitution else 0;
                                        }
                                    } else {
                                        bb.pose.pos[1] -= oy;
                                        if (bb.velocity.linear[1] > 0) bb.velocity.linear[1] = 0;
                                    }
                                }
                            } else if (ba.body_type == .dynamic and bb.body_type == .dynamic) {
                                // Simple vertical stacking resolution between dynamic boxes.
                                if (ba.pose.pos[1] >= bb.pose.pos[1]) {
                                    if (!ba.locked_axes.lock_translation_y) ba.pose.pos[1] += oy;
                                    if (ba.velocity.linear[1] < bb.velocity.linear[1]) {
                                        ba.velocity.linear[1] = bb.velocity.linear[1];
                                    }
                                } else {
                                    if (!bb.locked_axes.lock_translation_y) bb.pose.pos[1] += oy;
                                    if (bb.velocity.linear[1] < ba.velocity.linear[1]) {
                                        bb.velocity.linear[1] = ba.velocity.linear[1];
                                    }
                                }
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
        while (cur_it.next()) |entry| try self.active_pairs.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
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
        const self: *const ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        const self: *const ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        const self: *const ReferenceBackend = @ptrCast(@alignCast(ctx));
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
        const self: *ReferenceBackend = @ptrCast(@alignCast(ctx));
        const n = @min(self.pending_events.items.len, out_events.len);
        for (0..n) |i| out_events[i] = self.pending_events.items[i];
        if (n > 0) {
            const rem = self.pending_events.items.len - n;
            std.mem.copyForwards(physics.CollisionEvent, self.pending_events.items[0..rem], self.pending_events.items[n..]);
            self.pending_events.shrinkRetainingCapacity(rem);
        }
        return n;
    }

    const vtable_impl = physics.PhysicsBackendVTable{
        .capabilities = cbCapabilities,
        .create_body = cbCreateBody,
        .destroy_body = cbDestroyBody,
        .update_body = cbUpdateBody,
        .create_collider = cbCreateCollider,
        .destroy_collider = cbDestroyCollider,
        .set_pose = cbSetPose,
        .get_pose = cbGetPose,
        .set_velocity = cbSetVelocity,
        .get_velocity = cbGetVelocity,
        .apply_force = cbApplyForce,
        .apply_impulse = cbApplyImpulse,
        .step = cbStep,
        .raycast = cbRaycast,
        .raycast_all = cbRaycastAll,
        .overlap_sphere = cbOverlapSphere,
        .drain_events = cbDrainEvents,
    };
};
