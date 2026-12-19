//! Skeletal bone pose math, shortest-path quaternion blending, additive pose math, and runtime pose buffers.

const std = @import("std");

/// Local-space TRS pose for a single bone or animatable node.
pub const BonePose = struct {
    translation: [3]f32 = .{ 0.0, 0.0, 0.0 },
    rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    scale: [3]f32 = .{ 1.0, 1.0, 1.0 },

    /// Identity TRS pose (zero translation, identity quaternion, unit scale).
    pub const identity: BonePose = .{};
};

/// Normalizes quaternion `(x, y, z, w)`, falling back to identity on zero/non-finite input.
pub fn normalizeQuat(q: [4]f32) [4]f32 {
    const len_sq = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
    if (!std.math.isFinite(len_sq) or len_sq <= 1e-12) return .{ 0.0, 0.0, 0.0, 1.0 };
    const inv = 1.0 / @sqrt(len_sq);
    return .{ q[0] * inv, q[1] * inv, q[2] * inv, q[3] * inv };
}

/// Returns the conjugate (inverse for unit quaternions) of `q`.
pub fn quatInverse(q: [4]f32) [4]f32 {
    const n = normalizeQuat(q);
    return .{ -n[0], -n[1], -n[2], n[3] };
}

/// Hamilton product `a * b` of two quaternions in `(x, y, z, w)` layout.
pub fn quatMul(a: [4]f32, b: [4]f32) [4]f32 {
    return .{
        a[3] * b[0] + a[0] * b[3] + a[1] * b[2] - a[2] * b[1],
        a[3] * b[1] - a[0] * b[2] + a[1] * b[3] + a[2] * b[0],
        a[3] * b[2] + a[0] * b[1] - a[1] * b[0] + a[2] * b[3],
        a[3] * b[3] - a[0] * b[0] - a[1] * b[1] - a[2] * b[2],
    };
}

/// Shortest-path spherical linear interpolation between two quaternions, returning a normalized quaternion.
pub fn slerpShortestPath(a_in: [4]f32, b_in: [4]f32, t_in: f32) [4]f32 {
    const t = if (std.math.isFinite(t_in)) std.math.clamp(t_in, 0.0, 1.0) else 0.0;
    const a = normalizeQuat(a_in);
    var b = normalizeQuat(b_in);

    var dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
    if (dot < 0.0) {
        dot = -dot;
        b = .{ -b[0], -b[1], -b[2], -b[3] };
    }
    dot = std.math.clamp(dot, 0.0, 1.0);

    if (dot > 0.9995) {
        return normalizeQuat(.{
            a[0] + (b[0] - a[0]) * t,
            a[1] + (b[1] - a[1]) * t,
            a[2] + (b[2] - a[2]) * t,
            a[3] + (b[3] - a[3]) * t,
        });
    }

    const theta_0 = std.math.acos(dot);
    const sin_theta_0 = @sin(theta_0);
    if (sin_theta_0 <= 1e-6) return a;
    const theta = theta_0 * t;
    const w0 = @sin(theta_0 - theta) / sin_theta_0;
    const w1 = @sin(theta) / sin_theta_0;
    return normalizeQuat(.{
        a[0] * w0 + b[0] * w1,
        a[1] * w0 + b[1] * w1,
        a[2] * w0 + b[2] * w1,
        a[3] * w0 + b[3] * w1,
    });
}

/// Blends two `BonePose`s linearly for translation/scale and with `slerpShortestPath` for rotation.
pub fn blendPose(a: BonePose, b: BonePose, t_in: f32) BonePose {
    const t = if (std.math.isFinite(t_in)) std.math.clamp(t_in, 0.0, 1.0) else 0.0;
    return .{
        .translation = .{
            a.translation[0] + (b.translation[0] - a.translation[0]) * t,
            a.translation[1] + (b.translation[1] - a.translation[1]) * t,
            a.translation[2] + (b.translation[2] - a.translation[2]) * t,
        },
        .rotation = slerpShortestPath(a.rotation, b.rotation, t),
        .scale = .{
            a.scale[0] + (b.scale[0] - a.scale[0]) * t,
            a.scale[1] + (b.scale[1] - a.scale[1]) * t,
            a.scale[2] + (b.scale[2] - a.scale[2]) * t,
        },
    };
}

