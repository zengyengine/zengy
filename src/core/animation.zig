//! CPU animation clips, deterministic playback, pose blending, and skeleton transforms.

const std = @import("std");

/// Quaternion in `[x, y, z, w]` order.
pub const Quat = [4]f32;

/// Local translation, rotation, and scale for one animated node.
pub const Transform = struct {
    translation: [3]f32 = .{ 0, 0, 0 },
    rotation: Quat = .{ 0, 0, 0, 1 },
    scale: [3]f32 = .{ 1, 1, 1 },
};

/// Exact affine world transform with three column basis vectors and a translation.
pub const AffineTransform = struct {
    basis: [3][3]f32 = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    translation: [3]f32 = .{ 0, 0, 0 },

    /// Transforms a local-space point into world space.
    pub fn transformPoint(self: AffineTransform, point: [3]f32) [3]f32 {
        return .{
            self.translation[0] + self.basis[0][0] * point[0] + self.basis[1][0] * point[1] + self.basis[2][0] * point[2],
            self.translation[1] + self.basis[0][1] * point[0] + self.basis[1][1] * point[1] + self.basis[2][1] * point[2],
            self.translation[2] + self.basis[0][2] * point[0] + self.basis[1][2] * point[1] + self.basis[2][2] * point[2],
        };
    }
};

/// Transform channel animated by a clip track.
pub const Channel = enum { translation, rotation, scale };

/// Value at a keyframe; the tag must match its track's channel.
pub const Value = union(Channel) {
    translation: [3]f32,
    rotation: Quat,
    scale: [3]f32,
};

/// One timed channel sample.
pub const Keyframe = struct { time_s: f32, value: Value };

/// One event placed on a clip timeline.
pub const ClipEvent = struct { time_s: f32, name: []const u8, payload: []const u8 = "" };

pub const PlaybackDirection = enum { forward, reverse };

/// Borrowed event emitted by a player while crossing a clip event time.
pub const EmittedEvent = struct {
    name: []const u8,
    payload: []const u8,
    time_s: f32,
    direction: PlaybackDirection,
};

/// Playback behavior at clip boundaries.
pub const PlaybackMode = enum { once, looping };

/// Owned animation data independent of any renderer or asset backend.
pub const AnimationClip = struct {
    allocator: std.mem.Allocator,
    duration_s: f32,
    tracks: std.ArrayList(Track) = .empty,
    events: std.ArrayList(ClipEvent) = .empty,

    const Track = struct { bone_index: u32, channel: Channel, keyframes: []Keyframe };

    /// Creates an empty clip with a finite non-negative duration.
    pub fn init(allocator: std.mem.Allocator, duration_s: f32) !AnimationClip {
        if (!std.math.isFinite(duration_s) or duration_s < 0) return error.InvalidClipDuration;
        return .{ .allocator = allocator, .duration_s = duration_s };
    }

    /// Releases track keys and event strings owned by the clip.
    pub fn deinit(self: *AnimationClip) void {
        for (self.tracks.items) |track| self.allocator.free(track.keyframes);
        for (self.events.items) |event| {
            self.allocator.free(@constCast(event.name));
            self.allocator.free(@constCast(event.payload));
        }
        self.tracks.deinit(self.allocator);
        self.events.deinit(self.allocator);
    }

    /// Copies a strictly time-ordered keyframe track. Duplicate bone/channel tracks are rejected.
    pub fn addTrack(self: *AnimationClip, bone_index: u32, channel: Channel, keyframes: []const Keyframe) !void {
        if (keyframes.len == 0) return error.EmptyTrack;
        for (self.tracks.items) |track| if (track.bone_index == bone_index and track.channel == channel) return error.DuplicateTrack;
        var previous: f32 = -1;
        for (keyframes) |key| {
            if (!std.math.isFinite(key.time_s) or key.time_s < 0 or key.time_s > self.duration_s or key.time_s <= previous) return error.InvalidKeyframeTime;
            if (@as(Channel, key.value) != channel) return error.ChannelValueMismatch;
            if (!valueFinite(key.value)) return error.InvalidKeyframeValue;
            previous = key.time_s;
        }
        const owned = try self.allocator.dupe(Keyframe, keyframes);
        errdefer self.allocator.free(owned);
        if (channel == .rotation) for (owned) |*key| {
            const normalized = normalizeQuatChecked(key.value.rotation) orelse return error.InvalidQuaternion;
            key.value.rotation = normalized;
        };
        try self.tracks.append(self.allocator, .{ .bone_index = bone_index, .channel = channel, .keyframes = owned });
    }

    /// Copies an event and keeps events sorted by timestamp (stable for equal timestamps).
    pub fn addEvent(self: *AnimationClip, event: ClipEvent) !void {
        if (!std.math.isFinite(event.time_s) or event.time_s < 0 or event.time_s > self.duration_s) return error.InvalidEventTime;
        const name = try self.allocator.dupe(u8, event.name);
        errdefer self.allocator.free(name);
        const payload = try self.allocator.dupe(u8, event.payload);
        errdefer self.allocator.free(payload);
        try self.events.append(self.allocator, .{ .time_s = event.time_s, .name = name, .payload = payload });
        var index = self.events.items.len - 1;
        while (index > 0 and self.events.items[index - 1].time_s > self.events.items[index].time_s) : (index -= 1) {
            std.mem.swap(ClipEvent, &self.events.items[index - 1], &self.events.items[index]);
        }
    }

    /// Applies all tracks at `time_s` to the supplied pose. Untracked channels retain their values.
    pub fn sample(self: *const AnimationClip, time_s: f32, pose: []Transform) !void {
        if (!std.math.isFinite(time_s)) return error.InvalidSampleTime;
        for (self.tracks.items) |track| if (track.bone_index >= pose.len) return error.BoneIndexOutOfRange;
        const time = std.math.clamp(time_s, 0, self.duration_s);
        for (self.tracks.items) |track| {
            const value = sampleTrack(track.keyframes, time);
            switch (value) {
                .translation => |v| pose[track.bone_index].translation = v,
                .rotation => |v| pose[track.bone_index].rotation = v,
                .scale => |v| pose[track.bone_index].scale = v,
            }
        }
    }
};

