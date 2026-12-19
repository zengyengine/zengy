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

    /// Returns this delta scaled by `weight`: the translation is multiplied by `weight` and the rotation is
    /// slerped from identity by `weight` (`pose.slerpShortestPath`, which clamps the factor to `[0, 1]`).
    /// A weight of `1` keeps the translation bit for bit. Pure; does not allocate.
    pub fn weighted(self: RootMotionDelta, weight: f32) RootMotionDelta {
        return .{
            .translation = .{
                self.translation[0] * weight,
                self.translation[1] * weight,
                self.translation[2] * weight,
            },
            .rotation = pose.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, self.rotation, weight),
        };
    }

    /// Returns `self` followed by `next`: translations add and rotations compose as
    /// `normalize(next.rotation * self.rotation)` (Hamilton product, `pose.quatMul`). Pure; does not allocate.
    pub fn then(self: RootMotionDelta, next: RootMotionDelta) RootMotionDelta {
        return .{
            .translation = .{
                self.translation[0] + next.translation[0],
                self.translation[1] + next.translation[1],
                self.translation[2] + next.translation[2],
            },
            .rotation = pose.normalizeQuat(pose.quatMul(
                pose.normalizeQuat(next.rotation),
                pose.normalizeQuat(self.rotation),
            )),
        };
    }

    /// Weighted combination of two deltas with the weight a pose blend uses: `a` weighted by `1 - w` followed
    /// by `b` weighted by `w`. `w` is clamped to `[0, 1]` and a non-finite `w` counts as `0`. At `w == 0` the
    /// result is `a` and at `w == 1` it is `b`, bit for bit. Pure; does not allocate.
    pub fn blend(a: RootMotionDelta, b: RootMotionDelta, w_in: f32) RootMotionDelta {
        const w: f32 = if (std.math.isFinite(w_in)) std.math.clamp(w_in, 0.0, 1.0) else 0.0;
        if (w <= 0.0) return a;
        if (w >= 1.0) return b;
        return a.weighted(1.0 - w).then(b.weighted(w));
    }

    /// Returns a finite delta: a translation with any non-finite component becomes zero, and the rotation is
    /// normalized (a degenerate or non-finite rotation becomes identity). Pure; does not allocate.
    pub fn sanitized(self: RootMotionDelta) RootMotionDelta {
        const finite = std.math.isFinite(self.translation[0]) and std.math.isFinite(self.translation[1]) and
            std.math.isFinite(self.translation[2]);
        return .{
            .translation = if (finite) self.translation else .{ 0.0, 0.0, 0.0 },
            .rotation = pose.normalizeQuat(self.rotation),
        };
    }

    /// Delta of one clip-sampled root between two sampled poses `prev` and `curr`, crossing `loop_delta` clip
    /// wraps (positive forward, negative in reverse, `0` for none). `clip_start` and `clip_end` are the root
    /// poses at clip time `0` and at the clip duration. Each forward wrap contributes `prev -> end` and
    /// `start -> curr` (plus whole cycles for extra wraps); each reverse wrap `prev -> start` and `end -> curr`.
    /// Same formula as `RootMotionExtractor.extractLoops`, without tracking state. Pure; does not allocate.
    pub fn between(
        prev: BonePose,
        curr: BonePose,
        loop_delta: i32,
        clip_start: BonePose,
        clip_end: BonePose,
    ) RootMotionDelta {
        var extractor: RootMotionExtractor = .{ .has_prev = true, .prev_pose = prev };
        return extractor.extractLoops(curr, loop_delta, clip_start, clip_end);
    }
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
