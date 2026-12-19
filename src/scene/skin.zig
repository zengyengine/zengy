//! Renderer-agnostic skeletal skinning components and joint matrix palette computation.

const std = @import("std");
const engine = @import("engine");
const incremental = @import("incremental.zig");

/// Skeletal skin binding attached to a skinned mesh entity.
pub const SkinnedMesh = struct {
    allocator: std.mem.Allocator,
    joints: []engine.EntityHandle,
    inverse_bind_matrices: [][16]f32,

    pub fn init(
        allocator: std.mem.Allocator,
        joints: []const engine.EntityHandle,
        ibms: []const [16]f32,
    ) !SkinnedMesh {
        if (joints.len != ibms.len) return error.JointCountMismatch;
        const j_copy = try allocator.dupe(engine.EntityHandle, joints);
        errdefer allocator.free(j_copy);
        const ibm_copy = try allocator.dupe([16]f32, ibms);
        return .{
            .allocator = allocator,
            .joints = j_copy,
            .inverse_bind_matrices = ibm_copy,
        };
    }

    pub fn deinit(self: *SkinnedMesh) void {
        if (self.joints.len > 0) self.allocator.free(self.joints);
        if (self.inverse_bind_matrices.len > 0) self.allocator.free(self.inverse_bind_matrices);
    }

    pub fn onRemove(ctx: *engine.world.ComponentHookContext) void {
        if (ctx.value.len == @sizeOf(SkinnedMesh)) {
            var copy: SkinnedMesh = undefined;
            @memcpy(std.mem.asBytes(&copy), ctx.value);
            copy.deinit();
        }
    }

    pub const onReplace = onRemove;
};

/// Computed current and previous-frame joint matrix palettes (`mesh_inv * joint_global * ibm`).
pub const JointMatrices = struct {
    allocator: std.mem.Allocator,
    matrices: [][16]f32,
    prev_matrices: [][16]f32,

    pub fn init(allocator: std.mem.Allocator, count: usize) !JointMatrices {
        const cur = try allocator.alloc([16]f32, count);
        errdefer allocator.free(cur);
        const prev = try allocator.alloc([16]f32, count);
        for (cur) |*m| m.* = incremental.identity4;
        for (prev) |*m| m.* = incremental.identity4;
        return .{
            .allocator = allocator,
            .matrices = cur,
            .prev_matrices = prev,
        };
    }

    pub fn deinit(self: *JointMatrices) void {
        if (self.matrices.len > 0) self.allocator.free(self.matrices);
        if (self.prev_matrices.len > 0) self.allocator.free(self.prev_matrices);
    }

    /// Resizes both palettes to `count` entries, keeping existing matrices and filling new ones with
    /// identity. On allocation failure the palettes are left unchanged.
    pub fn resize(self: *JointMatrices, count: usize) !void {
        if (self.matrices.len == count and self.prev_matrices.len == count) return;
        const cur = try self.allocator.alloc([16]f32, count);
        errdefer self.allocator.free(cur);
        const prev = try self.allocator.alloc([16]f32, count);
        for (cur, prev, 0..) |*c, *p, i| {
            c.* = if (i < self.matrices.len) self.matrices[i] else incremental.identity4;
            p.* = if (i < self.prev_matrices.len) self.prev_matrices[i] else incremental.identity4;
        }
        self.deinit();
        self.matrices = cur;
        self.prev_matrices = prev;
    }

    pub fn onRemove(ctx: *engine.world.ComponentHookContext) void {
        if (ctx.value.len == @sizeOf(JointMatrices)) {
            var copy: JointMatrices = undefined;
            @memcpy(std.mem.asBytes(&copy), ctx.value);
            copy.deinit();
        }
    }

    pub const onReplace = onRemove;
};

/// References the skeleton entity owning `JointMatrices` for multi-primitive skinned meshes.
pub const SkinBinding = struct {
    skeleton: engine.EntityHandle,
};

