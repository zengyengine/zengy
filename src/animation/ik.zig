//! Analytical inverse kinematics helpers: clamped Look-At and 2-bone IK solvers.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const GlobalTransform3D = scene.incremental.GlobalTransform3D;
const pose = @import("pose.zig");
const systems = @import("systems.zig");

/// Angular limits and blend weight for `solveLookAt`.
pub const LookAtConstraint = struct {
    max_yaw_rad: f32 = std.math.pi * 0.5,
    max_pitch_rad: f32 = std.math.pi * 0.35,
    weight: f32 = 1.0,
};

fn vecSub(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn vecDot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn vecCross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn vecLen(v: [3]f32) f32 {
    return @sqrt(vecDot(v, v));
}

fn vecNormalize(v: [3]f32) ?[3]f32 {
    const l = vecLen(v);
    if (!std.math.isFinite(l) or l <= 1e-6) return null;
    return .{ v[0] / l, v[1] / l, v[2] / l };
}

fn quatFromAxisAngle(axis_in: [3]f32, angle_rad: f32) [4]f32 {
    const axis = vecNormalize(axis_in) orelse return .{ 0.0, 0.0, 0.0, 1.0 };
    const half = angle_rad * 0.5;
    const s = @sin(half);
    return pose.normalizeQuat(.{ axis[0] * s, axis[1] * s, axis[2] * s, @cos(half) });
}

fn quatFromTo(from_in: [3]f32, to_in: [3]f32, fallback_axis: [3]f32) [4]f32 {
    const from = vecNormalize(from_in) orelse return .{ 0.0, 0.0, 0.0, 1.0 };
    const to = vecNormalize(to_in) orelse return .{ 0.0, 0.0, 0.0, 1.0 };
    const d = std.math.clamp(vecDot(from, to), -1.0, 1.0);
    if (d > 0.99999) return .{ 0.0, 0.0, 0.0, 1.0 };
    if (d < -0.99999) {
        return quatFromAxisAngle(fallback_axis, std.math.pi);
    }
    const c = vecCross(from, to);
    return pose.normalizeQuat(.{ c[0], c[1], c[2], 1.0 + d });
}

/// Computes a clamped look-at delta rotation quaternion `(x, y, z, w)` from `origin` facing
/// `forward` toward `target`, respecting `constraint.max_yaw_rad`, `max_pitch_rad`, and `weight`.
pub fn solveLookAt(
    origin: [3]f32,
    forward: [3]f32,
    target: [3]f32,
    constraint: LookAtConstraint,
) [4]f32 {
    const w = if (std.math.isFinite(constraint.weight)) std.math.clamp(constraint.weight, 0.0, 1.0) else 0.0;
    if (w <= 0.0) return .{ 0.0, 0.0, 0.0, 1.0 };

    const fwd = vecNormalize(forward) orelse return .{ 0.0, 0.0, 0.0, 1.0 };
    const to_target = vecNormalize(vecSub(target, origin)) orelse return .{ 0.0, 0.0, 0.0, 1.0 };

    const up = [3]f32{ 0.0, 1.0, 0.0 };
    const right = vecNormalize(vecCross(up, fwd)) orelse [3]f32{ 1.0, 0.0, 0.0 };
    const local_up = vecNormalize(vecCross(fwd, right)) orelse up;

    const local_z = vecDot(to_target, fwd);
    const local_x = vecDot(to_target, right);
    const local_y = vecDot(to_target, local_up);

    const raw_yaw = std.math.atan2(local_x, local_z);
    const horiz = @sqrt(local_x * local_x + local_z * local_z);
    const raw_pitch = std.math.atan2(local_y, horiz);

    const max_yaw = @max(constraint.max_yaw_rad, 0.0);
    const max_pitch = @max(constraint.max_pitch_rad, 0.0);
    const yaw = std.math.clamp(raw_yaw, -max_yaw, max_yaw);
    const pitch = std.math.clamp(raw_pitch, -max_pitch, max_pitch);

    const q_yaw = quatFromAxisAngle(local_up, yaw);
    const q_pitch = quatFromAxisAngle(right, -pitch);
    const full_rot = pose.normalizeQuat(pose.quatMul(q_yaw, q_pitch));
    return pose.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, full_rot, w);
}

