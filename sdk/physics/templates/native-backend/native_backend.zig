//! Minimal native Zig physics backend template implementing `physics.PhysicsBackendVTable`.
//!
//! Copy and adapt this template when integrating a custom Zig or wrapped C/C++ solver
//! directly into a zengy application or module.

const std = @import("std");
const engine = @import("engine");
const physics = @import("physics");

const TemplateBody = struct {
    entity: engine.EntityHandle,
    pose: physics.BodyPose,
    body_type: physics.RigidBodyType,
    mass: f32,
    gravity_scale: f32,
    linear_damping: f32,
    velocity: physics.Velocity = .{},
    force: [3]f32 = .{ 0, 0, 0 },
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    layers: physics.CollisionLayers = .{},
    is_sensor: bool = false,
};

/// Minimal, deterministic rigid-body backend implementing `PhysicsBackendVTable`.
pub const TemplateBackend = struct {
    allocator: std.mem.Allocator,
    next_id: u64 = 1,
    bodies: std.AutoHashMapUnmanaged(u64, TemplateBody) = .empty,

    /// Initializes an empty `TemplateBackend`.
    pub fn init(allocator: std.mem.Allocator) TemplateBackend {
        return .{ .allocator = allocator };
    }

    /// Releases all backend-owned memory.
    pub fn deinit(self: *TemplateBackend) void {
        self.bodies.deinit(self.allocator);
    }

    /// Returns the static `PhysicsBackendVTable` for registration with `PhysicsService`.
    pub fn vtable() *const physics.PhysicsBackendVTable {
        return &vtable_impl;
    }

    fn shapeHalfExtents(shape: physics.ColliderShape) [3]f32 {
        return switch (shape) {
            .box => |b| .{ b.half_x, b.half_y, b.half_z },
            .sphere => |s| .{ s.radius, s.radius, s.radius },
            .capsule => |c| .{ c.radius, c.half_height + c.radius, c.radius },
            .cylinder => |c| .{ c.radius, c.half_height, c.radius },
            .asset => .{ 0.5, 0.5, 0.5 },
        };
    }

    fn cbCapabilities(_: *anyopaque) physics.BackendCapabilities {
        return .{
            .rigid_bodies = true,
            .raycast = true,
            .overlap = true,
        };
    }

    fn cbCreateBody(ctx: *anyopaque, desc: physics.BodyDesc) anyerror!u64 {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        const id = self.next_id;
        self.next_id += 1;

        var he: [3]f32 = .{ 0.5, 0.5, 0.5 };
        var layers: physics.CollisionLayers = .{};
        var is_sensor = false;
        if (desc.initial_collider) |ic| {
            he = shapeHalfExtents(ic.shape);
            layers = ic.layers;
            is_sensor = ic.is_sensor;
        }

        try self.bodies.put(self.allocator, id, .{
            .entity = desc.entity,
            .pose = desc.pose,
            .body_type = desc.body.body_type,
            .mass = if (desc.mass_properties.mass > 0) desc.mass_properties.mass else 1.0,
            .gravity_scale = desc.gravity_scale.scale,
            .linear_damping = desc.body.linear_damping,
            .half_extents = he,
            .layers = layers,
            .is_sensor = is_sensor,
        });
        return id;
    }

    fn cbDestroyBody(ctx: *anyopaque, body_id: u64) void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        _ = self.bodies.remove(body_id);
    }

    fn cbSetPose(ctx: *anyopaque, body_id: u64, pose: physics.BodyPose) void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.pose = pose;
    }

    fn cbGetPose(ctx: *anyopaque, body_id: u64) ?physics.BodyPose {
        const self: *const TemplateBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.pose else null;
    }

    fn cbSetVelocity(ctx: *anyopaque, body_id: u64, vel: physics.Velocity) void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| b.velocity = vel;
    }

    fn cbGetVelocity(ctx: *anyopaque, body_id: u64) ?physics.Velocity {
        const self: *const TemplateBackend = @ptrCast(@alignCast(ctx));
        return if (self.bodies.get(body_id)) |b| b.velocity else null;
    }

    fn cbApplyForce(ctx: *anyopaque, body_id: u64, force: [3]f32, _: [3]f32) void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            b.force[0] += force[0];
            b.force[1] += force[1];
            b.force[2] += force[2];
        }
    }

    fn cbApplyImpulse(ctx: *anyopaque, body_id: u64, impulse: [3]f32, _: [3]f32) void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
        if (self.bodies.getPtr(body_id)) |b| {
            if (b.body_type != .dynamic) return;
            const inv_m = 1.0 / b.mass;
            b.velocity.linear[0] += impulse[0] * inv_m;
            b.velocity.linear[1] += impulse[1] * inv_m;
            b.velocity.linear[2] += impulse[2] * inv_m;
        }
    }

    fn cbStep(ctx: *anyopaque, dt: f32, gravity: [3]f32) anyerror!void {
        const self: *TemplateBackend = @ptrCast(@alignCast(ctx));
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

            b.pose.pos[0] += b.velocity.linear[0] * dt;
            b.pose.pos[1] += b.velocity.linear[1] * dt;
            b.pose.pos[2] += b.velocity.linear[2] * dt;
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
        const self: *const TemplateBackend = @ptrCast(@alignCast(ctx));
        var best: ?physics.RaycastHit = null;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (desc.filter.exclude_entity) |ex| {
                if (std.meta.eql(ex, b.entity)) continue;
            }
            if (!desc.filter.include_sensors and b.is_sensor) continue;
            if ((b.layers.memberships & desc.filter.layers) == 0) continue;

            const bmin = [3]f32{
                b.pose.pos[0] - b.half_extents[0],
                b.pose.pos[1] - b.half_extents[1],
                b.pose.pos[2] - b.half_extents[2],
            };
            const bmax = [3]f32{
                b.pose.pos[0] + b.half_extents[0],
                b.pose.pos[1] + b.half_extents[1],
                b.pose.pos[2] + b.half_extents[2],
            };
            if (intersectRayAabb(desc.origin, desc.direction, desc.max_distance, bmin, bmax)) |hit| {
                if (best == null or hit.dist < best.?.distance) {
                    best = .{
                        .entity = b.entity,
                        .collider_entity = b.entity,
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
        return best;
    }

    fn cbOverlapSphere(
        ctx: *anyopaque,
        center: [3]f32,
        radius: f32,
        filter: physics.QueryFilter,
        out_hits: []physics.OverlapHit,
    ) physics.OverlapResult {
        const self: *const TemplateBackend = @ptrCast(@alignCast(ctx));
        const r2 = radius * radius;
        var total: usize = 0;
        var written: usize = 0;
        var it = self.bodies.valueIterator();
        while (it.next()) |b| {
            if (filter.exclude_entity) |ex| {
                if (std.meta.eql(ex, b.entity)) continue;
            }
            if (!filter.include_sensors and b.is_sensor) continue;
            if ((b.layers.memberships & filter.layers) == 0) continue;

            var dist2: f32 = 0;
            inline for (0..3) |axis| {
                const bmin = b.pose.pos[axis] - b.half_extents[axis];
                const bmax = b.pose.pos[axis] + b.half_extents[axis];
                const v = center[axis];
                if (v < bmin) {
                    const d = bmin - v;
                    dist2 += d * d;
                } else if (v > bmax) {
                    const d = v - bmax;
                    dist2 += d * d;
                }
            }
            if (dist2 <= r2) {
                if (written < out_hits.len) {
                    out_hits[written] = .{ .entity = b.entity, .collider_entity = b.entity };
                    written += 1;
                }
                total += 1;
            }
        }
        return .{ .count = written, .truncated = total > out_hits.len };
    }

    const vtable_impl = physics.PhysicsBackendVTable{
        .capabilities = cbCapabilities,
        .create_body = cbCreateBody,
        .destroy_body = cbDestroyBody,
        .set_pose = cbSetPose,
        .get_pose = cbGetPose,
        .set_velocity = cbSetVelocity,
        .get_velocity = cbGetVelocity,
        .apply_force = cbApplyForce,
        .apply_impulse = cbApplyImpulse,
        .step = cbStep,
        .raycast = cbRaycast,
        .overlap_sphere = cbOverlapSphere,
    };
};