/// Deterministic clip cursor. Event intervals are open at the starting time and closed at the ending time.
pub const AnimationPlayer = struct {
    time_s: f32 = 0,
    speed: f32 = 1,
    mode: PlaybackMode = .once,
    playing: bool = true,

    /// Moves through a clip and appends every crossed event. Large loop advances are bounded.
    pub fn advance(self: *AnimationPlayer, clip: *const AnimationClip, delta_s: f32, allocator: std.mem.Allocator, out_events: *std.ArrayList(EmittedEvent)) !void {
        var staged_player = self.*;
        var staged_events: std.ArrayList(EmittedEvent) = .empty;
        defer staged_events.deinit(allocator);
        try staged_player.advanceInPlace(clip, delta_s, allocator, &staged_events);
        try out_events.ensureUnusedCapacity(allocator, staged_events.items.len);
        out_events.appendSliceAssumeCapacity(staged_events.items);
        self.* = staged_player;
    }

    fn advanceInPlace(self: *AnimationPlayer, clip: *const AnimationClip, delta_s: f32, allocator: std.mem.Allocator, out_events: *std.ArrayList(EmittedEvent)) !void {
        if (!self.playing or !std.math.isFinite(delta_s) or delta_s <= 0 or !std.math.isFinite(self.speed) or self.speed == 0) return;
        if (clip.duration_s == 0) {
            if (self.mode == .once) self.playing = false;
            return;
        }
        var remaining = delta_s * self.speed;
        if (!std.math.isFinite(remaining)) return error.InvalidPlaybackDelta;
        if (self.mode == .once) {
            const next = std.math.clamp(self.time_s + remaining, 0, clip.duration_s);
            if (remaining > 0) try emitForward(clip, self.time_s, next, allocator, out_events) else try emitReverse(clip, self.time_s, next, allocator, out_events);
            self.time_s = next;
            if ((remaining > 0 and next == clip.duration_s) or (remaining < 0 and next == 0)) self.playing = false;
            return;
        }

        var wraps: usize = 0;
        while (remaining > 0) {
            const distance = clip.duration_s - self.time_s;
            const step = @min(remaining, distance);
            const next = self.time_s + step;
            try emitForward(clip, self.time_s, next, allocator, out_events);
            self.time_s = next;
            remaining -= step;
            if (self.time_s >= clip.duration_s) {
                self.time_s = 0;
                try emitAt(clip, 0, .forward, allocator, out_events);
                wraps += 1;
                if (wraps > 1024) return error.TooManyLoopWraps;
            }
        }
        while (remaining < 0) {
            const distance = self.time_s;
            const step = @min(-remaining, distance);
            const next = self.time_s - step;
            try emitReverse(clip, self.time_s, next, allocator, out_events);
            self.time_s = next;
            remaining += step;
            if (self.time_s <= 0) {
                self.time_s = clip.duration_s;
                try emitAt(clip, clip.duration_s, .reverse, allocator, out_events);
                wraps += 1;
                if (wraps > 1024) return error.TooManyLoopWraps;
            }
        }
    }

    /// Sets the playhead; non-finite values are rejected and finite values clamp to the clip.
    pub fn seek(self: *AnimationPlayer, clip: *const AnimationClip, time_s: f32) !void {
        if (!std.math.isFinite(time_s)) return error.InvalidSampleTime;
        self.time_s = std.math.clamp(time_s, 0, clip.duration_s);
    }
};