/// Output joint rotations from `TwoBoneIK.solveTwoBone`.
pub const TwoBoneIKResult = struct {
    root_rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    mid_rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    reached: bool = false,
};

/// Analytical 2-bone inverse kinematics solver.
pub const TwoBoneIK = struct {
    /// Solves clamped root and mid joint delta rotations to place `end` toward `target`
    /// with the bend plane oriented by `pole`. Safely handles unreachable targets and
    /// degenerate/collinear joint poses.
    pub fn solveTwoBone(
        root: [3]f32,
        mid: [3]f32,
        end: [3]f32,
        target: [3]f32,
        pole: [3]f32,
    ) TwoBoneIKResult {
        const upper = vecSub(mid, root);
        const lower = vecSub(end, mid);
        const l1 = vecLen(upper);
        const l2 = vecLen(lower);
        if (l1 <= 1e-6 or l2 <= 1e-6) return .{};

        const to_target = vecSub(target, root);
        const raw_dist = vecLen(to_target);
        const target_dir = vecNormalize(to_target) orelse (vecNormalize(upper) orelse return .{});

        const eps: f32 = 1e-4;
        const min_reach = @abs(l1 - l2) + eps;
        const max_reach = @max(min_reach, (l1 + l2) - eps);
        const reached = raw_dist >= min_reach and raw_dist <= max_reach;
        const dist = std.math.clamp(raw_dist, min_reach, max_reach);

        // Law of cosines for interior angles at root and mid joints.
        const cos_root = std.math.clamp((l1 * l1 + dist * dist - l2 * l2) / (2.0 * l1 * dist), -1.0, 1.0);
        const cos_mid = std.math.clamp((l1 * l1 + l2 * l2 - dist * dist) / (2.0 * l1 * l2), -1.0, 1.0);
        const root_bend = std.math.acos(cos_root);
        const mid_bend = std.math.pi - std.math.acos(cos_mid);

        // Determine bend plane normal from pole vector, falling back safely if collinear.
        const to_pole = vecSub(pole, root);
        const bend_axis = vecNormalize(vecCross(target_dir, to_pole)) orelse
            (vecNormalize(vecCross(target_dir, .{ 0.0, 1.0, 0.0 })) orelse
            (vecNormalize(vecCross(target_dir, .{ 1.0, 0.0, 0.0 })) orelse [3]f32{ 0.0, 0.0, 1.0 }));

        const align_root = quatFromTo(upper, target_dir, bend_axis);
        const lift_root = quatFromAxisAngle(bend_axis, root_bend);
        const root_rot = pose.normalizeQuat(pose.quatMul(lift_root, align_root));
        const mid_rot = quatFromAxisAngle(bend_axis, -mid_bend);

        return .{
            .root_rotation = root_rot,
            .mid_rotation = mid_rot,
            .reached = reached,
        };
    }
};

/// Top-level convenience alias for `TwoBoneIK.solveTwoBone`.
pub const solveTwoBone = TwoBoneIK.solveTwoBone;

/// Optional ECS rig controller component gating IK weight and enablement on an entity.
pub const IKRig = struct {
    enabled: bool = true,
    weight: f32 = 1.0,
};

/// ECS component applying a clamped `solveLookAt` delta rotation to the entity's `LocalTransform3D`.
pub const LookAtConstraintComponent = struct {
    target_position: [3]f32 = .{ 0.0, 0.0, 0.0 },
    target_entity: ?engine.EntityHandle = null,
    forward: [3]f32 = .{ 0.0, 0.0, 1.0 },
    constraint: LookAtConstraint = .{},
    enabled: bool = true,
};

