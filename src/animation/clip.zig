//! Target-addressed animation clips, interpolation (step, linear, cubic spline),
//! and deterministic sampling.

const std = @import("std");

/// Stable 64-bit identifier derived from a bone/node name path from the player root.
pub const TargetId = u64;

/// Computes a deterministic 64-bit FNV-1a `TargetId` from a slice of node names,
/// length-prefixing each segment so `"Arm/Hand"` never collides with `&.{ "Arm", "Hand" }`.
pub fn targetIdFromPath(names: []const []const u8) TargetId {
    var h: u64 = 0xcbf29ce484222325;
    const prime: u64 = 0x100000001b3;
    for (names) |name| {
        var len_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &len_bytes, @intCast(name.len), .little);
        for (len_bytes) |b| {
            h ^= b;
            h *%= prime;
        }
        for (name) |b| {
            h ^= b;
            h *%= prime;
        }
    }
    return h;
}

/// Computes a `TargetId` from a single node name.
pub fn targetIdFromName(name: []const u8) TargetId {
    return targetIdFromPath(&.{name});
}

/// Keyframe interpolation mode matching glTF 2.0 semantics.
pub const Interpolation = enum {
    step,
    linear,
    cubic_spline,
};

/// Transform or morph property targeted by a track.
pub const TrackPath = enum {
    translation,
    rotation,
    scale,
    weights,
};

/// Typed keyframe curve storage. For `cubic_spline`, `values` stores
/// `[in_tangent, value, out_tangent]` triplets per timestamp.
pub const Curve = union(enum) {
    vec3: struct {
        times: []f32,
        values: [][3]f32,
        interp: Interpolation = .linear,
    },
    quat: struct {
        times: []f32,
        values: [][4]f32,
        interp: Interpolation = .linear,
    },
    scalar: struct {
        times: []f32,
        values: []f32,
        interp: Interpolation = .linear,
    },
    weights: struct {
        times: []f32,
        /// Flattened `[time_idx * stride + morph_idx]` values. For `cubic_spline` each keyframe stores
        /// `stride` in-tangents, then `stride` values, then `stride` out-tangents (the glTF layout), so the
        /// element is `values[(time_idx * 3 + part) * stride + morph_idx]`.
        values: []f32,
        /// Number of morph target weights per keyframe.
        stride: usize,
        interp: Interpolation = .linear,
    },

    pub fn deinit(self: *Curve, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .vec3 => |c| {
                allocator.free(c.times);
                allocator.free(c.values);
            },
            .quat => |c| {
                allocator.free(c.times);
                allocator.free(c.values);
            },
            .scalar => |c| {
                allocator.free(c.times);
                allocator.free(c.values);
            },
            .weights => |c| {
                allocator.free(c.times);
                allocator.free(c.values);
            },
        }
    }
};

/// Single animated channel targeting a `TargetId`.
pub const Track = struct {
    target: TargetId,
    path: TrackPath,
    curve: Curve,
};

/// Timeline event placed on an `AnimationClip`.
pub const ClipEvent = struct {
    time_s: f32,
    name: []const u8,
    payload: []const u8 = "",
};

/// Sampled local pose contribution for a single `TargetId`.
pub const TargetSample = struct {
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
    has_translation: bool = false,
    has_rotation: bool = false,
    has_scale: bool = false,
};