/// Computes the 4x4 inverse of a column-major affine/general 4x4 matrix.
pub fn invertMat4(m: [16]f32) [16]f32 {
    const a00 = m[0];
    const a01 = m[1];
    const a02 = m[2];
    const a03 = m[3];
    const a10 = m[4];
    const a11 = m[5];
    const a12 = m[6];
    const a13 = m[7];
    const a20 = m[8];
    const a21 = m[9];
    const a22 = m[10];
    const a23 = m[11];
    const a30 = m[12];
    const a31 = m[13];
    const a32 = m[14];
    const a33 = m[15];

    const b00 = a00 * a11 - a01 * a10;
    const b01 = a00 * a12 - a02 * a10;
    const b02 = a00 * a13 - a03 * a10;
    const b03 = a01 * a12 - a02 * a11;
    const b04 = a01 * a13 - a03 * a11;
    const b05 = a02 * a13 - a03 * a12;
    const b06 = a20 * a31 - a21 * a30;
    const b07 = a20 * a32 - a22 * a30;
    const b08 = a20 * a33 - a23 * a30;
    const b09 = a21 * a32 - a22 * a31;
    const b10 = a21 * a33 - a23 * a31;
    const b11 = a22 * a33 - a23 * a32;

    const det = b00 * b11 - b01 * b10 + b02 * b09 + b03 * b08 - b04 * b07 + b05 * b06;
    if (@abs(det) < 1e-12) return incremental.identity4;
    const inv_det = 1.0 / det;

    return .{
        (a11 * b11 - a12 * b10 + a13 * b09) * inv_det,
        (a02 * b10 - a01 * b11 - a03 * b09) * inv_det,
        (a31 * b05 - a32 * b04 + a33 * b03) * inv_det,
        (a22 * b04 - a21 * b05 - a23 * b03) * inv_det,
        (a12 * b08 - a10 * b11 - a13 * b07) * inv_det,
        (a00 * b11 - a02 * b08 + a03 * b07) * inv_det,
        (a32 * b02 - a30 * b05 - a33 * b01) * inv_det,
        (a20 * b05 - a22 * b02 + a23 * b01) * inv_det,
        (a10 * b10 - a11 * b08 + a13 * b06) * inv_det,
        (a01 * b08 - a00 * b10 - a03 * b06) * inv_det,
        (a30 * b04 - a31 * b02 + a33 * b00) * inv_det,
        (a21 * b02 - a20 * b04 - a23 * b00) * inv_det,
        (a11 * b07 - a10 * b09 - a12 * b06) * inv_det,
        (a00 * b09 - a01 * b07 + a02 * b06) * inv_det,
        (a31 * b01 - a30 * b03 - a32 * b00) * inv_det,
        (a20 * b03 - a21 * b01 + a22 * b00) * inv_det,
    };
}

/// Updates `JointMatrices` for every `SkinnedMesh` after `scene.propagate_local_3d`.
/// The palette is resized to the skin's joint count first, so a replaced `SkinnedMesh` with fewer
/// joints does not leave stale matrices in the slice a renderer uploads, and one with more joints
/// gets every joint computed. Newly added joints start with a previous-frame matrix equal to the
/// current one (no motion on their first frame).
pub fn updateJointMatricesSystem(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{
        .read = .{ SkinnedMesh, incremental.GlobalTransform3D },
        .write = .{JointMatrices},
    });
    defer q.deinit();
    while (q.next()) |row| {
        const sm = row.read(SkinnedMesh);
        const mesh_gt = row.read(incremental.GlobalTransform3D);
        const jm = row.write(JointMatrices);
        const joint_count = @min(sm.joints.len, sm.inverse_bind_matrices.len);
        const old_count = @min(jm.matrices.len, jm.prev_matrices.len);
        try jm.resize(joint_count);
        const count = joint_count;
        @memcpy(jm.prev_matrices[0..count], jm.matrices[0..count]);

        const mesh_inv = invertMat4(mesh_gt.m);
        for (0..count) |i| {
            const j_ent = sm.joints[i];
            const j_gt = if (ctx.world.getConst(j_ent, incremental.GlobalTransform3D)) |g| g.m else incremental.identity4;
            const world_to_mesh_joint = incremental.mul4(mesh_inv, j_gt);
            jm.matrices[i] = incremental.mul4(world_to_mesh_joint, sm.inverse_bind_matrices[i]);
            if (i >= old_count) jm.prev_matrices[i] = jm.matrices[i];
        }
    }
}
