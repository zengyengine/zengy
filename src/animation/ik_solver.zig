//! Pure analytical IK solvers shared by the animation graph and the Animator ECS adapter.

const std = @import("std");
const pose = @import("pose.zig");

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

test "two-bone solver returns finite rotations and reports unreachable target" {
    const result = solveTwoBone(.{ 0, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 2, 0 }, .{ 3, 0, 0 }, .{ 0, 0, 1 });
    try std.testing.expect(!result.reached);
    for (result.root_rotation ++ result.mid_rotation) |component|
        try std.testing.expect(std.math.isFinite(component));
}