/// ECS component applying an analytical 2-bone IK solve to `root_entity` and `mid_entity`.
pub const TwoBoneIKConstraint = struct {
    root_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    mid_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    end_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    target_position: [3]f32 = .{ 0.0, 0.0, 0.0 },
    target_entity: ?engine.EntityHandle = null,
    pole_position: [3]f32 = .{ 0.0, 1.0, 1.0 },
    weight: f32 = 1.0,
    enabled: bool = true,
};

fn extractQuatFromMat4(m: [16]f32) [4]f32 {
    const c0_len = @sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
    const c1_len = @sqrt(m[4] * m[4] + m[5] * m[5] + m[6] * m[6]);
    const c2_len = @sqrt(m[8] * m[8] + m[9] * m[9] + m[10] * m[10]);
    if (c0_len <= 1e-6 or c1_len <= 1e-6 or c2_len <= 1e-6) return .{ 0.0, 0.0, 0.0, 1.0 };

    const m00 = m[0] / c0_len;
    const m10 = m[1] / c0_len;
    const m20 = m[2] / c0_len;
    const m01 = m[4] / c1_len;
    const m11 = m[5] / c1_len;
    const m21 = m[6] / c1_len;
    const m02 = m[8] / c2_len;
    const m12 = m[9] / c2_len;
    const m22 = m[10] / c2_len;

    const trace = m00 + m11 + m22;
    if (trace > 0.0) {
        const s = @sqrt(trace + 1.0) * 2.0;
        return pose.normalizeQuat(.{
            (m21 - m12) / s,
            (m02 - m20) / s,
            (m10 - m01) / s,
            0.25 * s,
        });
    } else if (m00 > m11 and m00 > m22) {
        const s = @sqrt(1.0 + m00 - m11 - m22) * 2.0;
        return pose.normalizeQuat(.{
            0.25 * s,
            (m01 + m10) / s,
            (m02 + m20) / s,
            (m21 - m12) / s,
        });
    } else if (m11 > m22) {
        const s = @sqrt(1.0 + m11 - m00 - m22) * 2.0;
        return pose.normalizeQuat(.{
            (m01 + m10) / s,
            0.25 * s,
            (m12 + m21) / s,
            (m02 - m20) / s,
        });
    } else {
        const s = @sqrt(1.0 + m22 - m00 - m11) * 2.0;
        return pose.normalizeQuat(.{
            (m02 + m20) / s,
            (m12 + m21) / s,
            0.25 * s,
            (m10 - m01) / s,
        });
    }
}

fn rotateVecByQuat(q_in: [4]f32, v: [3]f32) [3]f32 {
    const q = pose.normalizeQuat(q_in);
    const u = [3]f32{ q[0], q[1], q[2] };
    const t_raw = vecCross(u, v);
    const t = [3]f32{ t_raw[0] * 2.0, t_raw[1] * 2.0, t_raw[2] * 2.0 };
    const c = vecCross(u, t);
    return .{
        v[0] + q[3] * t[0] + c[0],
        v[1] + q[3] * t[1] + c[1],
        v[2] + q[3] * t[2] + c[2],
    };
}

fn entityWorldRot(world: *const engine.World, entity: engine.EntityHandle, depth: usize) [4]f32 {
    if (depth >= 64 or !world.isAlive(entity)) return .{ 0.0, 0.0, 0.0, 1.0 };
    if (world.getConst(entity, GlobalTransform3D)) |gxf| {
        return extractQuatFromMat4(gxf.m);
    }
    var local_rot: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 };
    if (world.getConst(entity, LocalTransform3D)) |lxf| {
        local_rot = pose.normalizeQuat(lxf.rotation);
    }
    if (world.getConst(entity, scene.Parent)) |p| {
        const parent_rot = entityWorldRot(world, p.entity, depth + 1);
        return pose.normalizeQuat(pose.quatMul(parent_rot, local_rot));
    }
    return local_rot;
}