/// Owned, renderer-independent animation clip keyed by `TargetId`.
pub const AnimationClip = struct {
    allocator: std.mem.Allocator,
    name: ?[]u8 = null,
    duration_s: f32,
    tracks: std.ArrayList(Track) = .empty,
    events: std.ArrayList(ClipEvent) = .empty,
    /// Fast lookup from `TargetId` to track indices in `tracks`.
    target_index: std.AutoHashMapUnmanaged(TargetId, std.ArrayList(usize)) = .empty,

    pub fn init(allocator: std.mem.Allocator, duration_s: f32, name: ?[]const u8) !AnimationClip {
        if (!std.math.isFinite(duration_s) or duration_s < 0) return error.InvalidClipDuration;
        const owned_name = if (name) |n| try allocator.dupe(u8, n) else null;
        return .{
            .allocator = allocator,
            .name = owned_name,
            .duration_s = duration_s,
        };
    }

    pub fn deinit(self: *AnimationClip) void {
        if (self.name) |n| self.allocator.free(n);
        for (self.tracks.items) |*t| t.curve.deinit(self.allocator);
        self.tracks.deinit(self.allocator);
        for (self.events.items) |ev| {
            self.allocator.free(@constCast(ev.name));
            self.allocator.free(@constCast(ev.payload));
        }
        self.events.deinit(self.allocator);
        var it = self.target_index.valueIterator();
        while (it.next()) |list| list.deinit(self.allocator);
        self.target_index.deinit(self.allocator);
    }

    pub fn addVec3Track(
        self: *AnimationClip,
        target: TargetId,
        path: TrackPath,
        times: []const f32,
        values: []const [3]f32,
        interp: Interpolation,
    ) !void {
        if (path != .translation and path != .scale) return error.ChannelValueMismatch;
        try validateTimes(times, self.duration_s);
        const expected = if (interp == .cubic_spline) times.len * 3 else times.len;
        if (values.len != expected) return error.InvalidKeyframeCount;

        const t_copy = try self.allocator.dupe(f32, times);
        errdefer self.allocator.free(t_copy);
        const v_copy = try self.allocator.dupe([3]f32, values);
        errdefer self.allocator.free(v_copy);

        try self.appendTrack(.{
            .target = target,
            .path = path,
            .curve = .{ .vec3 = .{ .times = t_copy, .values = v_copy, .interp = interp } },
        });
    }

    pub fn addQuatTrack(
        self: *AnimationClip,
        target: TargetId,
        times: []const f32,
        values: []const [4]f32,
        interp: Interpolation,
    ) !void {
        try validateTimes(times, self.duration_s);
        const expected = if (interp == .cubic_spline) times.len * 3 else times.len;
        if (values.len != expected) return error.InvalidKeyframeCount;

        const t_copy = try self.allocator.dupe(f32, times);
        errdefer self.allocator.free(t_copy);
        const v_copy = try self.allocator.dupe([4]f32, values);
        errdefer self.allocator.free(v_copy);
        if (interp != .cubic_spline) {
            for (v_copy) |*q| q.* = normalizeQuat(q.*);
        }

        try self.appendTrack(.{
            .target = target,
            .path = .rotation,
            .curve = .{ .quat = .{ .times = t_copy, .values = v_copy, .interp = interp } },
        });
    }

    /// Adds a morph target weights track for `target`. `stride` is the number of morph targets; `values`
    /// holds `stride` weights per keyframe (`3 * stride` per keyframe for `cubic_spline`: in-tangents,
    /// values, out-tangents). Errors: `InvalidKeyframeTime` for unsorted, non-finite or out-of-clip times,
    /// `EmptyTrack` for no keyframes, `InvalidKeyframeCount` for a zero stride or a value count that does
    /// not match. The inputs are copied; the clip is unchanged on error.
    pub fn addWeightsTrack(
        self: *AnimationClip,
        target: TargetId,
        times: []const f32,
        values: []const f32,
        stride: usize,
        interp: Interpolation,
    ) !void {
        try validateTimes(times, self.duration_s);
        if (stride == 0) return error.InvalidKeyframeCount;
        const per_key = if (interp == .cubic_spline) stride * 3 else stride;
        const expected = std.math.mul(usize, times.len, per_key) catch return error.InvalidKeyframeCount;
        if (values.len != expected) return error.InvalidKeyframeCount;

        const t_copy = try self.allocator.dupe(f32, times);
        errdefer self.allocator.free(t_copy);
        const v_copy = try self.allocator.dupe(f32, values);
        errdefer self.allocator.free(v_copy);

        try self.appendTrack(.{
            .target = target,
            .path = .weights,
            .curve = .{ .weights = .{ .times = t_copy, .values = v_copy, .stride = stride, .interp = interp } },
        });
    }

    pub fn addEvent(self: *AnimationClip, event: ClipEvent) !void {
        if (!std.math.isFinite(event.time_s) or event.time_s < 0 or event.time_s > self.duration_s) {
            return error.InvalidEventTime;
        }
        const name = try self.allocator.dupe(u8, event.name);
        errdefer self.allocator.free(name);
        const payload = try self.allocator.dupe(u8, event.payload);
        errdefer self.allocator.free(payload);
        try self.events.append(self.allocator, .{ .time_s = event.time_s, .name = name, .payload = payload });
        var idx = self.events.items.len - 1;
        while (idx > 0 and self.events.items[idx - 1].time_s > self.events.items[idx].time_s) : (idx -= 1) {
            std.mem.swap(ClipEvent, &self.events.items[idx - 1], &self.events.items[idx]);
        }
    }

    fn appendTrack(self: *AnimationClip, track: Track) !void {
        try self.tracks.ensureUnusedCapacity(self.allocator, 1);
        const gop = try self.target_index.getOrPut(self.allocator, track.target);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.ensureUnusedCapacity(self.allocator, 1);

        const track_idx = self.tracks.items.len;
        self.tracks.appendAssumeCapacity(track);
        gop.value_ptr.appendAssumeCapacity(track_idx);
    }

    /// Samples the translation, rotation and scale tracks targeting `target` at `time_s`. Morph target
    /// weights tracks are read with `sampleWeights`.
    pub fn sampleTarget(self: *const AnimationClip, target: TargetId, time_s: f32) TargetSample {
        var out: TargetSample = .{};
        const list = self.target_index.get(target) orelse return out;
        const t = std.math.clamp(time_s, 0.0, self.duration_s);
        for (list.items) |ti| {
            const tr = self.tracks.items[ti];
            switch (tr.curve) {
                .vec3 => |c| {
                    const v = sampleVec3(c.times, c.values, c.interp, t);
                    if (tr.path == .translation) {
                        out.translation = v;
                        out.has_translation = true;
                    } else if (tr.path == .scale) {
                        out.scale = v;
                        out.has_scale = true;
                    }
                },
                .quat => |c| {
                    out.rotation = sampleQuat(c.times, c.values, c.interp, t);
                    out.has_rotation = true;
                },
                else => {},
            }
        }
        return out;
    }

    /// Samples the morph target weights track of `target` at `time_s` (clamped to the clip) into `out`.
    /// Writes `min(stride, out.len)` weights and returns that count; returns `0` and leaves `out`
    /// untouched when `target` has no weights track. If several weights tracks target the same
    /// `target`, the last one added wins.
    pub fn sampleWeights(self: *const AnimationClip, target: TargetId, time_s: f32, out: []f32) usize {
        const list = self.target_index.get(target) orelse return 0;
        const t = std.math.clamp(time_s, 0.0, self.duration_s);
        var written: usize = 0;
        for (list.items) |ti| {
            const tr = self.tracks.items[ti];
            switch (tr.curve) {
                .weights => |c| written = sampleWeightsCurve(c.times, c.values, c.stride, c.interp, t, out),
                else => {},
            }
        }
        return written;
    }
};

