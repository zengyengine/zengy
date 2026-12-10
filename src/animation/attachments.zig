//! Bone attachment component and ECS synchronization system.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const GlobalTransform3D = scene.incremental.GlobalTransform3D;
const pose = @import("pose.zig");

/// ECS component attaching an entity (e.g. a weapon or prop) to a skeleton's bone entity
/// with a local position and rotation offset.
pub const BoneAttachment = struct {
    skeleton_entity: engine.EntityHandle,
    bone_entity: engine.EntityHandle,
    offset_pos: [3]f32 = .{ 0.0, 0.0, 0.0 },
    offset_rot: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
};

fn extractQuatFromMat4(m: [16]f32) [4]f32 {
    // Normalize basis columns to remove scale before extracting rotation.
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

/// Synchronizes entities with `BoneAttachment` to their target bone's `GlobalTransform3D`
/// plus local offset. Converts to parent-local space when the entity has a parent (`scene.graph.parentView`) so
/// parented attachments never double-transform. Safely no-ops if either the skeleton or
/// bone entity has been despawned.
pub fn syncBoneAttachmentsSystem(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{
        .read = .{BoneAttachment},
        .optional = .{ LocalTransform3D, GlobalTransform3D },
    });
    defer q.deinit();

    while (q.next()) |row| {
        const att = row.read(BoneAttachment);
        if (!ctx.world.isAlive(att.skeleton_entity) or !ctx.world.isAlive(att.bone_entity)) continue;
        const bone_global = ctx.world.getConst(att.bone_entity, GlobalTransform3D) orelse continue;

        const offset_mat = scene.incremental.trs4(.{
            .translation = att.offset_pos,
            .rotation = att.offset_rot,
            .scale = .{ 1.0, 1.0, 1.0 },
        });
        const world_mat = scene.incremental.mul4(bone_global.m, offset_mat);

        if (ctx.world.get(row.entity, GlobalTransform3D)) |gxf| {
            gxf.m = world_mat;
        }
        if (ctx.world.get(row.entity, LocalTransform3D)) |lxf| {
            var local_mat = world_mat;
            if (scene.graph.parentView(ctx.world, row.entity)) |parent| {
                if (ctx.world.isAlive(parent.entity)) {
                    if (ctx.world.getConst(parent.entity, GlobalTransform3D)) |parent_global| {
                        local_mat = scene.incremental.mul4(scene.skin.invertMat4(parent_global.m), world_mat);
                    }
                }
            }
            lxf.translation = .{ local_mat[12], local_mat[13], local_mat[14] };
            lxf.rotation = extractQuatFromMat4(local_mat);
        }
    }
}
