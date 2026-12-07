//! Phase 3 & 4 Physics Extension SDK & Gameplay Acceptance Criteria Tests.
//!
//! Exercises:
//! - C11 ABI struct layout parity (`include/zengy_physics.h` vs `physics.cabi`)
//! - Reusable conformance suite against `ReferenceBackend`, `TemplateBackend`, and `AcceptanceBackend`
//! - Gameplay acceptance plugins using ONLY public `physics` / `physics_sdk` / `engine` APIs:
//!   1. Explosion Plugin (`overlapSphere` + `applyEntityImpulse`)
//!   2. Hitbox Plugin (multiple sensors + colliders via `ColliderOf`)
//!   3. Character Controller Plugin (`shapeCast`)
//!   4. Physical Door Plugin (`Joint` `.hinge` with limits & motor)
//!   5. Buoyancy Plugin (`applyEntityForceAtPoint` at multiple hull points)
//!   6. Contact Modification Plugin (`ContactSettings`: one-way platform, conveyor, bouncy/ice)
//!   7. Custom Backend Plugin (`TemplateBackend` from `native_backend.zig`)
//!   8. Native Extension Plugin (`registerExtension` / `getExtension` with safe ownership)
//!   9. Dynamic Consumer Plugin (`c_consumer_plugin.c` via `PluginHost` + `ZengyPhysicsApi`)
//!  10. Dynamic Backend Template (`dynamic_backend.c` via `PluginHost` + `engine.physics.backend/6`)
//!  11. Backend Portability (same gameplay plugin on `ReferenceBackend` and `TemplateBackend`)
//!  12. Debug Draw Verification (`collectDebugLines`)

const std = @import("std");
const testing = std.testing;
const builtin = @import("builtin");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const physics_sdk = @import("physics_sdk");
const conformance = @import("physics_conformance");
const TemplateBackend = @import("physics_native_template").TemplateBackend;
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;
const c_phys = @import("c_physics_abi");

// =================================================================================================
// Full-Featured Acceptance Backend (used to test all optional capabilities end-to-end)
// =================================================================================================

const AccBody = struct {
    id: u64,
    entity: engine.EntityHandle,
    pose: physics.BodyPose,
    body_type: physics.RigidBodyType,
    mass: f32,
    gravity_scale: f32,
    linear_damping: f32,
    velocity: physics.Velocity = .{},
    force: [3]f32 = .{ 0, 0, 0 },
    torque: [3]f32 = .{ 0, 0, 0 },
    sleeping: bool = false,
    enabled: bool = true,
};

const AccCollider = struct {
    id: u64,
    body_id: u64,
    desc: physics.ColliderDesc,
};

const AccJoint = struct {
    id: u64,
    body_a: u64,
    body_b: u64,
    joint: physics.components.Joint,
    angle: f32 = 0.0,
    broken: bool = false,
};

const AccPairKey = struct {
    col_a: u64,
    col_b: u64,
    is_sensor: bool,
};

const AccPairInfo = struct {
    entity_a: engine.EntityHandle,
    entity_b: engine.EntityHandle,
    col_entity_a: engine.EntityHandle,
    col_entity_b: engine.EntityHandle,
};