fn computeAndUpdateGlobal(world: *engine.World, entity: engine.EntityHandle, depth: usize) ?[16]f32 {
    if (depth >= 64 or !world.isAlive(entity)) return null;
    const local = world.getConst(entity, LocalTransform3D) orelse {
        if (world.getConst(entity, GlobalTransform3D)) |g| return g.m;
        return null;
    };
    const lm = scene.incremental.trs4(local.*);
    if (world.getConst(entity, scene.Parent)) |p| {
        if (computeAndUpdateGlobal(world, p.entity, depth + 1)) |pm| {
            const m = scene.incremental.mul4(pm, lm);
            if (world.get(entity, GlobalTransform3D)) |g| g.m = m;
            return m;
        }
    }
    if (world.get(entity, GlobalTransform3D)) |g| g.m = lm;
    return lm;
}

fn propagateDescendants(world: *engine.World, entity: engine.EntityHandle, depth: usize) void {
    if (depth >= 64 or !world.isAlive(entity)) return;
    const parent_mat = if (world.getConst(entity, GlobalTransform3D)) |g| g.m else return;
    var kids = scene.graph.children(world, entity);
    while (kids.next()) |kid| {
        const m = if (world.getConst(kid, LocalTransform3D)) |lxf|
            scene.incremental.mul4(parent_mat, scene.incremental.trs4(lxf.*))
        else
            parent_mat;
        if (world.get(kid, GlobalTransform3D)) |g| g.m = m;
        propagateDescendants(world, kid, depth + 1);
    }
}

fn entityWorldOrLocalPos(world: *const engine.World, entity: engine.EntityHandle) ?[3]f32 {
    if (!world.isAlive(entity)) return null;
    if (world.getConst(entity, GlobalTransform3D)) |gxf| {
        return .{ gxf.m[12], gxf.m[13], gxf.m[14] };
    }
    if (world.getConst(entity, LocalTransform3D)) |lxf| {
        return lxf.translation;
    }
    return null;
}