/// Applies an additive pose relative to `ref_pose` onto `base` with `weight` in `[0, 1]`.
///
/// Rotation delta is the local-space difference `inverse(ref_pose) * additive`, slerped from identity by
/// `weight`, and composed onto `base.rotation` as `base * delta` (never raw quaternion summation), so applying
/// the layer to `ref_pose` itself reproduces `additive`.
pub fn addPose(base: BonePose, additive: BonePose, ref_pose: BonePose, weight_in: f32) BonePose {
    const w = if (std.math.isFinite(weight_in)) std.math.clamp(weight_in, 0.0, 1.0) else 0.0;
    if (w <= 0.0) return base;

    const delta_t = [3]f32{
        additive.translation[0] - ref_pose.translation[0],
        additive.translation[1] - ref_pose.translation[1],
        additive.translation[2] - ref_pose.translation[2],
    };
    const delta_s = [3]f32{
        additive.scale[0] - ref_pose.scale[0],
        additive.scale[1] - ref_pose.scale[1],
        additive.scale[2] - ref_pose.scale[2],
    };
    // `base * delta` post-multiplies, so the delta has to be taken on the same (local) side.
    const delta_r = normalizeQuat(quatMul(quatInverse(ref_pose.rotation), normalizeQuat(additive.rotation)));
    const weighted_r = slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, delta_r, w);

    return .{
        .translation = .{
            base.translation[0] + delta_t[0] * w,
            base.translation[1] + delta_t[1] * w,
            base.translation[2] + delta_t[2] * w,
        },
        .rotation = normalizeQuat(quatMul(normalizeQuat(base.rotation), weighted_r)),
        .scale = .{
            base.scale[0] + delta_s[0] * w,
            base.scale[1] + delta_s[1] * w,
            base.scale[2] + delta_s[2] * w,
        },
    };
}