const AcceptanceBackend = struct {
    allocator: std.mem.Allocator,
    next_body_id: u64 = 1,
    next_col_id: u64 = 1,
    next_joint_id: u64 = 1,
    bodies: std.AutoHashMapUnmanaged(u64, AccBody) = .empty,
    colliders: std.AutoHashMapUnmanaged(u64, AccCollider) = .empty,
    joints: std.AutoHashMapUnmanaged(u64, AccJoint) = .empty,
    active_pairs: std.AutoHashMapUnmanaged(AccPairKey, AccPairInfo) = .empty,
    pending_events: std.ArrayList(physics.CollisionEvent) = .empty,
    hooks: physics.PhysicsHooks = .{},

    fn init(allocator: std.mem.Allocator) AcceptanceBackend {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *AcceptanceBackend) void {
        self.bodies.deinit(self.allocator);
        self.colliders.deinit(self.allocator);
        self.joints.deinit(self.allocator);
        self.active_pairs.deinit(self.allocator);
        self.pending_events.deinit(self.allocator);
    }

    fn vtable() *const physics.PhysicsBackendVTable {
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

    fn colBounds(b: AccBody, c: AccCollider) struct { min: [3]f32, max: [3]f32 } {
        const he = halfExtents(c.desc.shape);
        const center = [3]f32{
            b.pose.pos[0] + c.desc.local_translation[0],
            b.pose.pos[1] + c.desc.local_translation[1],
            b.pose.pos[2] + c.desc.local_translation[2],
        };
        return .{
            .min = .{ center[0] - he[0], center[1] - he[1], center[2] - he[2] },
            .max = .{ center[0] + he[0], center[1] + he[1], center[2] + he[2] },
        };
    }

    fn cbCapabilities(_: *anyopaque) physics.BackendCapabilities {
        return .{
            .rigid_bodies = true,
            .multiple_colliders = true,
            .sensors = true,
            .sleeping = true,
            .raycast = true,
            .raycast_all = true,
            .shape_cast = true,
            .shape_cast_all = true,
            .overlap = true,
            .closest_point = true,
            .intersects = true,
            .collision_events = true,
            .sensor_events = true,
            .contact_hooks = true,
            .contact_modification = true,
            .contact_mod_friction = true,
            .contact_mod_restitution = true,
            .contact_mod_surface_velocity = true,
            .joints = true,
            .point_forces = true,
            .body_bounds = true,
            .debug_draw = true,
        };
    }

    fn cbCreateBody(ctx: *anyopaque, desc: physics.BodyDesc) anyerror!u64 {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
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
            .sleeping = desc.body.start_asleep,
        });
        if (desc.initial_collider) |ic| {
            _ = try cbCreateCollider(ctx, id, ic);
        }
        return id;
    }

    fn cbDestroyBody(ctx: *anyopaque, body_id: u64) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        _ = self.bodies.remove(body_id);
        var dead: std.ArrayList(u64) = .empty;
        defer dead.deinit(self.allocator);
        var cit = self.colliders.valueIterator();
        while (cit.next()) |col| {
            if (col.body_id == body_id) dead.append(self.allocator, col.id) catch {};
        }
        for (dead.items) |cid| _ = self.colliders.remove(cid);
    }

    fn cbCreateCollider(ctx: *anyopaque, body_id: u64, desc: physics.ColliderDesc) anyerror!u64 {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (!self.bodies.contains(body_id)) return error.InvalidBodyHandle;
        const cid = self.next_col_id;
        self.next_col_id += 1;
        try self.colliders.put(self.allocator, cid, .{
            .id = cid,
            .body_id = body_id,
            .desc = desc,
        });
        return cid;
    }

    fn cbDestroyCollider(ctx: *anyopaque, collider_id: u64) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        _ = self.colliders.remove(collider_id);
    }

    fn cbSetPose(ctx: *anyopaque, body_id: u64, pose: physics.BodyPose) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.pose = pose;
    }

    fn cbGetPose(ctx: *anyopaque, body_id: u64) ?physics.BodyPose {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.pose else null;
    }

    fn cbSetVelocity(ctx: *anyopaque, body_id: u64, vel: physics.Velocity) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.velocity = vel;
            b.sleeping = false;
        }
    }

    fn cbGetVelocity(ctx: *anyopaque, body_id: u64) ?physics.Velocity {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.velocity else null;
    }

    fn cbApplyForce(ctx: *anyopaque, body_id: u64, force: [3]f32, torque: [3]f32) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.force[0] += force[0];
            b.force[1] += force[1];
            b.force[2] += force[2];
            b.torque[0] += torque[0];
            b.torque[1] += torque[1];
            b.torque[2] += torque[2];
            b.sleeping = false;
        }
    }

    fn cbApplyImpulse(ctx: *anyopaque, body_id: u64, impulse: [3]f32, _: [3]f32) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            if (b.body_type != .dynamic) return;
            const inv_m = 1.0 / b.mass;
            b.velocity.linear[0] += impulse[0] * inv_m;
            b.velocity.linear[1] += impulse[1] * inv_m;
            b.velocity.linear[2] += impulse[2] * inv_m;
            b.sleeping = false;
        }
    }

    fn cbApplyForceAtPoint(ctx: *anyopaque, body_id: u64, force: [3]f32, point: [3]f32) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.force[0] += force[0];
            b.force[1] += force[1];
            b.force[2] += force[2];
            const rx = point[0] - b.pose.pos[0];
            const ry = point[1] - b.pose.pos[1];
            const rz = point[2] - b.pose.pos[2];
            b.torque[0] += ry * force[2] - rz * force[1];
            b.torque[1] += rz * force[0] - rx * force[2];
            b.torque[2] += rx * force[1] - ry * force[0];
            b.sleeping = false;
        }
    }

    fn cbApplyImpulseAtPoint(ctx: *anyopaque, body_id: u64, impulse: [3]f32, point: [3]f32) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            if (b.body_type != .dynamic) return;
            const inv_m = 1.0 / b.mass;
            b.velocity.linear[0] += impulse[0] * inv_m;
            b.velocity.linear[1] += impulse[1] * inv_m;
            b.velocity.linear[2] += impulse[2] * inv_m;
            const rx = point[0] - b.pose.pos[0];
            const ry = point[1] - b.pose.pos[1];
            const rz = point[2] - b.pose.pos[2];
            b.velocity.angular[0] += (ry * impulse[2] - rz * impulse[1]) * inv_m;
            b.velocity.angular[1] += (rz * impulse[0] - rx * impulse[2]) * inv_m;
            b.velocity.angular[2] += (rx * impulse[1] - ry * impulse[0]) * inv_m;
            b.sleeping = false;
        }
    }

    fn cbGetPointVelocity(ctx: *anyopaque, body_id: u64, point: [3]f32) ?[3]f32 {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const b = self.bodies.get(body_id) orelse return null;
        const rx = point[0] - b.pose.pos[0];
        const ry = point[1] - b.pose.pos[1];
        const rz = point[2] - b.pose.pos[2];
        return .{
            b.velocity.linear[0] + (b.velocity.angular[1] * rz - b.velocity.angular[2] * ry),
            b.velocity.linear[1] + (b.velocity.angular[2] * rx - b.velocity.angular[0] * rz),
            b.velocity.linear[2] + (b.velocity.angular[0] * ry - b.velocity.angular[1] * rx),
        };
    }

    fn cbSleep(ctx: *anyopaque, body_id: u64) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.sleeping = true;
    }

    fn cbWakeUp(ctx: *anyopaque, body_id: u64) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.sleeping = false;
    }

    fn cbIsSleeping(ctx: *anyopaque, body_id: u64) ?bool {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.sleeping else null;
    }

    fn cbGetBodyBounds(ctx: *anyopaque, body_id: u64) ?physics.Aabb {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const b = self.bodies.get(body_id) orelse return null;
        var has = false;
        var out: physics.Aabb = .{};
        var cit = self.colliders.valueIterator();
        while (cit.next()) |col| {
            if (col.body_id != body_id) continue;
            const cb = colBounds(b, col.*);
            if (!has) {
                out = .{ .min = cb.min, .max = cb.max };
                has = true;
            } else {
                inline for (0..3) |i| {
                    out.min[i] = @min(out.min[i], cb.min[i]);
                    out.max[i] = @max(out.max[i], cb.max[i]);
                }
            }
        }
        return if (has) out else .{ .min = b.pose.pos, .max = b.pose.pos };
    }

    fn cbCreateJoint(ctx: *anyopaque, body_a_id: u64, body_b_id: u64, joint: physics.components.Joint) anyerror!u64 {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const id = self.next_joint_id;
        self.next_joint_id += 1;
        try self.joints.put(self.allocator, id, .{
            .id = id,
            .body_a = body_a_id,
            .body_b = body_b_id,
            .joint = joint,
        });
        return id;
    }

    fn cbDestroyJoint(ctx: *anyopaque, joint_id: u64) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        _ = self.joints.remove(joint_id);
    }

    fn cbIsJointBroken(ctx: *anyopaque, joint_id: u64) ?bool {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        return if (self.joints.get(joint_id)) |j| j.broken else null;
    }

    fn cbSetHooks(ctx: *anyopaque, hooks: physics.PhysicsHooks) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        self.hooks = hooks;
    }

    fn cbStep(ctx: *anyopaque, dt: f32, gravity: [3]f32) anyerror!void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));

        // 1. Integrate bodies.
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (!b.enabled or b.sleeping) continue;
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
            b.velocity.angular[0] += b.torque[0] * inv_m * dt;
            b.velocity.angular[1] += b.torque[1] * inv_m * dt;
            b.velocity.angular[2] += b.torque[2] * inv_m * dt;
            b.force = .{ 0, 0, 0 };
            b.torque = .{ 0, 0, 0 };

            const damp = @max(0.0, 1.0 - b.linear_damping * dt);
            b.velocity.linear[0] *= damp;
            b.velocity.linear[1] *= damp;
            b.velocity.linear[2] *= damp;

            b.pose.pos[0] += b.velocity.linear[0] * dt;
            b.pose.pos[1] += b.velocity.linear[1] * dt;
            b.pose.pos[2] += b.velocity.linear[2] * dt;
        }

        // 2. Drive hinge joints with motors & limits.
        var jit = self.joints.valueIterator();
        while (jit.next()) |j| {
            switch (j.joint.kind) {
                .hinge => |h| {
                    if (h.motor) |m| {
                        if (m.enabled) {
                            j.angle += m.target_velocity * dt;
                            if (h.limits) |lim| {
                                j.angle = std.math.clamp(j.angle, lim.min, lim.max);
                            }
                            if (self.bodies.getPtr(j.body_b)) |bb| {
                                if (bb.body_type == .dynamic) {
                                    bb.pose.rot = physics.eulerToQuat(.{ 0, j.angle, 0 });
                                }
                            }
                        }
                    }
                },
                else => {},
            }
        }

        // 3. Pairwise collision detection + contact modification hooks + events.
        var ids: std.ArrayList(u64) = .empty;
        defer ids.deinit(self.allocator);
        var kit = self.bodies.keyIterator();
        while (kit.next()) |k| try ids.append(self.allocator, k.*);
        std.mem.sort(u64, ids.items, {}, std.sort.asc(u64));

        var current_pairs: std.AutoHashMapUnmanaged(AccPairKey, AccPairInfo) = .empty;
        defer current_pairs.deinit(self.allocator);

        for (ids.items, 0..) |id_a, i| {
            for (ids.items[i + 1 ..]) |id_b| {
                const ba = self.bodies.getPtr(id_a) orelse continue;
                const bb = self.bodies.getPtr(id_b) orelse continue;
                if (ba.body_type == .static and bb.body_type == .static) continue;

                var cit_a = self.colliders.valueIterator();
                while (cit_a.next()) |col_a| {
                    if (col_a.body_id != id_a) continue;
                    const ba_bounds = colBounds(ba.*, col_a.*);

                    var cit_b = self.colliders.valueIterator();
                    while (cit_b.next()) |col_b| {
                        if (col_b.body_id != id_b) continue;
                        const bb_bounds = colBounds(bb.*, col_b.*);
                        if (!physics.CollisionLayers.interacts(col_a.desc.layers, col_b.desc.layers)) continue;

                        const ox = @min(ba_bounds.max[0], bb_bounds.max[0]) - @max(ba_bounds.min[0], bb_bounds.min[0]);
                        const oy = @min(ba_bounds.max[1], bb_bounds.max[1]) - @max(ba_bounds.min[1], bb_bounds.min[1]);
                        const oz = @min(ba_bounds.max[2], bb_bounds.max[2]) - @max(ba_bounds.min[2], bb_bounds.min[2]);
                        if (ox <= 0 or oy <= 0 or oz <= 0) continue;

                        if (self.hooks.filter_contact) |fc| {
                            if (self.hooks.context) |hctx| {
                                if (!fc(hctx, ba.entity, bb.entity)) continue;
                            }
                        }

                        var settings: physics.ContactSettings = .{
                            .friction = 0.5 * (col_a.desc.material.friction + col_b.desc.material.friction),
                            .restitution = @max(col_a.desc.material.restitution, col_b.desc.material.restitution),
                            .is_sensor = col_a.desc.is_sensor or col_b.desc.is_sensor,
                            .enabled = true,
                        };
                        const col_a_ent = if (col_a.desc.entity.isValid()) col_a.desc.entity else ba.entity;
                        const col_b_ent = if (col_b.desc.entity.isValid()) col_b.desc.entity else bb.entity;

                        if (self.hooks.modify_contact_settings) |mcs| {
                            if (self.hooks.context) |hctx| {
                                const info: physics.ContactModInfo = .{
                                    .entity_a = ba.entity,
                                    .entity_b = bb.entity,
                                    .collider_entity_a = col_a_ent,
                                    .collider_entity_b = col_b_ent,
                                    .normal = .{ 0, 1, 0 },
                                    .penetration_depth = oy,
                                    .is_sensor = settings.is_sensor,
                                };
                                mcs(hctx, &info, &settings);
                            }
                        }
                        if (!settings.enabled) continue;

                        const is_sensor = settings.is_sensor;
                        const sensor_ent = if (col_a.desc.is_sensor) ba.entity else bb.entity;
                        const other_ent = if (col_a.desc.is_sensor) bb.entity else ba.entity;
                        const sensor_col = if (col_a.desc.is_sensor) col_a_ent else col_b_ent;
                        const other_col = if (col_a.desc.is_sensor) col_b_ent else col_a_ent;

                        const pinfo: AccPairInfo = .{
                            .entity_a = if (is_sensor) sensor_ent else ba.entity,
                            .entity_b = if (is_sensor) other_ent else bb.entity,
                            .col_entity_a = if (is_sensor) sensor_col else col_a_ent,
                            .col_entity_b = if (is_sensor) other_col else col_b_ent,
                        };
                        const pkey: AccPairKey = .{ .col_a = col_a.id, .col_b = col_b.id, .is_sensor = is_sensor };
                        const first_this_step = !current_pairs.contains(pkey);
                        try current_pairs.put(self.allocator, pkey, pinfo);

                        if (!is_sensor) {
                            const a_immov = ba.body_type != .dynamic;
                            const b_immov = bb.body_type != .dynamic;
                            if (ba.body_type == .dynamic and b_immov) {
                                resolveDynamicStatic(ba, bb, oy, settings);
                            } else if (bb.body_type == .dynamic and a_immov) {
                                resolveDynamicStatic(bb, ba, oy, settings);
                            }
                        }

                        if (first_this_step and !self.active_pairs.contains(pkey)) {
                            try self.pending_events.append(self.allocator, .{
                                .entity_a = pinfo.entity_a,
                                .entity_b = pinfo.entity_b,
                                .collider_entity_a = pinfo.col_entity_a,
                                .collider_entity_b = pinfo.col_entity_b,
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
                    .collider_entity_a = entry.value_ptr.col_entity_a,
                    .collider_entity_b = entry.value_ptr.col_entity_b,
                    .phase = .ended,
                    .is_sensor = pk.is_sensor,
                });
            }
        }
        self.active_pairs.clearRetainingCapacity();
        var cur_it = current_pairs.iterator();
        while (cur_it.next()) |entry| try self.active_pairs.put(self.allocator, entry.key_ptr.*, entry.value_ptr.*);
    }

    fn resolveDynamicStatic(dyn: *AccBody, stat: *AccBody, oy: f32, settings: physics.ContactSettings) void {
        if (dyn.pose.pos[1] >= stat.pose.pos[1]) {
            dyn.pose.pos[1] += oy;
            if (dyn.velocity.linear[1] < 0) {
                dyn.velocity.linear[1] = if (settings.restitution > 0.05) -dyn.velocity.linear[1] * settings.restitution else 0;
            }
            if (settings.surface_velocity[0] != 0 or settings.surface_velocity[2] != 0) {
                dyn.velocity.linear[0] = settings.surface_velocity[0];
                dyn.velocity.linear[2] = settings.surface_velocity[2];
            } else {
                const keep = @max(0.0, 1.0 - settings.friction * 0.2);
                dyn.velocity.linear[0] *= keep;
                dyn.velocity.linear[2] *= keep;
            }
        } else {
            dyn.pose.pos[1] -= oy;
            if (dyn.velocity.linear[1] > 0) dyn.velocity.linear[1] = 0;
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
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        var best: ?physics.RaycastHit = null;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| if (std.meta.eql(ex, b.entity)) continue;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                if (!desc.filter.include_sensors and col.desc.is_sensor) continue;
                if ((col.desc.layers.memberships & desc.filter.layers) == 0) continue;
                const bounds = colBounds(b.*, col.*);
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
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        var total: usize = 0;
        var written: usize = 0;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| if (std.meta.eql(ex, b.entity)) continue;
            var best_b: ?physics.RaycastHit = null;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                if (!desc.filter.include_sensors and col.desc.is_sensor) continue;
                if ((col.desc.layers.memberships & desc.filter.layers) == 0) continue;
                const bounds = colBounds(b.*, col.*);
                if (intersectRayAabb(desc.origin, desc.direction, desc.max_distance, bounds.min, bounds.max)) |hit| {
                    if (best_b == null or hit.dist < best_b.?.distance) {
                        const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                        best_b = .{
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
            if (best_b) |bh| {
                total += 1;
                if (written < out_hits.len) {
                    out_hits[written] = bh;
                    written += 1;
                    var k = written - 1;
                    while (k > 0 and out_hits[k].distance < out_hits[k - 1].distance) : (k -= 1) {
                        const tmp = out_hits[k - 1];
                        out_hits[k - 1] = out_hits[k];
                        out_hits[k] = tmp;
                    }
                }
            }
        }
        return .{ .count = written, .truncated = total > out_hits.len };
    }

    fn cbShapeCast(ctx: *anyopaque, desc: physics.ShapeCastDesc) ?physics.ShapeCastHit {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const cast_he = halfExtents(desc.shape);
        var best: ?physics.ShapeCastHit = null;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| if (std.meta.eql(ex, b.entity)) continue;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                if (!desc.filter.include_sensors and col.desc.is_sensor) continue;
                if ((col.desc.layers.memberships & desc.filter.layers) == 0) continue;
                const bounds = colBounds(b.*, col.*);
                // Minkowski sum AABB for swept shape cast.
                const mmin = [3]f32{ bounds.min[0] - cast_he[0], bounds.min[1] - cast_he[1], bounds.min[2] - cast_he[2] };
                const mmax = [3]f32{ bounds.max[0] + cast_he[0], bounds.max[1] + cast_he[1], bounds.max[2] + cast_he[2] };
                if (intersectRayAabb(desc.origin, desc.direction, desc.max_distance, mmin, mmax)) |hit| {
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

    fn cbShapeCastAll(ctx: *anyopaque, desc: physics.ShapeCastDesc, out_hits: []physics.ShapeCastHit) physics.ShapeCastAllResult {
        if (cbShapeCast(ctx, desc)) |h| {
            if (out_hits.len > 0) {
                out_hits[0] = h;
                return .{ .count = 1, .truncated = false };
            }
            return .{ .count = 0, .truncated = true };
        }
        return .{ .count = 0, .truncated = false };
    }

    fn cbOverlapBox(
        ctx: *anyopaque,
        center: [3]f32,
        half_extents: [3]f32,
        _: [4]f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const qmin = [3]f32{ center[0] - half_extents[0], center[1] - half_extents[1], center[2] - half_extents[2] };
        const qmax = [3]f32{ center[0] + half_extents[0], center[1] + half_extents[1], center[2] + half_extents[2] };
        var total: usize = 0;
        var written: usize = 0;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (filter.exclude_entity) |ex| if (std.meta.eql(ex, b.entity)) continue;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                if (!filter.include_sensors and col.desc.is_sensor) continue;
                if ((col.desc.layers.memberships & filter.layers) == 0) continue;
                const bounds = colBounds(b.*, col.*);
                if (qmax[0] >= bounds.min[0] and qmin[0] <= bounds.max[0] and
                    qmax[1] >= bounds.min[1] and qmin[1] <= bounds.max[1] and
                    qmax[2] >= bounds.min[2] and qmin[2] <= bounds.max[2])
                {
                    if (written < out_hits.len) {
                        const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                        out_hits[written] = .{ .entity = b.entity, .collider_entity = col_ent };
                        written += 1;
                    }
                    total += 1;
                    break;
                }
            }
        }
        return .{ .count = written, .truncated = total > out_hits.len };
    }

    fn cbOverlapSphere(
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        return cbOverlapBox(ctx, center, .{ radius, radius, radius }, .{ 0, 0, 0, 1 }, filter, out_hits);
    }

    fn cbOverlapCapsule(
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        half_height: f32,
        rot: [4]f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        return cbOverlapBox(ctx, center, .{ radius, half_height + radius, radius }, rot, filter, out_hits);
    }

    fn cbClosestPoint(
        ctx: *anyopaque,
        point: [3]f32,
        max_distance: f32,
        filter: physics.QueryFilter,
    ) ?physics.ClosestPointResult {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        var best: ?physics.ClosestPointResult = null;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (filter.exclude_entity) |ex| if (std.meta.eql(ex, b.entity)) continue;
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                if (!filter.include_sensors and col.desc.is_sensor) continue;
                const bounds = colBounds(b.*, col.*);
                var cp: [3]f32 = undefined;
                var d2: f32 = 0;
                inline for (0..3) |axis| {
                    cp[axis] = std.math.clamp(point[axis], bounds.min[axis], bounds.max[axis]);
                    const diff = point[axis] - cp[axis];
                    d2 += diff * diff;
                }
                const dist = @sqrt(d2);
                if (dist <= max_distance and (best == null or dist < best.?.distance)) {
                    const col_ent = if (col.desc.entity.isValid()) col.desc.entity else b.entity;
                    best = .{
                        .entity = b.entity,
                        .collider_entity = col_ent,
                        .point = cp,
                        .normal = .{ 0, 1, 0 },
                        .distance = dist,
                        .is_inside = dist == 0,
                    };
                }
            }
        }
        return best;
    }

    fn cbIntersects(
        ctx: *anyopaque,
        shape: physics.ColliderShape,
        transform: physics.ShapeTransform,
        filter: physics.QueryFilter,
    ) bool {
        var hits: [1]physics.OverlapHit = undefined;
        const he = halfExtents(shape);
        return cbOverlapBox(ctx, transform.position, he, transform.rotation, filter, &hits).count > 0;
    }

    fn cbDrainEvents(ctx: *anyopaque, out_events: []physics.CollisionEvent) usize {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const n = @min(self.pending_events.items.len, out_events.len);
        for (0..n) |i| out_events[i] = self.pending_events.items[i];
        if (n > 0) {
            const rem = self.pending_events.items.len - n;
            std.mem.copyForwards(physics.CollisionEvent, self.pending_events.items[0..rem], self.pending_events.items[n..]);
            self.pending_events.shrinkRetainingCapacity(rem);
        }
        return n;
    }

    fn cbClearEvents(ctx: *anyopaque) usize {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        const count = self.pending_events.items.len;
        self.pending_events.clearRetainingCapacity();
        return count;
    }

    fn cbDebugDraw(ctx: *anyopaque, out_lines: []physics.DebugLine) usize {
        const self: *const AcceptanceBackend = @ptrCast(@alignCast(ctx));
        var written: usize = 0;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            var cit = self.colliders.valueIterator();
            while (cit.next()) |col| {
                if (col.body_id != b.id) continue;
                const bounds = colBounds(b.*, col.*);
                if (written < out_lines.len) {
                    out_lines[written] = .{
                        .start = bounds.min,
                        .end = bounds.max,
                        .color = .{ 0, 1, 0, 1 },
                    };
                    written += 1;
                }
            }
        }
        return written;
    }

    fn cbApplyTorque(ctx: *anyopaque, body_id: u64, torque: [3]f32) void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.velocity.angular[0] += torque[0] * 0.01;
            b.velocity.angular[1] += torque[1] * 0.01;
            b.velocity.angular[2] += torque[2] * 0.01;
        }
    }

    fn cbUpdateJoint(ctx: *anyopaque, joint_id: u64, joint: physics.Joint) anyerror!void {
        const self: *AcceptanceBackend = @ptrCast(@alignCast(ctx));
        if (self.joints.getPtr(joint_id)) |j| {
            j.joint = joint;
        }
    }

    const vtable_impl = physics.PhysicsBackendVTable{
        .capabilities = cbCapabilities,
        .create_body = cbCreateBody,
        .destroy_body = cbDestroyBody,
        .create_collider = cbCreateCollider,
        .destroy_collider = cbDestroyCollider,
        .set_pose = cbSetPose,
        .get_pose = cbGetPose,
        .set_velocity = cbSetVelocity,
        .get_velocity = cbGetVelocity,
        .apply_force = cbApplyForce,
        .apply_impulse = cbApplyImpulse,
        .apply_force_at_point = cbApplyForceAtPoint,
        .apply_impulse_at_point = cbApplyImpulseAtPoint,
        .apply_torque = cbApplyTorque,
        .get_point_velocity = cbGetPointVelocity,
        .sleep = cbSleep,
        .wake_up = cbWakeUp,
        .is_sleeping = cbIsSleeping,
        .get_body_bounds = cbGetBodyBounds,
        .step = cbStep,
        .raycast = cbRaycast,
        .raycast_all = cbRaycastAll,
        .shape_cast = cbShapeCast,
        .shape_cast_all = cbShapeCastAll,
        .overlap_sphere = cbOverlapSphere,
        .overlap_box = cbOverlapBox,
        .overlap_capsule = cbOverlapCapsule,
        .closest_point = cbClosestPoint,
        .intersects = cbIntersects,
        .create_joint = cbCreateJoint,
        .destroy_joint = cbDestroyJoint,
        .update_joint = cbUpdateJoint,
        .is_joint_broken = cbIsJointBroken,
        .drain_events = cbDrainEvents,
        .clear_events = cbClearEvents,
        .set_hooks = cbSetHooks,
        .debug_draw = cbDebugDraw,
    };
};

