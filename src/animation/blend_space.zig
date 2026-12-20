//! 1D and 2D animation blend spaces for parametric locomotion and directional blending.

const std = @import("std");
const pose = @import("pose.zig");

/// Single sample point in a `BlendSpace1D`.
pub const Sample1D = struct {
    position: f32,
    clip_id: u64,
};

/// Evaluation result for `BlendSpace1D.evaluate`.
pub const BlendResult1D = struct {
    clip_a: u64 = 0,
    clip_b: u64 = 0,
    /// Blend weight toward `clip_b` in `[0, 1]` (`0` = 100% `clip_a`, `1` = 100% `clip_b`).
    weight: f32 = 0.0,
    valid: bool = false,
};

/// 1D blend space over ordered sample points `{ position, clip_id }`.
pub const BlendSpace1D = struct {
    id: u32 = 0,
    name: []const u8 = "",
    /// Optional float parameter ID driving the 1D axis (`0` = unbound).
    param_x_id: u32 = 0,
    /// Sample points ordered by ascending `position`.
    samples: []const Sample1D = &.{},

    /// Evaluates the blend space at `value`, returning a weighted clip pair with edge clamping
    /// and safe handling of duplicate sample positions.
    pub fn evaluate(self: *const BlendSpace1D, value: f32) BlendResult1D {
        if (self.samples.len == 0) return .{};
        if (self.samples.len == 1 or !std.math.isFinite(value)) {
            const c = self.samples[0].clip_id;
            return .{ .clip_a = c, .clip_b = c, .weight = 0.0, .valid = true };
        }

        const first = self.samples[0];
        if (value <= first.position) {
            return .{ .clip_a = first.clip_id, .clip_b = first.clip_id, .weight = 0.0, .valid = true };
        }

        const last = self.samples[self.samples.len - 1];
        if (value >= last.position) {
            return .{ .clip_a = last.clip_id, .clip_b = last.clip_id, .weight = 0.0, .valid = true };
        }

        for (0..self.samples.len - 1) |i| {
            const a = self.samples[i];
            const b = self.samples[i + 1];
            if (value >= a.position and value <= b.position) {
                const span = b.position - a.position;
                if (span <= 1e-6) {
                    return .{ .clip_a = a.clip_id, .clip_b = b.clip_id, .weight = 0.0, .valid = true };
                }
                const w = std.math.clamp((value - a.position) / span, 0.0, 1.0);
                return .{ .clip_a = a.clip_id, .clip_b = b.clip_id, .weight = w, .valid = true };
            }
        }

        return .{ .clip_a = last.clip_id, .clip_b = last.clip_id, .weight = 0.0, .valid = true };
    }
};

/// Single sample point in a `BlendSpace2D`.
pub const Sample2D = struct {
    x: f32,
    y: f32,
    clip_id: u64,
};

/// Weighted clip contribution returned by `BlendSpace2D.evaluate`.
pub const WeightedClip = struct {
    clip_id: u64 = 0,
    weight: f32 = 0.0,
};

/// Evaluation result for `BlendSpace2D.evaluate` containing up to 4 normalized clip weights.
pub const BlendResult2D = struct {
    /// Maximum number of contributing clips returned per 2D evaluation.
    pub const MAX_CONTRIBUTORS: usize = 4;

    clips: [MAX_CONTRIBUTORS]WeightedClip = @splat(.{}),
    count: usize = 0,

    /// Blends the first `count` contributors into one pose. `poses[k]` is the pose of `clips[k]`, so the caller
    /// supplies at least `count` poses in contributor order.
    ///
    /// Formula. Let `w_k` be the normalized weight of contributor `k` and `W_0 = w_0`. The output starts at
    /// `poses[0]`; for each `k >= 1` with `w_k > 0`, with `W_k = W_{k-1} + w_k`, it becomes
    /// `pose.blendPose(out, poses[k], w_k / W_k)` when `W_k > 0`. Contributors with `w_k <= 0` are skipped.
    /// With no contributor the result is the identity pose. The loop mirrors the 2D branch of the controller's
    /// state sampling, so a single exact hit returns that sample's pose bit for bit. Does not allocate.
    pub fn blendPoses(self: *const BlendResult2D, poses: []const pose.BonePose) pose.BonePose {
        if (self.count == 0) return pose.BonePose.identity;
        std.debug.assert(poses.len >= self.count);
        var out = poses[0];
        var running: f32 = self.clips[0].weight;
        for (1..self.count) |k| {
            const w = self.clips[k].weight;
            if (w <= 0.0) continue;
            const next_total = running + w;
            if (next_total > 0.0) out = pose.blendPose(out, poses[k], w / next_total);
            running = next_total;
        }
        return out;
    }
};