/// Samples a flattened weights curve (see `Curve.weights`) at `t` into `out`; returns the count written.
pub fn sampleWeightsCurve(times: []const f32, values: []const f32, stride: usize, interp: Interpolation, t: f32, out: []f32) usize {
    const n = @min(stride, out.len);
    const seg = findSegment(times, t);
    for (0..n) |k| {
        out[k] = if (seg.i0 == seg.i1)
            (if (interp == .cubic_spline) values[(seg.i0 * 3 + 1) * stride + k] else values[seg.i0 * stride + k])
        else switch (interp) {
            .step => values[seg.i0 * stride + k],
            .linear => blk: {
                const a = values[seg.i0 * stride + k];
                const b = values[seg.i1 * stride + k];
                break :blk a + (b - a) * seg.alpha;
            },
            .cubic_spline => blk: {
                const h = hermiteBasis(seg.alpha);
                const v0 = values[(seg.i0 * 3 + 1) * stride + k];
                const b0 = values[(seg.i0 * 3 + 2) * stride + k]; // out-tangent
                const a1 = values[(seg.i1 * 3 + 0) * stride + k]; // in-tangent
                const v1 = values[(seg.i1 * 3 + 1) * stride + k];
                break :blk h.h00 * v0 + h.h10 * seg.dt * b0 + h.h01 * v1 + h.h11 * seg.dt * a1;
            },
        };
    }
    return n;
}

fn validateTimes(times: []const f32, duration_s: f32) !void {
    if (times.len == 0) return error.EmptyTrack;
    var prev: f32 = -1.0;
    for (times) |t| {
        if (!std.math.isFinite(t) or t < 0.0 or t > duration_s or t <= prev) {
            return error.InvalidKeyframeTime;
        }
        prev = t;
    }
}

fn findSegment(times: []const f32, t: f32) struct { i0: usize, i1: usize, alpha: f32, dt: f32 } {
    if (t <= times[0] or times.len == 1) return .{ .i0 = 0, .i1 = 0, .alpha = 0, .dt = 0 };
    if (t >= times[times.len - 1]) {
        const last = times.len - 1;
        return .{ .i0 = last, .i1 = last, .alpha = 0, .dt = 0 };
    }
    var lo: usize = 0;
    var hi: usize = times.len - 1;
    while (lo + 1 < hi) {
        const mid = lo + (hi - lo) / 2;
        if (times[mid] <= t) lo = mid else hi = mid;
    }
    const dt = times[hi] - times[lo];
    const alpha = if (dt > 1e-8) (t - times[lo]) / dt else 0.0;
    return .{ .i0 = lo, .i1 = hi, .alpha = alpha, .dt = dt };
}

fn hermiteBasis(s: f32) struct { h00: f32, h10: f32, h01: f32, h11: f32 } {
    const s2 = s * s;
    const s3 = s2 * s;
    return .{
        .h00 = 2.0 * s3 - 3.0 * s2 + 1.0,
        .h10 = s3 - 2.0 * s2 + s,
        .h01 = -2.0 * s3 + 3.0 * s2,
        .h11 = s3 - s2,
    };
}