// =================================================================================================
// Tests
// =================================================================================================

test "C11 ABI struct layout parity: include/zengy_physics.h vs physics.cabi" {
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsConfig)), @sizeOf(physics.cabi.Config));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsTransform)), @sizeOf(physics.cabi.Transform));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsAabb)), @sizeOf(physics.cabi.Aabb));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsVelocity)), @sizeOf(physics.cabi.Velocity));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsBodyState)), @sizeOf(physics.cabi.BodyState));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsDebugLine)), @sizeOf(physics.cabi.DebugLine));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsShapeDesc)), @sizeOf(physics.cabi.ShapeDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsShapeAssetDesc)), @sizeOf(physics.cabi.ShapeAssetDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsColliderDesc)), @sizeOf(physics.cabi.ColliderDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsColliderUpdate)), @sizeOf(physics.cabi.ColliderUpdate));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsBodyDesc)), @sizeOf(physics.cabi.BodyDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsBodyUpdate)), @sizeOf(physics.cabi.BodyUpdate));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsQueryFilter)), @sizeOf(physics.cabi.QueryFilter));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsRaycastDesc)), @sizeOf(physics.cabi.RaycastDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsRaycastHit)), @sizeOf(physics.cabi.RaycastHit));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsShapeCastDesc)), @sizeOf(physics.cabi.ShapeCastDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsOverlapFilter)), @sizeOf(physics.cabi.OverlapFilter));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsJointDesc)), @sizeOf(physics.cabi.JointDesc));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsCollisionEvent)), @sizeOf(physics.cabi.CollisionEvent));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsBackend)), @sizeOf(physics.cabi.Backend));
    try testing.expectEqual(@as(usize, @offsetOf(c_phys.ZengyPhysicsBackend, "debug_draw")), @offsetOf(physics.cabi.Backend, "debug_draw"));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsSlot)), @sizeOf(physics.cabi.Slot));
    try testing.expectEqual(@as(usize, @offsetOf(c_phys.ZengyPhysicsSlot, "config")), @offsetOf(physics.cabi.Slot, "config"));
    try testing.expectEqual(@as(usize, @sizeOf(c_phys.ZengyPhysicsApi)), @sizeOf(physics.cabi.ZengyPhysicsApi));
    try testing.expectEqual(@as(usize, @offsetOf(c_phys.ZengyPhysicsApi, "sleep")), @offsetOf(physics.cabi.ZengyPhysicsApi, "sleep"));
}

