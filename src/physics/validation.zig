//! Central descriptor and runtime operation validation for the Physics Core.
//!
//! Ensures all backends receive finite, sane inputs at both creation and runtime
//! boundaries rather than relying on backend-specific clamping or undefined behavior.

const std = @import("std");
const capabilities = @import("capabilities.zig");
const components = @import("components.zig");
const config_mod = @import("config.zig");
const queries = @import("queries/queries.zig");
const interface = @import("backend/interface.zig");

fn isFiniteVec3(v: [3]f32) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

fn isValidQuat(q: [4]f32) bool {
    if (!std.math.isFinite(q[0]) or !std.math.isFinite(q[1]) or
        !std.math.isFinite(q[2]) or !std.math.isFinite(q[3])) return false;
    const len = @sqrt(q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3]);
    return len > 1e-4 and len < 100.0;
}

/// Validates a `PhysicsConfig` before stepping or initializing a backend.
pub fn validateConfig(cfg: config_mod.PhysicsConfig) capabilities.PhysicsError!void {
    if (!isFiniteVec3(cfg.gravity)) return error.InvalidDescriptor;
    if (cfg.simulation_substeps == 0 or cfg.simulation_substeps > 32) return error.InvalidDescriptor;
    if (cfg.max_bodies == 0 or cfg.max_body_pairs == 0 or cfg.max_contact_constraints == 0) {
        return error.InvalidDescriptor;
    }
}

/// Validates a simulation timestep `dt`.
pub fn validateDt(dt: f32) capabilities.PhysicsError!void {
    if (!std.math.isFinite(dt) or dt < 0.0 or dt > 1.0) return error.InvalidDescriptor;
}

/// Validates a `BodyPose` (finite position and valid non-zero quaternion).
pub fn validatePose(pose: interface.BodyPose) capabilities.PhysicsError!void {
    if (!isFiniteVec3(pose.pos)) return error.InvalidDescriptor;
    if (!isValidQuat(pose.rot)) return error.InvalidDescriptor;
}

/// Validates a `Velocity` (finite linear and angular components).
pub fn validateVelocity(vel: components.Velocity) capabilities.PhysicsError!void {
    if (!isFiniteVec3(vel.linear) or !isFiniteVec3(vel.angular)) return error.InvalidDescriptor;
}

/// Validates a single 3D vector.
pub fn validateVec3(v: [3]f32) capabilities.PhysicsError!void {
    if (!isFiniteVec3(v)) return error.InvalidDescriptor;
}

/// Validates a pair of 3D force/torque or impulse/angular-impulse vectors.
pub fn validateVec3Pair(a: [3]f32, b: [3]f32) capabilities.PhysicsError!void {
    if (!isFiniteVec3(a) or !isFiniteVec3(b)) return error.InvalidDescriptor;
}

/// Validates a `MassProperties` struct.
pub fn validateMassProperties(mp: components.MassProperties) capabilities.PhysicsError!void {
    if (!std.math.isFinite(mp.mass) or mp.mass <= 0) return error.InvalidDescriptor;
    if (!isFiniteVec3(mp.center_of_mass)) return error.InvalidDescriptor;
    if (mp.inertia_diagonal) |id| {
        if (!isFiniteVec3(id) or id[0] <= 0 or id[1] <= 0 or id[2] <= 0) {
            return error.InvalidDescriptor;
        }
    }
}

/// Validates a `ColliderShape`.
pub fn validateShape(shape: components.ColliderShape) capabilities.PhysicsError!void {
    switch (shape) {
        .box => |b| {
            if (!std.math.isFinite(b.half_x) or !std.math.isFinite(b.half_y) or !std.math.isFinite(b.half_z)) {
                return error.InvalidDescriptor;
            }
            if (b.half_x <= 0 or b.half_y <= 0 or b.half_z <= 0) return error.InvalidDescriptor;
        },
        .sphere => |s| {
            if (!std.math.isFinite(s.radius) or s.radius <= 0) return error.InvalidDescriptor;
        },
        .capsule => |c| {
            if (!std.math.isFinite(c.radius) or !std.math.isFinite(c.half_height)) return error.InvalidDescriptor;
            if (c.radius <= 0 or c.half_height <= 0) return error.InvalidDescriptor;
        },
        .cylinder => |c| {
            if (!std.math.isFinite(c.radius) or !std.math.isFinite(c.half_height)) return error.InvalidDescriptor;
            if (c.radius <= 0 or c.half_height <= 0) return error.InvalidDescriptor;
        },
        .asset => |h| {
            if (h.id == 0 or h.id == components.PhysicsShapeHandle.failed_id) return error.InvalidShapeHandle;
        },
    }
}