/// Dynamic runtime pose buffer with per-bone rest-pose fallback and `TargetId` mapping.
pub const PoseBuffer = struct {
    poses: []BonePose = &.{},
    rest_poses: []BonePose = &.{},
    target_ids: []u64 = &.{},
    parent_indices: []?usize = &.{},
    parent_info_known: []bool = &.{},
    written: []bool = &.{},
    bone_count: usize = 0,
    allocator: ?std.mem.Allocator = null,

    /// Initializes a `PoseBuffer` with `count` bones and identity rest poses.
    pub fn init(allocator: std.mem.Allocator, count: usize) !PoseBuffer {
        var buf = PoseBuffer{ .allocator = allocator };
        if (count > 0) {
            try buf.resize(count);
        }
        return buf;
    }

    /// Initializes a `PoseBuffer` with `rest_poses.len` bones, copying `rest_poses` into both
    /// `rest_poses` and initial `poses`.
    pub fn initWithRest(allocator: std.mem.Allocator, rest_poses: []const BonePose) !PoseBuffer {
        const buf = try PoseBuffer.init(allocator, rest_poses.len);
        @memcpy(buf.rest_poses, rest_poses);
        @memcpy(buf.poses, rest_poses);
        return buf;
    }

    /// Releases all allocated slices and resets the buffer to empty.
    pub fn deinit(self: *PoseBuffer) void {
        if (self.allocator) |alloc| {
            if (self.poses.len > 0) alloc.free(self.poses);
            if (self.rest_poses.len > 0) alloc.free(self.rest_poses);
            if (self.target_ids.len > 0) alloc.free(self.target_ids);
            if (self.parent_indices.len > 0) alloc.free(self.parent_indices);
            if (self.parent_info_known.len > 0) alloc.free(self.parent_info_known);
            if (self.written.len > 0) alloc.free(self.written);
        }
        self.poses = &.{};
        self.rest_poses = &.{};
        self.target_ids = &.{};
        self.parent_indices = &.{};
        self.parent_info_known = &.{};
        self.written = &.{};
        self.bone_count = 0;
    }

    /// Resizes the buffer to `count` bones, preserving existing entries up to `min(old, new)`
    /// and initializing new entries to identity rest pose.
    pub fn resize(self: *PoseBuffer, count: usize) !void {
        if (count == self.bone_count and self.poses.len == count) return;
        const alloc = self.allocator orelse return error.MissingAllocator;

        if (count == 0) {
            self.deinit();
            self.allocator = alloc;
            return;
        }

        const new_poses = try alloc.alloc(BonePose, count);
        errdefer alloc.free(new_poses);
        const new_rest = try alloc.alloc(BonePose, count);
        errdefer alloc.free(new_rest);
        const new_targets = try alloc.alloc(u64, count);
        errdefer alloc.free(new_targets);
        const new_parents = try alloc.alloc(?usize, count);
        errdefer alloc.free(new_parents);
        const new_parent_info = try alloc.alloc(bool, count);
        errdefer alloc.free(new_parent_info);
        const new_written = try alloc.alloc(bool, count);
        errdefer alloc.free(new_written);

        const keep = @min(self.bone_count, count);
        if (keep > 0) {
            @memcpy(new_poses[0..keep], self.poses[0..keep]);
            @memcpy(new_rest[0..keep], self.rest_poses[0..keep]);
            @memcpy(new_targets[0..keep], self.target_ids[0..keep]);
            @memcpy(new_parents[0..keep], self.parent_indices[0..keep]);
            @memcpy(new_parent_info[0..keep], self.parent_info_known[0..keep]);
            @memcpy(new_written[0..keep], self.written[0..keep]);
        }
        for (keep..count) |i| {
            new_poses[i] = BonePose.identity;
            new_rest[i] = BonePose.identity;
            new_targets[i] = 0;
            new_parents[i] = null;
            new_parent_info[i] = false;
            new_written[i] = false;
        }

        if (self.poses.len > 0) alloc.free(self.poses);
        if (self.rest_poses.len > 0) alloc.free(self.rest_poses);
        if (self.target_ids.len > 0) alloc.free(self.target_ids);
        if (self.parent_indices.len > 0) alloc.free(self.parent_indices);
        if (self.parent_info_known.len > 0) alloc.free(self.parent_info_known);
        if (self.written.len > 0) alloc.free(self.written);

        self.poses = new_poses;
        self.rest_poses = new_rest;
        self.target_ids = new_targets;
        self.parent_indices = new_parents;
        self.parent_info_known = new_parent_info;
        self.written = new_written;
        self.bone_count = count;
    }

    /// Copies all bone poses, rest poses, target IDs, and written flags from `other`,
    /// resizing `self` if needed.
    pub fn copyFrom(self: *PoseBuffer, other: *const PoseBuffer) !void {
        if (self.bone_count != other.bone_count) {
            try self.resize(other.bone_count);
        }
        if (other.bone_count > 0) {
            @memcpy(self.poses[0..other.bone_count], other.poses[0..other.bone_count]);
            @memcpy(self.rest_poses[0..other.bone_count], other.rest_poses[0..other.bone_count]);
            @memcpy(self.target_ids[0..other.bone_count], other.target_ids[0..other.bone_count]);
            @memcpy(self.parent_indices[0..other.bone_count], other.parent_indices[0..other.bone_count]);
            @memcpy(self.parent_info_known[0..other.bone_count], other.parent_info_known[0..other.bone_count]);
            @memcpy(self.written[0..other.bone_count], other.written[0..other.bone_count]);
        }
    }

    /// Associates `target_id` with `bone_idx`.
    pub fn setTargetId(self: *PoseBuffer, bone_idx: usize, target_id: u64) void {
        if (bone_idx >= self.bone_count) return;
        self.target_ids[bone_idx] = target_id;
    }

    /// Returns the bone index matching `target_id`, or `null` if not found.
    pub fn findBoneByTargetId(self: *const PoseBuffer, target_id: u64) ?usize {
        for (self.target_ids[0..self.bone_count], 0..) |tid, i| {
            if (tid == target_id) return i;
        }
        return null;
    }

    /// Records the direct parent bone slot, or null for a root/out-of-pose parent.
    /// Call for every slot before using hierarchy-dependent graph modifiers.
    pub fn setParentIndex(self: *PoseBuffer, bone_idx: usize, parent_idx: ?usize) void {
        if (bone_idx >= self.bone_count or (parent_idx != null and parent_idx.? >= self.bone_count)) return;
        self.parent_indices[bone_idx] = parent_idx;
        self.parent_info_known[bone_idx] = true;
    }

    /// Returns whether direct parent metadata was recorded for this bone.
    pub fn hasParentInfo(self: *const PoseBuffer, bone_idx: usize) bool {
        return bone_idx < self.bone_count and self.parent_info_known[bone_idx];
    }

    /// Returns the direct parent bone slot, or null for a root/out-of-pose parent.
    pub fn parentIndex(self: *const PoseBuffer, bone_idx: usize) ?usize {
        if (!self.hasParentInfo(bone_idx)) return null;
        return self.parent_indices[bone_idx];
    }

    /// Sets the rest pose for `bone_idx` and initializes its current pose if unwritten.
    pub fn setRestPose(self: *PoseBuffer, bone_idx: usize, rest: BonePose) void {
        if (bone_idx >= self.bone_count) return;
        self.rest_poses[bone_idx] = rest;
        if (!self.written[bone_idx]) {
            self.poses[bone_idx] = rest;
        }
    }

    /// Writes `pose` to `bone_idx` and marks it as populated.
    pub fn setPose(self: *PoseBuffer, bone_idx: usize, pose: BonePose) void {
        if (bone_idx >= self.bone_count) return;
        self.poses[bone_idx] = pose;
        self.written[bone_idx] = true;
    }

    /// Returns the active pose for `bone_idx`, falling back to its rest pose if unwritten.
    pub fn getPose(self: *const PoseBuffer, bone_idx: usize) BonePose {
        if (bone_idx >= self.bone_count) return BonePose.identity;
        return if (self.written[bone_idx]) self.poses[bone_idx] else self.rest_poses[bone_idx];
    }

    /// Resets all bones to their rest poses and clears written flags.
    pub fn resetToRest(self: *PoseBuffer) void {
        for (0..self.bone_count) |i| {
            self.poses[i] = self.rest_poses[i];
            self.written[i] = false;
        }
    }

    /// Blends `other` onto `self` by `weight` in `[0, 1]` for all bones in range.
    pub fn blendWith(self: *PoseBuffer, other: *const PoseBuffer, weight: f32) void {
        const n = @min(self.bone_count, other.bone_count);
        for (0..n) |i| {
            const a = self.getPose(i);
            const b = other.getPose(i);
            self.setPose(i, blendPose(a, b, weight));
        }
    }

    /// Applies `additive` relative to `ref_buf` onto `self` with `weight` in `[0, 1]`.
    pub fn addWith(self: *PoseBuffer, additive: *const PoseBuffer, ref_buf: *const PoseBuffer, weight: f32) void {
        const n = @min(self.bone_count, @min(additive.bone_count, ref_buf.bone_count));
        for (0..n) |i| {
            const base = self.getPose(i);
            const add_p = additive.getPose(i);
            const ref_p = ref_buf.getPose(i);
            self.setPose(i, addPose(base, add_p, ref_p, weight));
        }
    }
};