test "conformance suite passes for ReferenceBackend, TemplateBackend, and AcceptanceBackend" {
    var ref_backend = ReferenceBackend.init(testing.allocator);
    defer ref_backend.deinit();
    try conformance.run(testing.allocator, ReferenceBackend.vtable(), &ref_backend);

    var tmpl_backend = TemplateBackend.init(testing.allocator);
    defer tmpl_backend.deinit();
    try conformance.run(testing.allocator, TemplateBackend.vtable(), &tmpl_backend);

    var acc_backend = AcceptanceBackend.init(testing.allocator);
    defer acc_backend.deinit();
    try conformance.run(testing.allocator, AcceptanceBackend.vtable(), &acc_backend);
}

test "acceptance: Hitbox Plugin (multiple sensors + solid colliders via ColliderOf)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(101, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(101) catch {};

    const HitTracker = struct {
        entered_sensor: engine.EntityHandle = engine.EntityHandle.invalid,
        exited_sensor: engine.EntityHandle = engine.EntityHandle.invalid,
        fn onEnter(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev.payload.len >= @sizeOf(physics.SensorEntered)) {
                const se = std.mem.bytesAsValue(physics.SensorEntered, ev.payload[0..@sizeOf(physics.SensorEntered)]).*;
                self.entered_sensor = se.sensor_collider;
            }
        }
        fn onExit(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (ev.payload.len >= @sizeOf(physics.SensorExited)) {
                const se = std.mem.bytesAsValue(physics.SensorExited, ev.payload[0..@sizeOf(physics.SensorExited)]).*;
                self.exited_sensor = se.sensor_collider;
            }
        }
    };
    var tracker = HitTracker{};
    _ = try app.events.subscribe(1, "physics.sensor_entered", HitTracker.onEnter, &tracker);
    _ = try app.events.subscribe(1, "physics.sensor_exited", HitTracker.onExit, &tracker);

    // Player body with a head hitbox sensor and torso solid collider via ColliderOf.
    const player = try app.world.spawn();
    try app.world.set(player, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(player, physics.RigidBody, .{ .body_type = .kinematic });

    const torso = try app.world.spawn();
    try app.world.set(torso, physics.ColliderOf, .{ .body_entity = player });
    try app.world.set(torso, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    const head_sensor = try app.world.spawn();
    try app.world.set(head_sensor, physics.ColliderOf, .{ .body_entity = player });
    try app.world.set(head_sensor, physics.Collider, .{
        .shape = .{ .sphere = .{ .radius = 0.4 } },
        .local_translation = .{ 0, 1.0, 0 },
    });
    try app.world.set(head_sensor, physics.Sensor, .{});

    // Projectile entering the head sensor at y = 1.0.
    const bullet = try app.world.spawn();
    try app.world.set(bullet, LocalTransform3D, .{ .translation = .{ 0, 1.0, 0 } });
    try app.world.set(bullet, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(bullet, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(bullet, physics.Collider, .{ .shape = .{ .sphere = .{ .radius = 0.2 } } });

    try app.tickFixed();
    _ = app.events.drain();
    try testing.expectEqual(head_sensor, tracker.entered_sensor);

    // Move bullet out of head sensor and verify exit event.
    try svc.teleport(&app.world, bullet, .{ .pos = .{ 0, 10.0, 0 } });
    try app.tickFixed();
    _ = app.events.drain();
    try testing.expectEqual(head_sensor, tracker.exited_sensor);
}

test "acceptance: Character Controller Plugin (shapeCast sweep against wall)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(102, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(102) catch {};

    const wall = try app.world.spawn();
    try app.world.set(wall, LocalTransform3D, .{ .translation = .{ 5, 1, 0 } });
    try app.world.set(wall, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(wall, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 2, .half_z = 2 } } });

    const player = try app.world.spawn();
    try app.world.set(player, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try app.world.set(player, physics.RigidBody, .{ .body_type = .kinematic });
    try app.world.set(player, physics.Collider, .{ .shape = .{ .capsule = .{ .radius = 0.5, .half_height = 0.5 } } });

    try app.tickFixed();

    // Character controller sweeps 10m along +X and stops before wall at x = 4.5 - 0.5 = 4.0.
    const sweep = try svc.shapeCast(.{
        .shape = .{ .capsule = .{ .radius = 0.5, .half_height = 0.5 } },
        .origin = .{ 0, 1, 0 },
        .direction = .{ 1, 0, 0 },
        .max_distance = 10.0,
        .filter = .{ .exclude_entity = player },
    });
    try testing.expect(sweep != null);
    try testing.expectEqual(wall, sweep.?.entity);
    try testing.expectApproxEqAbs(@as(f32, 4.0), sweep.?.distance, 0.05);
}

test "acceptance: Physical Door Plugin (hinge joint with limits & motor)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(103, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(103) catch {};

    const frame = try app.world.spawn();
    try app.world.set(frame, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try app.world.set(frame, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(frame, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.1, .half_y = 1, .half_z = 0.1 } } });

    const door = try app.world.spawn();
    try app.world.set(door, LocalTransform3D, .{ .translation = .{ 0.6, 1, 0 } });
    try app.world.set(door, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(door, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(door, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 1, .half_z = 0.05 } } });

    const hinge_ent = try app.world.spawn();
    try app.world.set(hinge_ent, physics.Joint, .{
        .body_a = frame,
        .body_b = door,
        .kind = .{ .hinge = .{
            .anchor_a = .{ 0.1, 0, 0 },
            .anchor_b = .{ -0.5, 0, 0 },
            .axis_a = .{ 0, 1, 0 },
            .axis_b = .{ 0, 1, 0 },
            .limits = .{ .min = 0.0, .max = 1.57 },
            .motor = .{ .target_velocity = 2.0, .max_force = 50.0, .enabled = true },
        } },
    });

    for (0..30) |_| try app.tickFixed();

    const door_rot = app.world.getConst(door, LocalTransform3D).?.rotation;
    // Door rotated away from identity quaternion (0,0,0,1).
    try testing.expect(@abs(door_rot[1]) > 0.1);
}