/// Validates a `ShapeAssetDesc`.
pub fn validateShapeAssetDesc(desc: interface.ShapeAssetDesc) capabilities.PhysicsError!void {
    switch (desc) {
        .convex_hull => |ch| {
            if (ch.points.len == 0) return error.InvalidDescriptor;
            for (ch.points) |p| if (!isFiniteVec3(p)) return error.InvalidDescriptor;
        },
        .triangle_mesh => |tm| {
            if (tm.vertices.len == 0 or tm.indices.len == 0 or (tm.indices.len % 3) != 0) return error.InvalidDescriptor;
            for (tm.vertices) |v| if (!isFiniteVec3(v)) return error.InvalidDescriptor;
        },
        .heightfield => |hf| {
            if (hf.rows < 2 or hf.cols < 2) return error.InvalidDescriptor;
            if (hf.heights.len != @as(usize, hf.rows) * @as(usize, hf.cols)) return error.InvalidDescriptor;
            if (!isFiniteVec3(hf.scale) or hf.scale[0] <= 0 or hf.scale[1] <= 0 or hf.scale[2] <= 0) {
                return error.InvalidDescriptor;
            }
            for (hf.heights) |h| if (!std.math.isFinite(h)) return error.InvalidDescriptor;
        },
        .compound => |comp| {
            if (comp.children.len == 0) return error.InvalidDescriptor;
            for (comp.children) |child| {
                try validateShape(child.shape);
                if (!isFiniteVec3(child.local_translation)) return error.InvalidDescriptor;
                if (!isValidQuat(child.local_rotation)) return error.InvalidDescriptor;
            }
        },
        .custom => |c| {
            if (c.data.len == 0) return error.InvalidDescriptor;
        },
    }
}

/// Validates a `ColliderDesc`.
pub fn validateColliderDesc(desc: interface.ColliderDesc) capabilities.PhysicsError!void {
    try validateShape(desc.shape);
    if (!isFiniteVec3(desc.local_translation)) return error.InvalidDescriptor;
    if (!isValidQuat(desc.local_rotation)) return error.InvalidDescriptor;
    if (!std.math.isFinite(desc.material.friction) or desc.material.friction < 0) return error.InvalidDescriptor;
    if (!std.math.isFinite(desc.material.restitution) or desc.material.restitution < 0) return error.InvalidDescriptor;
}

/// Validates a `ColliderUpdate`.
pub fn validateColliderUpdate(update: interface.ColliderUpdate) capabilities.PhysicsError!void {
    if (update.shape) |s| try validateShape(s);
    if (!isFiniteVec3(update.local_translation)) return error.InvalidDescriptor;
    if (!isValidQuat(update.local_rotation)) return error.InvalidDescriptor;
    if (!std.math.isFinite(update.material.friction) or update.material.friction < 0) return error.InvalidDescriptor;
    if (!std.math.isFinite(update.material.restitution) or update.material.restitution < 0) return error.InvalidDescriptor;
}

/// Validates a `BodyDesc` before forwarding it to a physics backend.
pub fn validateBodyDesc(desc: interface.BodyDesc) capabilities.PhysicsError!void {
    try validatePose(desc.pose);
    if (!std.math.isFinite(desc.body.linear_damping) or desc.body.linear_damping < 0) return error.InvalidDescriptor;
    if (!std.math.isFinite(desc.body.angular_damping) or desc.body.angular_damping < 0) return error.InvalidDescriptor;
    try validateMassProperties(desc.mass_properties);
    if (!std.math.isFinite(desc.gravity_scale.scale)) return error.InvalidDescriptor;
    if (desc.initial_collider) |ic| try validateColliderDesc(ic);
}

/// Validates a `BodyUpdate` before forwarding it to a physics backend.
pub fn validateBodyUpdate(update: interface.BodyUpdate) capabilities.PhysicsError!void {
    if (!std.math.isFinite(update.linear_damping) or update.linear_damping < 0) return error.InvalidDescriptor;
    if (!std.math.isFinite(update.angular_damping) or update.angular_damping < 0) return error.InvalidDescriptor;
    try validateMassProperties(update.mass_properties);
    if (!std.math.isFinite(update.gravity_scale)) return error.InvalidDescriptor;
}

/// Validates a `RaycastDesc`.
pub fn validateRaycastDesc(desc: queries.RaycastDesc) capabilities.PhysicsError!void {
    if (!isFiniteVec3(desc.origin) or !isFiniteVec3(desc.direction)) return error.InvalidDescriptor;
    if (!std.math.isFinite(desc.max_distance) or desc.max_distance < 0) return error.InvalidDescriptor;
    const d2 = desc.direction[0] * desc.direction[0] +
        desc.direction[1] * desc.direction[1] +
        desc.direction[2] * desc.direction[2];
    if (d2 <= 1e-10) return error.InvalidDescriptor;
}