/// Bone definition with a parent index that must precede this bone in the skeleton array.
pub const Bone = struct { parent: ?u32 = null, bind_local: Transform = .{} };

/// Validated parent-before-child skeleton hierarchy.
pub const Skeleton = struct {
    allocator: std.mem.Allocator,
    bones: []Bone,

    /// Copies bones and validates topological parent order.
    pub fn init(allocator: std.mem.Allocator, bones: []const Bone) !Skeleton {
        for (bones, 0..) |bone, index| if (bone.parent) |parent| {
            if (@as(usize, parent) >= index) return error.InvalidBoneParent;
        };
        return .{ .allocator = allocator, .bones = try allocator.dupe(Bone, bones) };
    }

    /// Releases copied skeleton data.
    pub fn deinit(self: *Skeleton) void {
        self.allocator.free(self.bones);
    }

    /// Copies the bind pose to caller-owned local pose storage.
    pub fn bindPose(self: *const Skeleton, output: []Transform) !void {
        if (output.len != self.bones.len) return error.PoseSizeMismatch;
        for (self.bones, output) |bone, *target| target.* = bone.bind_local;
    }

    /// Computes exact global affine transforms in parent-before-child order without allocating.
    pub fn computeGlobalPose(self: *const Skeleton, local: []const Transform, output: []AffineTransform) !void {
        if (local.len != self.bones.len or output.len != self.bones.len) return error.PoseSizeMismatch;
        for (self.bones, 0..) |bone, index| {
            const local_affine = affineFromTransform(local[index]);
            output[index] = if (bone.parent) |parent| composeAffine(output[parent], local_affine) else local_affine;
        }
    }
};

/// Blends two local poses into caller-owned output using linear translation/scale and quaternion slerp.
pub fn blendPose(from: []const Transform, to: []const Transform, weight: f32, output: []Transform) !void {
    if (from.len != to.len or from.len != output.len) return error.PoseSizeMismatch;
    const alpha = std.math.clamp(if (std.math.isFinite(weight)) weight else 0, 0, 1);
    for (from, to, output) |a, b, *result| {
        result.* = .{
            .translation = lerp3(a.translation, b.translation, alpha),
            .rotation = slerp(a.rotation, b.rotation, alpha),
            .scale = lerp3(a.scale, b.scale, alpha),
        };
    }
}

fn sampleTrack(frames: []const Keyframe, time_s: f32) Value {
    if (time_s <= frames[0].time_s) return frames[0].value;
    if (time_s >= frames[frames.len - 1].time_s) return frames[frames.len - 1].value;
    var low: usize = 1;
    var high = frames.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (frames[mid].time_s < time_s) low = mid + 1 else high = mid;
    }
    const right = low;
    const left = right - 1;
    const alpha = (time_s - frames[left].time_s) / (frames[right].time_s - frames[left].time_s);
    return switch (frames[left].value) {
        .translation => |a| .{ .translation = lerp3(a, frames[right].value.translation, alpha) },
        .scale => |a| .{ .scale = lerp3(a, frames[right].value.scale, alpha) },
        .rotation => |a| .{ .rotation = slerp(a, frames[right].value.rotation, alpha) },
    };
}

fn valueFinite(value: Value) bool {
    return switch (value) {
        .translation, .scale => |v| finite3(v),
        .rotation => |v| finiteQuat(v),
    };
}

fn normalizeQuatChecked(q: Quat) ?Quat {
    var length_squared: f32 = 0;
    for (q) |component| {
        if (!std.math.isFinite(component)) return null;
        length_squared += component * component;
    }
    if (!std.math.isFinite(length_squared) or length_squared <= 1e-12) return null;
    const inverse_length = 1.0 / @sqrt(length_squared);
    return .{ q[0] * inverse_length, q[1] * inverse_length, q[2] * inverse_length, q[3] * inverse_length };
}