test "acceptance: Buoyancy Plugin (applyEntityForceAtPoint at multiple hull points)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(104, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(104) catch {};

    const boat = try app.world.spawn();
    try app.world.set(boat, LocalTransform3D, .{ .translation = .{ 0, -1.0, 0 } });
    try app.world.set(boat, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(boat, physics.MassProperties, .{ .mass = 2.0 });
    try app.world.set(boat, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1.0, .half_y = 0.5, .half_z = 2.0 } } });

    try app.tickFixed();
    const start_y = app.world.getConst(boat, LocalTransform3D).?.translation[1];

    // Apply buoyant force at 4 hull corner points whenever submerged below y = 0.
    const hull_offsets = [4][3]f32{
        .{ -0.8, 0, -1.5 },
        .{ 0.8, 0, -1.5 },
        .{ -0.8, 0, 1.5 },
        .{ 0.8, 0, 1.5 },
    };
    for (0..45) |_| {
        const pos = app.world.getConst(boat, LocalTransform3D).?.translation;
        if (pos[1] < 0.0) {
            const depth = -pos[1];
            const per_point_force = (9.81 * 2.0 + depth * 25.0) / 4.0;
            for (hull_offsets) |off| {
                try svc.applyEntityForceAtPoint(
                    boat,
                    .{ 0, per_point_force, 0 },
                    .{ pos[0] + off[0], pos[1] + off[1], pos[2] + off[2] },
                );
            }
        }
        try app.tickFixed();
    }

    const end_y = app.world.getConst(boat, LocalTransform3D).?.translation[1];
    try testing.expect(end_y > start_y + 0.5);
}