pub fn sampleVec3(times: []const f32, values: []const [3]f32, interp: Interpolation, t: f32) [3]f32 {
    const seg = findSegment(times, t);
    if (seg.i0 == seg.i1) {
        return if (interp == .cubic_spline) values[seg.i0 * 3 + 1] else values[seg.i0];
    }
    switch (interp) {
        .step => return values[seg.i0],
        .linear => {
            const a = values[seg.i0];
            const b = values[seg.i1];
            return .{
                a[0] + (b[0] - a[0]) * seg.alpha,
                a[1] + (b[1] - a[1]) * seg.alpha,
                a[2] + (b[2] - a[2]) * seg.alpha,
            };
        },
        .cubic_spline => {
            const h = hermiteBasis(seg.alpha);
            const v0 = values[seg.i0 * 3 + 1];
            const b0 = values[seg.i0 * 3 + 2]; // out-tangent
            const a1 = values[seg.i1 * 3 + 0]; // in-tangent
            const v1 = values[seg.i1 * 3 + 1];
            return .{
                h.h00 * v0[0] + h.h10 * seg.dt * b0[0] + h.h01 * v1[0] + h.h11 * seg.dt * a1[0],
                h.h00 * v0[1] + h.h10 * seg.dt * b0[1] + h.h01 * v1[1] + h.h11 * seg.dt * a1[1],
                h.h00 * v0[2] + h.h10 * seg.dt * b0[2] + h.h01 * v1[2] + h.h11 * seg.dt * a1[2],
            };
        },
    }
}

pub fn normalizeQuat(q: [4]f32) [4]f32 {
    const len2 = q[0] * q[0] + q[1] * q[1] + q[2] * q[2] + q[3] * q[3];
    if (len2 <= 1e-12 or !std.math.isFinite(len2)) return .{ 0, 0, 0, 1 };
    const inv = 1.0 / @sqrt(len2);
    return .{ q[0] * inv, q[1] * inv, q[2] * inv, q[3] * inv };
}

pub fn slerp(a_in: [4]f32, b_in: [4]f32, alpha: f32) [4]f32 {
    const a = normalizeQuat(a_in);
    var b = normalizeQuat(b_in);
    var dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
    if (dot < 0.0) {
        dot = -dot;
        b = .{ -b[0], -b[1], -b[2], -b[3] };
    }
    if (dot > 0.9995) {
        return normalizeQuat(.{
            a[0] + (b[0] - a[0]) * alpha,
            a[1] + (b[1] - a[1]) * alpha,
            a[2] + (b[2] - a[2]) * alpha,
            a[3] + (b[3] - a[3]) * alpha,
        });
    }
    const theta_0 = std.math.acos(std.math.clamp(dot, -1.0, 1.0));
    const theta = theta_0 * alpha;
    const sin_theta = @sin(theta);
    const sin_theta_0 = @sin(theta_0);
    const s0 = @cos(theta) - dot * sin_theta / sin_theta_0;
    const s1 = sin_theta / sin_theta_0;
    return normalizeQuat(.{
        s0 * a[0] + s1 * b[0],
        s0 * a[1] + s1 * b[1],
        s0 * a[2] + s1 * b[2],
        s0 * a[3] + s1 * b[3],
    });
}

pub fn sampleQuat(times: []const f32, values: []const [4]f32, interp: Interpolation, t: f32) [4]f32 {
    const seg = findSegment(times, t);
    if (seg.i0 == seg.i1) {
        return normalizeQuat(if (interp == .cubic_spline) values[seg.i0 * 3 + 1] else values[seg.i0]);
    }
    switch (interp) {
        .step => return normalizeQuat(values[seg.i0]),
        .linear => return slerp(values[seg.i0], values[seg.i1], seg.alpha),
        .cubic_spline => {
            const h = hermiteBasis(seg.alpha);
            const v0 = values[seg.i0 * 3 + 1];
            const b0 = values[seg.i0 * 3 + 2];
            const a1 = values[seg.i1 * 3 + 0];
            const v1 = values[seg.i1 * 3 + 1];
            return normalizeQuat(.{
                h.h00 * v0[0] + h.h10 * seg.dt * b0[0] + h.h01 * v1[0] + h.h11 * seg.dt * a1[0],
                h.h00 * v0[1] + h.h10 * seg.dt * b0[1] + h.h01 * v1[1] + h.h11 * seg.dt * a1[1],
                h.h00 * v0[2] + h.h10 * seg.dt * b0[2] + h.h01 * v1[2] + h.h11 * seg.dt * a1[2],
                h.h00 * v0[3] + h.h10 * seg.dt * b0[3] + h.h01 * v1[3] + h.h11 * seg.dt * a1[3],
            });
        },
    }
}
