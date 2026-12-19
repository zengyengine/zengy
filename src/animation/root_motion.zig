//! Root motion delta extraction and visual root displacement zeroing.

const std = @import("std");
const pose = @import("pose.zig");
const BonePose = pose.BonePose;

/// Per-step root motion displacement extracted from an animated root bone.
pub const RootMotionDelta = struct {
    translation: [3]f32 = .{ 0.0, 0.0, 0.0 },
    rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },

    /// Zero translation and identity rotation delta.
    pub const zero: RootMotionDelta = .{};
};

/// Extracts frame-to-frame root motion deltas from a root bone pose, handling single or multi-loop
/// wraps cleanly and resetting visual root displacement back to its rest pose so motion is never double-applied.
pub const RootMotionExtractor = struct {
    has_prev: bool = false,
    prev_pose: BonePose = BonePose.identity,
    prev_state_id: ?u32 = null,

    /// Resets extractor tracking state (for example on state transition or teleport).
    pub fn reset(self: *RootMotionExtractor) void {
        self.has_prev = false;
        self.prev_pose = BonePose.identity;
        self.prev_state_id = null;
    }

    /// Resets tracking state if `state_id` differs from the previously tracked state.
    pub fn notifyState(self: *RootMotionExtractor, state_id: u32) void {
        if (self.prev_state_id == null or self.prev_state_id.? != state_id) {
            self.has_prev = false;
            self.prev_pose = BonePose.identity;
            self.prev_state_id = state_id;
        }
    }

    /// Extracts the root motion delta from `prev_pose` to `current_pose`, supporting single-loop wraps.
    pub fn extract(
        self: *RootMotionExtractor,
        current_pose: BonePose,
        wrapped: bool,
        clip_start: BonePose,
        clip_end: BonePose,
    ) RootMotionDelta {
        return self.extractLoops(current_pose, if (wrapped) 1 else 0, clip_start, clip_end);
    }

    /// Extracts the root motion delta using `prev_time` and `curr_time` over `duration_s`
    /// to compute the exact `@floor(curr_time / duration_s)` loop delta.
    pub fn extractWithTime(
        self: *RootMotionExtractor,
        prev_time: f32,
        curr_time: f32,
        duration_s: f32,
        current_pose: BonePose,
        clip_start: BonePose,
        clip_end: BonePose,
    ) RootMotionDelta {
        var loop_delta: i32 = 0;
        if (std.math.isFinite(duration_s) and duration_s > 0.0 and
            std.math.isFinite(prev_time) and std.math.isFinite(curr_time))
        {
            // A long-running state time (or a tiny clip) can push the loop index past `i32`; clamp it
            // before converting. In range this is the same f32 arithmetic as before.
            const limit: f32 = 1_073_741_824.0; // 2^30, so the difference of two clamped values fits i32.
            const prev_loop: i32 = @intFromFloat(std.math.clamp(@floor(prev_time / duration_s), -limit, limit));
            const curr_loop: i32 = @intFromFloat(std.math.clamp(@floor(curr_time / duration_s), -limit, limit));
            loop_delta = curr_loop - prev_loop;
        }
        return self.extractLoops(current_pose, loop_delta, clip_start, clip_end);
    }

    /// Extracts the root motion delta across `loop_delta` clip wraps (positive for forward loops,
    /// negative for reverse loops, `0` for no wrap).
    pub fn extractLoops(
        self: *RootMotionExtractor,
        current_pose: BonePose,
        loop_delta: i32,
        clip_start: BonePose,
        clip_end: BonePose,
    ) RootMotionDelta {
        if (!self.has_prev) {
            self.prev_pose = current_pose;
            self.has_prev = true;
            return RootMotionDelta.zero;
        }

        const delta: RootMotionDelta = if (loop_delta == 0) blk: {
            const dt = [3]f32{
                current_pose.translation[0] - self.prev_pose.translation[0],
                current_pose.translation[1] - self.prev_pose.translation[1],
                current_pose.translation[2] - self.prev_pose.translation[2],
            };
            const dr = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(current_pose.rotation),
                pose.quatInverse(self.prev_pose.rotation),
            ));
            break :blk .{ .translation = dt, .rotation = dr };
        } else if (loop_delta > 0) blk: {
            const extra_loops: f32 = @floatFromInt(loop_delta - 1);
            const loop_span_t = [3]f32{
                clip_end.translation[0] - clip_start.translation[0],
                clip_end.translation[1] - clip_start.translation[1],
                clip_end.translation[2] - clip_start.translation[2],
            };
            const dt = [3]f32{
                (clip_end.translation[0] - self.prev_pose.translation[0]) + loop_span_t[0] * extra_loops + (current_pose.translation[0] - clip_start.translation[0]),
                (clip_end.translation[1] - self.prev_pose.translation[1]) + loop_span_t[1] * extra_loops + (current_pose.translation[1] - clip_start.translation[1]),
                (clip_end.translation[2] - self.prev_pose.translation[2]) + loop_span_t[2] * extra_loops + (current_pose.translation[2] - clip_start.translation[2]),
            };
            const dr_end = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(clip_end.rotation),
                pose.quatInverse(self.prev_pose.rotation),
            ));
            const dr_loop = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(clip_end.rotation),
                pose.quatInverse(clip_start.rotation),
            ));
            const dr_start = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(current_pose.rotation),
                pose.quatInverse(clip_start.rotation),
            ));
            var dr = dr_end;
            const extra_count: usize = @intCast(@min(loop_delta - 1, 64));
            for (0..extra_count) |_| {
                dr = pose.normalizeQuat(pose.quatMul(dr_loop, dr));
            }
            dr = pose.normalizeQuat(pose.quatMul(dr_start, dr));
            break :blk .{ .translation = dt, .rotation = dr };
        } else blk: {
            const neg_loops = -loop_delta;
            const extra_loops: f32 = @floatFromInt(neg_loops - 1);
            const loop_span_t = [3]f32{
                clip_start.translation[0] - clip_end.translation[0],
                clip_start.translation[1] - clip_end.translation[1],
                clip_start.translation[2] - clip_end.translation[2],
            };
            const dt = [3]f32{
                (clip_start.translation[0] - self.prev_pose.translation[0]) + loop_span_t[0] * extra_loops + (current_pose.translation[0] - clip_end.translation[0]),
                (clip_start.translation[1] - self.prev_pose.translation[1]) + loop_span_t[1] * extra_loops + (current_pose.translation[1] - clip_end.translation[1]),
                (clip_start.translation[2] - self.prev_pose.translation[2]) + loop_span_t[2] * extra_loops + (current_pose.translation[2] - clip_end.translation[2]),
            };
            const dr_start = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(clip_start.rotation),
                pose.quatInverse(self.prev_pose.rotation),
            ));
            const dr_loop = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(clip_start.rotation),
                pose.quatInverse(clip_end.rotation),
            ));
            const dr_end = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(current_pose.rotation),
                pose.quatInverse(clip_end.rotation),
            ));
            var dr = dr_start;
            const extra_count: usize = @intCast(@min(neg_loops - 1, 64));
            for (0..extra_count) |_| {
                dr = pose.normalizeQuat(pose.quatMul(dr_loop, dr));
            }
            dr = pose.normalizeQuat(pose.quatMul(dr_end, dr));
            break :blk .{ .translation = dt, .rotation = dr };
        };

        self.prev_pose = current_pose;
        return delta;
    }

    /// Resets the visual translation and rotation of `root_pose` to `rest_pose` so extracted
    /// root motion is never double-applied while preserving non-identity bind/rest transforms.
    pub fn zeroVisualRoot(root_pose: *BonePose, rest_pose: BonePose) void {
        root_pose.translation = rest_pose.translation;
        root_pose.rotation = rest_pose.rotation;
    }
};