test "acceptance: Contact Modification Plugin (one-way platform, conveyor, bouncy surface)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(105, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(105) catch {};

    const conveyor = try app.world.spawn();
    try app.world.set(conveyor, LocalTransform3D, .{ .translation = .{ 0, 0, 0 } });
    try app.world.set(conveyor, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(conveyor, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 10, .half_y = 0.5, .half_z = 2 } } });

    const one_way = try app.world.spawn();
    try app.world.set(one_way, LocalTransform3D, .{ .translation = .{ 20, 0, 0 } });
    try app.world.set(one_way, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(one_way, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 2, .half_y = 0.5, .half_z = 2 } } });

    const ModCtx = struct {
        conveyor: engine.EntityHandle,
        one_way: engine.EntityHandle,
        fn onMod(raw: *anyopaque, info: *const physics.ContactModInfo, settings: *physics.ContactSettings) void {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.meta.eql(info.entity_a, self.conveyor) or std.meta.eql(info.entity_b, self.conveyor)) {
                settings.surface_velocity = .{ 5.0, 0, 0 };
                settings.friction = 0.02;
                settings.restitution = 0.85;
            }
            if (std.meta.eql(info.entity_a, self.one_way) or std.meta.eql(info.entity_b, self.one_way)) {
                settings.enabled = false;
            }
        }
    };
    var mod_ctx = ModCtx{ .conveyor = conveyor, .one_way = one_way };
    const hook = try svc.registerContactHook(105, .{
        .modify_contact_settings = ModCtx.onMod,
        .context = &mod_ctx,
    });
    defer svc.unregisterContactHook(hook) catch {};

    const crate = try app.world.spawn();
    try app.world.set(crate, LocalTransform3D, .{ .translation = .{ 0, 0.9, 0 } });
    try app.world.set(crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    // Dynamic jumper passing through disabled one-way platform.
    const jumper = try app.world.spawn();
    try app.world.set(jumper, LocalTransform3D, .{ .translation = .{ 20, -0.2, 0 } });
    try app.world.set(jumper, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(jumper, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(jumper, physics.Velocity, .{ .linear = .{ 0, 6.0, 0 } });
    try app.world.set(jumper, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    for (0..20) |_| try app.tickFixed();

    // Crate was accelerated along +X by conveyor surface_velocity.
    try testing.expect(app.world.getConst(crate, LocalTransform3D).?.translation[0] > 0.5);
    // Jumper passed upward through one-way platform without being blocked.
    try testing.expect(app.world.getConst(jumper, LocalTransform3D).?.translation[1] > 1.0);
}

test "acceptance: Native Extension Plugin (registerExtension + getExtension + safe ownership)" {
    var backend = TemplateBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try physics_sdk.attachBackend(svc, 106, TemplateBackend.vtable(), &backend);
    defer physics_sdk.detachBackend(svc, 106) catch {};

    const WindTunnelExt = struct {
        wind_x: f32 = 15.0,
    };
    var ext = WindTunnelExt{};
    try physics_sdk.registerExtension(svc, 106, "example.wind_tunnel/1", 1, &ext, @sizeOf(WindTunnelExt), null);

    const resolved = physics_sdk.getExtension(svc, WindTunnelExt, "example.wind_tunnel/1", 1) orelse return error.TestUnexpectedResult;
    try testing.expectApproxEqAbs(@as(f32, 15.0), resolved.wind_x, 1e-4);

    // Owner-scoped cleanup removes only matching owner's extensions.
    try testing.expectEqual(@as(usize, 0), svc.unregisterExtensionsByOwner(999));
    try testing.expectEqual(@as(usize, 1), svc.unregisterExtensionsByOwner(106));
    try testing.expect(physics_sdk.getExtension(svc, WindTunnelExt, "example.wind_tunnel/1", 1) == null);
}

test "acceptance: Dynamic Consumer Plugin (c_consumer_plugin.c via PluginHost + ZengyPhysicsApi)" {
    var backend = ReferenceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(107, ReferenceBackend.vtable(), &backend);
    defer svc.unregisterBackend(107) catch {};

    const target = try app.world.spawn();
    try app.world.set(target, LocalTransform3D, .{ .translation = .{ 0, 1.0, 0 } });
    try app.world.set(target, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(target, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(target, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.tickFixed();

    const Catcher = struct {
        saw_hit: bool = false,
        fn onEv(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, ev.payload, "hit")) self.saw_hit = true;
        }
    };
    var catcher = Catcher{};
    _ = try app.events.subscribe(1, "c_physics_consumer.queried", Catcher.onEv, &catcher);

    const host = try app.ensurePluginHost();
    const plugin_path = switch (builtin.os.tag) {
        .windows => "zig-out/bin/c_physics_consumer.dll",
        .macos => "zig-out/lib/libc_physics_consumer.dylib",
        else => "zig-out/lib/libc_physics_consumer.so",
    };
    const handle = try host.loadSharedLibrary(plugin_path);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));

    _ = app.events.drain();
    try testing.expect(catcher.saw_hit);

    // Upward impulse applied by C plugin should lift the target on next tick.
    try app.tickFixed();
    try testing.expect(app.world.getConst(target, LocalTransform3D).?.translation[1] > 1.05);

    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
}

test "acceptance: Dynamic Backend Template (dynamic_backend.c via PluginHost + engine.physics.backend/6)" {
    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const host = try app.ensurePluginHost();
    const plugin_path = switch (builtin.os.tag) {
        .windows => "zig-out/bin/c_physics_backend_template.dll",
        .macos => "zig-out/lib/libc_physics_backend_template.dylib",
        else => "zig-out/lib/libc_physics_backend_template.so",
    };
    const handle = try host.loadSharedLibrary(plugin_path);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));

    const svc = app.resources.get(physics.PhysicsService).?;
    try testing.expect(svc.hasBackend());
    try testing.expect(svc.getCapabilities().rigid_bodies);

    const crate = try app.world.spawn();
    try app.world.set(crate, LocalTransform3D, .{ .translation = .{ 0, 10, 0 } });
    try app.world.set(crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });

    for (0..15) |_| try app.tickFixed();
    try testing.expect(app.world.getConst(crate, LocalTransform3D).?.translation[1] < 9.9);

    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
    try testing.expect(!svc.hasBackend());
}