/// Validates a `ShapeCastDesc`.
pub fn validateShapeCastDesc(desc: queries.ShapeCastDesc) capabilities.PhysicsError!void {
    try validateShape(desc.shape);
    if (!isFiniteVec3(desc.origin) or !isFiniteVec3(desc.direction)) return error.InvalidDescriptor;
    if (!isValidQuat(desc.rotation)) return error.InvalidDescriptor;
    if (!std.math.isFinite(desc.max_distance) or desc.max_distance < 0) return error.InvalidDescriptor;
    const d2 = desc.direction[0] * desc.direction[0] +
        desc.direction[1] * desc.direction[1] +
        desc.direction[2] * desc.direction[2];
    if (d2 <= 1e-10) return error.InvalidDescriptor;
}

/// Validates center and radius for volumetric overlap queries.
pub fn validateOverlapSphere(center: [3]f32, radius: f32) capabilities.PhysicsError!void {
    if (!isFiniteVec3(center)) return error.InvalidDescriptor;
    if (!std.math.isFinite(radius) or radius < 0) return error.InvalidDescriptor;
}

/// Validates parameters for `overlapBox`.
pub fn validateOverlapBox(center: [3]f32, half_extents: [3]f32, rotation: [4]f32) capabilities.PhysicsError!void {
    if (!isFiniteVec3(center) or !isFiniteVec3(half_extents)) return error.InvalidDescriptor;
    if (half_extents[0] <= 0 or half_extents[1] <= 0 or half_extents[2] <= 0) return error.InvalidDescriptor;
    if (!isValidQuat(rotation)) return error.InvalidDescriptor;
}

/// Validates parameters for `overlapCapsule`.
pub fn validateOverlapCapsule(center: [3]f32, radius: f32, half_height: f32, rotation: [4]f32) capabilities.PhysicsError!void {
    if (!isFiniteVec3(center)) return error.InvalidDescriptor;
    if (!std.math.isFinite(radius) or radius <= 0) return error.InvalidDescriptor;
    if (!std.math.isFinite(half_height) or half_height <= 0) return error.InvalidDescriptor;
    if (!isValidQuat(rotation)) return error.InvalidDescriptor;
}

/// Validates an `OverlapShapeDesc`.
pub fn validateOverlapShapeDesc(desc: queries.OverlapShapeDesc) capabilities.PhysicsError!void {
    try validateShape(desc.shape);
    if (!isFiniteVec3(desc.position)) return error.InvalidDescriptor;
    if (!isValidQuat(desc.rotation)) return error.InvalidDescriptor;
}

/// Validates a `Joint` descriptor.
pub fn validateJoint(joint: components.Joint) capabilities.PhysicsError!void {
    if (!joint.body_a.isValid() or !joint.body_b.isValid()) return error.InvalidDescriptor;
    if (joint.break_force) |bf| {
        if (!std.math.isFinite(bf) or bf <= 0) return error.InvalidDescriptor;
    }
    if (joint.break_torque) |bt| {
        if (!std.math.isFinite(bt) or bt <= 0) return error.InvalidDescriptor;
    }
    switch (joint.kind) {
        .fixed => |f| {
            if (!isFiniteVec3(f.anchor_a) or !isFiniteVec3(f.anchor_b)) return error.InvalidDescriptor;
            if (!isValidQuat(f.rot_a) or !isValidQuat(f.rot_b)) return error.InvalidDescriptor;
        },
        .hinge => |h| {
            if (!isFiniteVec3(h.anchor_a) or !isFiniteVec3(h.anchor_b)) return error.InvalidDescriptor;
            if (!isFiniteVec3(h.axis_a) or !isFiniteVec3(h.axis_b)) return error.InvalidDescriptor;
            if (h.limits) |lim| {
                if (!std.math.isFinite(lim.min) or !std.math.isFinite(lim.max) or lim.min > lim.max) return error.InvalidDescriptor;
            }
        },
        .slider => |s| {
            if (!isFiniteVec3(s.anchor_a) or !isFiniteVec3(s.anchor_b)) return error.InvalidDescriptor;
            if (!isFiniteVec3(s.axis_a) or !isFiniteVec3(s.axis_b)) return error.InvalidDescriptor;
            if (s.limits) |lim| {
                if (!std.math.isFinite(lim.min) or !std.math.isFinite(lim.max) or lim.min > lim.max) return error.InvalidDescriptor;
            }
        },
        .ball => |b| {
            if (!isFiniteVec3(b.anchor_a) or !isFiniteVec3(b.anchor_b)) return error.InvalidDescriptor;
            if (b.cone_limit_angle) |ang| {
                if (!std.math.isFinite(ang) or ang < 0) return error.InvalidDescriptor;
            }
        },
        .distance => |d| {
            if (!isFiniteVec3(d.anchor_a) or !isFiniteVec3(d.anchor_b)) return error.InvalidDescriptor;
            if (!std.math.isFinite(d.min_distance) or !std.math.isFinite(d.max_distance) or
                d.min_distance < 0 or d.max_distance < d.min_distance) return error.InvalidDescriptor;
            if (!std.math.isFinite(d.stiffness) or d.stiffness < 0) return error.InvalidDescriptor;
            if (!std.math.isFinite(d.damping) or d.damping < 0) return error.InvalidDescriptor;
        },
    }
}