/// 2D blend space over `(x, y)` sample points using normalized inverse-distance weighting.
pub const BlendSpace2D = struct {
    id: u32 = 0,
    name: []const u8 = "",
    /// Optional float parameter IDs driving the X and Y axes (`0` = unbound).
    param_x_id: u32 = 0,
    param_y_id: u32 = 0,
    samples: []const Sample2D = &.{},

    /// Evaluates the 2D blend space at `(x, y)`, returning up to 4 normalized clip weights.
    /// Exact sample hits return a single clip with weight `1.0`. Degenerate (collinear or coincident)
    /// layouts are handled safely without NaNs or division by zero.
    pub fn evaluate(self: *const BlendSpace2D, x: f32, y: f32) BlendResult2D {
        var out = BlendResult2D{};
        if (self.samples.len == 0) return out;
        if (!std.math.isFinite(x) or !std.math.isFinite(y)) {
            out.clips[0] = .{ .clip_id = self.samples[0].clip_id, .weight = 1.0 };
            out.count = 1;
            return out;
        }
        if (self.samples.len == 1) {
            out.clips[0] = .{ .clip_id = self.samples[0].clip_id, .weight = 1.0 };
            out.count = 1;
            return out;
        }

        const eps_sq: f32 = 1e-8;
        // Check for exact hit first.
        for (self.samples) |s| {
            const dx = x - s.x;
            const dy = y - s.y;
            const d2 = dx * dx + dy * dy;
            if (d2 <= eps_sq) {
                out.clips[0] = .{ .clip_id = s.clip_id, .weight = 1.0 };
                out.count = 1;
                return out;
            }
        }

        // Select up to MAX_CONTRIBUTORS nearest samples (insertion sort into small fixed array).
        var best_idx: [BlendResult2D.MAX_CONTRIBUTORS]usize = @splat(0);
        var best_d2: [BlendResult2D.MAX_CONTRIBUTORS]f32 = @splat(std.math.inf(f32));
        var k: usize = 0;

        for (self.samples, 0..) |s, idx| {
            const dx = x - s.x;
            const dy = y - s.y;
            const d2 = dx * dx + dy * dy;
            if (!std.math.isFinite(d2)) continue;

            var pos: usize = k;
            while (pos > 0 and d2 < best_d2[pos - 1]) : (pos -= 1) {}
            if (pos < BlendResult2D.MAX_CONTRIBUTORS) {
                const limit = @min(k, BlendResult2D.MAX_CONTRIBUTORS - 1);
                var j: usize = limit;
                while (j > pos) : (j -= 1) {
                    best_d2[j] = best_d2[j - 1];
                    best_idx[j] = best_idx[j - 1];
                }
                best_d2[pos] = d2;
                best_idx[pos] = idx;
                if (k < BlendResult2D.MAX_CONTRIBUTORS) k += 1;
            }
        }

        if (k == 0) return out;

        var total_w: f32 = 0.0;
        for (0..k) |i| {
            const inv_d = 1.0 / @max(best_d2[i], eps_sq);
            out.clips[i] = .{
                .clip_id = self.samples[best_idx[i]].clip_id,
                .weight = inv_d,
            };
            total_w += inv_d;
        }
        out.count = k;

        if (total_w > 0.0 and std.math.isFinite(total_w)) {
            for (0..k) |i| {
                out.clips[i].weight /= total_w;
            }
        } else {
            const uniform = 1.0 / @as(f32, @floatFromInt(k));
            for (0..k) |i| {
                out.clips[i].weight = uniform;
            }
        }

        return out;
    }
};