fn runExplosionPortabilityScenario(
    allocator: std.mem.Allocator,
    vtable: *const physics.PhysicsBackendVTable,
    ctx: *anyopaque,
) !void {
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(201, vtable, ctx);
    defer svc.unregisterBackend(201) catch {};

    // Validate required capabilities via public PhysicsCapabilityRequirements.
    const reqs: physics.PhysicsCapabilityRequirements = .{
        .required = .{ .rigid_bodies = true, .overlap = true },
    };
    try reqs.validate(svc.getCapabilities());

    const crate = try app.world.spawn();
    try app.world.set(crate, LocalTransform3D, .{ .translation = .{ 2, 0, 0 } });
    try app.world.set(crate, physics.RigidBody, .{ .body_type = .dynamic });
    try app.world.set(crate, physics.GravityScale, .{ .scale = 0.0 });
    try app.world.set(crate, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 0.5, .half_y = 0.5, .half_z = 0.5 } } });
    try app.tickFixed();

    var hits: [8]physics.OverlapHit = undefined;
    const res = try svc.overlapSphere(.{ 0, 0, 0 }, 5.0, .{}, &hits);
    try testing.expect(res.count >= 1);
    for (hits[0..res.count]) |h| {
        try svc.applyEntityImpulse(h.entity, .{ 10.0, 0, 0 });
    }
    for (0..10) |_| try app.tickFixed();
    try testing.expect(app.world.getConst(crate, LocalTransform3D).?.translation[0] > 3.0);
}