/// Evaluates `LookAtConstraintComponent` and `TwoBoneIKConstraint` ECS components after pose application.
/// Converts solved world-space rotations into parent-local space and updates `GlobalTransform3D`
/// for downstream attachment synchronization with zero 1-frame lag.
pub fn applyIKSystem(ctx: *engine.SystemContext) !void {
    var look_q = try ctx.query(.{
        .read = .{LookAtConstraintComponent},
        .write = .{LocalTransform3D},
        .optional = .{ GlobalTransform3D, IKRig, scene.Parent },
    });
    defer look_q.deinit();

    while (look_q.next()) |row| {
        const comp = row.read(LookAtConstraintComponent);
        if (!comp.enabled) continue;
        var rig_w: f32 = 1.0;
        if (ctx.world.getConst(row.entity, IKRig)) |rig| {
            if (!rig.enabled) continue;
            rig_w = if (std.math.isFinite(rig.weight)) std.math.clamp(rig.weight, 0.0, 1.0) else 0.0;
        }
        const eff_w = std.math.clamp(comp.constraint.weight * rig_w, 0.0, 1.0);
        if (eff_w <= 0.0) continue;

        const lxf = row.write(LocalTransform3D);
        const origin = entityWorldOrLocalPos(ctx.world, row.entity) orelse lxf.translation;
        const target = if (comp.target_entity) |te|
            (entityWorldOrLocalPos(ctx.world, te) orelse comp.target_position)
        else
            comp.target_position;

        const parent_rot: [4]f32 = if (ctx.world.getConst(row.entity, scene.Parent)) |p|
            entityWorldRot(ctx.world, p.entity, 0)
        else
            .{ 0.0, 0.0, 0.0, 1.0 };
        const current_world_rot = pose.normalizeQuat(pose.quatMul(parent_rot, lxf.rotation));
        const world_forward = rotateVecByQuat(current_world_rot, comp.forward);

        const delta_world_q = solveLookAt(origin, world_forward, target, .{
            .max_yaw_rad = comp.constraint.max_yaw_rad,
            .max_pitch_rad = comp.constraint.max_pitch_rad,
            .weight = eff_w,
        });
        const desired_world_rot = pose.normalizeQuat(pose.quatMul(delta_world_q, current_world_rot));
        lxf.rotation = pose.normalizeQuat(pose.quatMul(pose.quatInverse(parent_rot), desired_world_rot));

        _ = computeAndUpdateGlobal(ctx.world, row.entity, 0);
        propagateDescendants(ctx.world, row.entity, 0);
    }

    var two_q = try ctx.query(.{
        .read = .{TwoBoneIKConstraint},
        .optional = .{IKRig},
    });
    defer two_q.deinit();

    while (two_q.next()) |row| {
        const comp = row.read(TwoBoneIKConstraint);
        if (!comp.enabled) continue;
        var rig_w: f32 = 1.0;
        if (ctx.world.getConst(row.entity, IKRig)) |rig| {
            if (!rig.enabled) continue;
            rig_w = if (std.math.isFinite(rig.weight)) std.math.clamp(rig.weight, 0.0, 1.0) else 0.0;
        }
        const raw_w = if (std.math.isFinite(comp.weight)) std.math.clamp(comp.weight, 0.0, 1.0) else 0.0;
        const eff_w = std.math.clamp(raw_w * rig_w, 0.0, 1.0);
        if (eff_w <= 0.0) continue;

        const root_pos = entityWorldOrLocalPos(ctx.world, comp.root_entity) orelse continue;
        const mid_pos = entityWorldOrLocalPos(ctx.world, comp.mid_entity) orelse continue;
        const end_pos = entityWorldOrLocalPos(ctx.world, comp.end_entity) orelse continue;
        const target = if (comp.target_entity) |te|
            (entityWorldOrLocalPos(ctx.world, te) orelse comp.target_position)
        else
            comp.target_position;

        const res = TwoBoneIK.solveTwoBone(root_pos, mid_pos, end_pos, target, comp.pole_position);

        if (ctx.world.get(comp.root_entity, LocalTransform3D)) |rlxf| {
            const root_parent_rot: [4]f32 = if (ctx.world.getConst(comp.root_entity, scene.Parent)) |p|
                entityWorldRot(ctx.world, p.entity, 0)
            else
                .{ 0.0, 0.0, 0.0, 1.0 };
            const root_world_rot = pose.normalizeQuat(pose.quatMul(root_parent_rot, rlxf.rotation));
            const blended_root = pose.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, res.root_rotation, eff_w);
            const desired_root_world = pose.normalizeQuat(pose.quatMul(blended_root, root_world_rot));
            rlxf.rotation = pose.normalizeQuat(pose.quatMul(pose.quatInverse(root_parent_rot), desired_root_world));
            _ = computeAndUpdateGlobal(ctx.world, comp.root_entity, 0);
        }
        if (ctx.world.get(comp.mid_entity, LocalTransform3D)) |mlxf| {
            const mid_parent_rot: [4]f32 = if (ctx.world.getConst(comp.mid_entity, scene.Parent)) |p|
                entityWorldRot(ctx.world, p.entity, 0)
            else
                .{ 0.0, 0.0, 0.0, 1.0 };
            const mid_world_rot = pose.normalizeQuat(pose.quatMul(mid_parent_rot, mlxf.rotation));
            const blended_mid = pose.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, res.mid_rotation, eff_w);
            const desired_mid_world = pose.normalizeQuat(pose.quatMul(blended_mid, mid_world_rot));
            mlxf.rotation = pose.normalizeQuat(pose.quatMul(pose.quatInverse(mid_parent_rot), desired_mid_world));
            _ = computeAndUpdateGlobal(ctx.world, comp.mid_entity, 0);
        }
        _ = computeAndUpdateGlobal(ctx.world, comp.end_entity, 0);
        propagateDescendants(ctx.world, comp.root_entity, 0);
    }

    try systems.propagateSkeletonGlobals(ctx);
}