fn finite3(v: [3]f32) bool {
    return std.math.isFinite(v[0]) and std.math.isFinite(v[1]) and std.math.isFinite(v[2]);
}

fn finiteQuat(q: Quat) bool {
    return std.math.isFinite(q[0]) and std.math.isFinite(q[1]) and std.math.isFinite(q[2]) and std.math.isFinite(q[3]);
}

fn lerp3(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    return .{ a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t, a[2] + (b[2] - a[2]) * t };
}

fn dotQuat(a: Quat, b: Quat) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2] + a[3] * b[3];
}

fn normalizeQuat(q: Quat) Quat {
    const length = @sqrt(dotQuat(q, q));
    if (length <= 1e-8 or !std.math.isFinite(length)) return .{ 0, 0, 0, 1 };
    return .{ q[0] / length, q[1] / length, q[2] / length, q[3] / length };
}

fn slerp(a_raw: Quat, b_raw: Quat, t: f32) Quat {
    const a = normalizeQuat(a_raw);
    var b = normalizeQuat(b_raw);
    var cosine = dotQuat(a, b);
    if (cosine < 0) {
        b = .{ -b[0], -b[1], -b[2], -b[3] };
        cosine = -cosine;
    }
    if (cosine > 0.9995) return normalizeQuat(.{
        a[0] + (b[0] - a[0]) * t,
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
        a[3] + (b[3] - a[3]) * t,
    });
    const angle = std.math.acos(std.math.clamp(cosine, -1, 1));
    const sine = @sin(angle);
    const wa = @sin((1 - t) * angle) / sine;
    const wb = @sin(t * angle) / sine;
    return normalizeQuat(.{ a[0] * wa + b[0] * wb, a[1] * wa + b[1] * wb, a[2] * wa + b[2] * wb, a[3] * wa + b[3] * wb });
}

fn affineFromTransform(transform: Transform) AffineTransform {
    const q = normalizeQuat(transform.rotation);
    const x = q[0];
    const y = q[1];
    const z = q[2];
    const w = q[3];
    const x2 = x + x;
    const y2 = y + y;
    const z2 = z + z;
    return .{
        .basis = .{
            .{ (1 - (y * y2 + z * z2)) * transform.scale[0], (x * y2 + w * z2) * transform.scale[0], (x * z2 - w * y2) * transform.scale[0] },
            .{ (x * y2 - w * z2) * transform.scale[1], (1 - (x * x2 + z * z2)) * transform.scale[1], (y * z2 + w * x2) * transform.scale[1] },
            .{ (x * z2 + w * y2) * transform.scale[2], (y * z2 - w * x2) * transform.scale[2], (1 - (x * x2 + y * y2)) * transform.scale[2] },
        },
        .translation = transform.translation,
    };
}

fn composeAffine(parent: AffineTransform, local: AffineTransform) AffineTransform {
    var result = AffineTransform{};
    for (0..3) |column| for (0..3) |row| {
        result.basis[column][row] = parent.basis[0][row] * local.basis[column][0] +
            parent.basis[1][row] * local.basis[column][1] +
            parent.basis[2][row] * local.basis[column][2];
    };
    result.translation = parent.transformPoint(local.translation);
    return result;
}

fn emitForward(clip: *const AnimationClip, from: f32, to: f32, allocator: std.mem.Allocator, output: *std.ArrayList(EmittedEvent)) !void {
    for (clip.events.items) |event| if (event.time_s > from and event.time_s <= to) {
        try output.append(allocator, .{ .name = event.name, .payload = event.payload, .time_s = event.time_s, .direction = .forward });
    };
}

fn emitReverse(clip: *const AnimationClip, from: f32, to: f32, allocator: std.mem.Allocator, output: *std.ArrayList(EmittedEvent)) !void {
    var index = clip.events.items.len;
    while (index > 0) {
        index -= 1;
        const event = clip.events.items[index];
        if (event.time_s < from and event.time_s >= to) try output.append(allocator, .{ .name = event.name, .payload = event.payload, .time_s = event.time_s, .direction = .reverse });
    }
}

fn emitAt(clip: *const AnimationClip, time_s: f32, direction: PlaybackDirection, allocator: std.mem.Allocator, output: *std.ArrayList(EmittedEvent)) !void {
    for (clip.events.items) |event| if (event.time_s == time_s) {
        try output.append(allocator, .{ .name = event.name, .payload = event.payload, .time_s = event.time_s, .direction = direction });
    };
}