test "acceptance: Backend Portability (ExplosionPlugin on ReferenceBackend and TemplateBackend)" {
    var ref_backend = ReferenceBackend.init(testing.allocator);
    defer ref_backend.deinit();
    try runExplosionPortabilityScenario(testing.allocator, ReferenceBackend.vtable(), &ref_backend);

    var tmpl_backend = TemplateBackend.init(testing.allocator);
    defer tmpl_backend.deinit();
    try runExplosionPortabilityScenario(testing.allocator, TemplateBackend.vtable(), &tmpl_backend);
}

test "acceptance: Debug Draw verification (collectDebugLines)" {
    var backend = AcceptanceBackend.init(testing.allocator);
    defer backend.deinit();

    var app = engine.App.init(testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try app.registerModule(physics.module());
    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(108, AcceptanceBackend.vtable(), &backend);
    defer svc.unregisterBackend(108) catch {};

    const box = try app.world.spawn();
    try app.world.set(box, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try app.world.set(box, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(box, physics.Collider, .{ .shape = .{ .box = .{ .half_x = 1, .half_y = 1, .half_z = 1 } } });
    try app.tickFixed();

    var lines: [32]physics.DebugLine = undefined;
    const n = try svc.collectDebugLines(&lines);
    try testing.expect(n >= 1);
}
