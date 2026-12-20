//! ECS animation playback components (`AnimationPlayer`, `AnimationTarget`, `ActiveAnimation`).

const std = @import("std");
const engine = @import("engine");
const clip = @import("clip.zig");

/// Playback behavior at clip boundaries.
pub const PlaybackMode = enum {
    once,
    looping,
};

/// Clock source driving an `AnimationPlayer`.
pub const AnimationClock = enum {
    /// Advances during `.update` using `ctx.dt` (smooth visuals).
    frame,
    /// Advances during `.fixed_update` before `physics.sync_in` (deterministic gameplay/kinematics).
    fixed,
};

/// How an `AnimationPlayer` combines the weights of its active clips into a target's pose.
pub const AnimationBlendMode = enum {
    /// Clip weights are relative: each property is the weighted average of the active clips that animate it,
    /// divided by their total weight, so a single clip at any positive weight is applied in full. Properties no
    /// active clip animates keep their current value. This matches Bevy's blend nodes and Godot's default mixer.
    normalized,
    /// Clip weights are absolute and accumulate on top of the target's rest pose (`AnimationRestPose`, or
    /// `MorphWeights.rest_weights` for morph weights), like Godot's deterministic `AnimationMixer`. With total
    /// weight `w` of all active clips, each property is `blend(rest, average, min(w, 1))`, where `average` is the
    /// weighted average over every active clip and a clip that does not animate the property contributes the
    /// rest value at its weight. So `w < 1` stays partly at rest, `w == 0` yields the rest pose, and `w > 1`
    /// is normalized exactly like `.normalized` (except for the rest contribution of clips missing the track).
    /// Only properties animated by at least one active clip (of any weight) are written; a player with no
    /// active clips writes nothing. Rotations blend with shortest-path slerp. `AnimationGraph` evaluation and
    /// `Animator` controllers ignore this mode.
    from_rest,
};

/// Rest (initial) local pose of an animated node, used by `AnimationBlendMode.from_rest` players.
///
/// `spawnGltfScene` sets it on every node that receives an `AnimationTarget`, copied from the node's initial
/// `LocalTransform3D`. Place it next to an `AnimationTarget` for hand-built hierarchies. A target without this
/// component uses the identity TRS (zero translation, identity rotation, unit scale) as its rest pose.
/// `.normalized` players ignore it.
pub const AnimationRestPose = struct {
    translation: [3]f32 = .{ 0.0, 0.0, 0.0 },
    /// Unit quaternion in `(x, y, z, w)` layout.
    rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    scale: [3]f32 = .{ 1.0, 1.0, 1.0 },
};

/// Single active clip instance playing on an `AnimationPlayer`.
pub const ActiveAnimation = struct {
    clip_id: u64 = 0,
    weight: f32 = 1.0,
    /// Playback rate; negative values play the clip backwards.
    speed: f32 = 1.0,
    /// Current clip time in seconds.
    seek_time: f32 = 0.0,
    /// Clip time before the most recent advance; `null` until the clip has advanced once after `start`.
    /// A `.once` clip with negative `speed` that is still at `seek_time == 0.0` with no previous
    /// advance starts from the clip end, so a reverse one-shot plays fully instead of completing at once.
    last_seek_time: ?f32 = null,
    mode: PlaybackMode = .looping,
    paused: bool = false,
    completed: bool = false,
};

/// ECS component placed on the root entity of an animated hierarchy (e.g. glTF scene root).
pub const AnimationPlayer = struct {
    pub const MAX_ACTIVE: usize = 8;

    clock: AnimationClock = .frame,
    /// How active clip weights combine; `.normalized` (relative weights) by default. See `AnimationBlendMode`.
    blend_mode: AnimationBlendMode = .normalized,
    active: [MAX_ACTIVE]ActiveAnimation = @splat(.{}),
    active_count: usize = 0,

    /// Starts playback of `clip_id` if not already active (idempotent).
    /// Use `start` to explicitly restart an active clip from `0.0`.
    pub fn play(self: *AnimationPlayer, clip_id: u64, mode: PlaybackMode) void {
        for (self.active[0..self.active_count]) |*a| {
            if (a.clip_id == clip_id) {
                a.mode = mode;
                a.paused = false;
                return;
            }
        }
        self.start(clip_id, mode);
    }

    /// Starts or restarts playback of `clip_id` from `0.0` with weight `1.0`. A `.once` clip given a
    /// negative `speed` before its first advance plays backwards from the clip end instead.
    pub fn start(self: *AnimationPlayer, clip_id: u64, mode: PlaybackMode) void {
        for (self.active[0..self.active_count]) |*a| {
            if (a.clip_id == clip_id) {
                a.weight = 1.0;
                a.seek_time = 0.0;
                a.last_seek_time = null;
                a.mode = mode;
                a.paused = false;
                a.completed = false;
                return;
            }
        }
        if (self.active_count < MAX_ACTIVE) {
            self.active[self.active_count] = .{
                .clip_id = clip_id,
                .mode = mode,
            };
            self.active_count += 1;
        } else {
            self.active[0] = .{
                .clip_id = clip_id,
                .mode = mode,
            };
        }
    }

    /// Stops and removes `clip_id` from active playback.
    pub fn stop(self: *AnimationPlayer, clip_id: u64) void {
        var i: usize = 0;
        while (i < self.active_count) {
            if (self.active[i].clip_id == clip_id) {
                self.active[i] = self.active[self.active_count - 1];
                self.active_count -= 1;
            } else {
                i += 1;
            }
        }
    }

    pub fn stopAll(self: *AnimationPlayer) void {
        self.active_count = 0;
    }

    pub fn get(self: *AnimationPlayer, clip_id: u64) ?*ActiveAnimation {
        for (self.active[0..self.active_count]) |*a| {
            if (a.clip_id == clip_id) return a;
        }
        return null;
    }
};

/// Crossfade transition helper for `AnimationPlayer`.
pub const AnimationTransitions = struct {
    main_clip: ?u64 = null,
    fade_duration_s: f32 = 0.0,
    fade_elapsed_s: f32 = 0.0,
    start_clips: [AnimationPlayer.MAX_ACTIVE]u64 = @splat(0),
    start_weights: [AnimationPlayer.MAX_ACTIVE]f32 = @splat(0.0),
    start_count: usize = 0,

    fn findStartWeight(self: *const AnimationTransitions, clip_id: u64) f32 {
        for (self.start_clips[0..self.start_count], 0..) |cid, i| {
            if (cid == clip_id) return self.start_weights[i];
        }
        return 0.0;
    }

    /// Starts playing `clip_id` with a linear crossfade over `fade_duration_s`,
    /// preserving the current weights of any already-active clips (including `clip_id` itself).
    pub fn play(self: *AnimationTransitions, player: *AnimationPlayer, clip_id: u64, mode: PlaybackMode, fade_duration_s: f32) void {
        if (self.main_clip != null and self.main_clip.? == clip_id and player.get(clip_id) != null) return;
        const was_active = player.get(clip_id) != null;
        self.main_clip = clip_id;
        self.fade_duration_s = if (std.math.isFinite(fade_duration_s)) @max(fade_duration_s, 0.0) else 0.0;
        self.fade_elapsed_s = 0.0;
        player.play(clip_id, mode);
        if (self.fade_duration_s <= 0.0) {
            for (player.active[0..player.active_count]) |*a| {
                a.weight = if (a.clip_id == clip_id) 1.0 else 0.0;
            }
            self.start_count = 0;
            self.pruneZeroWeight(player);
        } else {
            self.start_count = player.active_count;
            for (player.active[0..player.active_count], 0..) |*a, i| {
                self.start_clips[i] = a.clip_id;
                if (a.clip_id == clip_id and !was_active) {
                    a.weight = 0.001;
                    self.start_weights[i] = 0.0;
                } else {
                    self.start_weights[i] = a.weight;
                }
            }
        }
    }

    /// Advances active crossfade weights by `dt` and prunes faded-out clips.
    pub fn update(self: *AnimationTransitions, player: *AnimationPlayer, dt: f32) void {
        if (self.fade_duration_s <= 0.0 or !std.math.isFinite(dt) or dt < 0.0) return;
        const main_id = self.main_clip orelse return;
        self.fade_elapsed_s = @min(self.fade_elapsed_s + dt, self.fade_duration_s);
        const alpha = self.fade_elapsed_s / self.fade_duration_s;
        for (player.active[0..player.active_count]) |*a| {
            const w0 = self.findStartWeight(a.clip_id);
            if (a.clip_id == main_id) {
                a.weight = w0 + (1.0 - w0) * alpha;
            } else {
                a.weight = w0 * (1.0 - alpha);
            }
        }
        if (alpha >= 1.0) {
            self.fade_duration_s = 0.0;
            self.start_count = 0;
            self.pruneZeroWeight(player);
        }
    }

    fn pruneZeroWeight(self: *AnimationTransitions, player: *AnimationPlayer) void {
        var i: usize = 0;
        while (i < player.active_count) {
            if (player.active[i].weight <= 0.0) {
                const last = player.active_count - 1;
                player.active[i] = player.active[last];
                self.start_weights[i] = self.start_weights[last];
                player.active_count = last;
            } else {
                i += 1;
            }
        }
    }
};

/// Bone/target mask restricting an animation node to a subset of `TargetId`s.
pub const AnimationMask = struct {
    pub const MAX_TARGETS: usize = 64;
    targets: [MAX_TARGETS]clip.TargetId = @splat(0),
    count: usize = 0,
    invert: bool = false,

    /// Adds `target` to the mask.
    pub fn add(self: *AnimationMask, target: clip.TargetId) void {
        if (self.count >= MAX_TARGETS) return;
        for (self.targets[0..self.count]) |t| {
            if (t == target) return;
        }
        self.targets[self.count] = target;
        self.count += 1;
    }

    /// Returns true if `target` is permitted by this mask.
    pub fn allows(self: *const AnimationMask, target: clip.TargetId) bool {
        if (self.count == 0) return !self.invert;
        var found = false;
        for (self.targets[0..self.count]) |t| {
            if (t == target) {
                found = true;
                break;
            }
        }
        return if (self.invert) !found else found;
    }
};

/// Node kind in an `AnimationGraph`.
pub const AnimationGraphNode = union(enum) {
    clip: struct {
        clip_id: u64,
        weight: f32 = 1.0,
        mask: ?AnimationMask = null,
    },
    blend: struct {
        a: usize,
        b: usize,
        weight: f32 = 0.5,
    },
    add: struct {
        base: usize,
        additive: usize,
        weight: f32 = 1.0,
    },
};

/// Programmatic blend/additive animation graph.
pub const AnimationGraph = struct {
    pub const MAX_NODES: usize = 32;
    nodes: [MAX_NODES]AnimationGraphNode = undefined,
    node_count: usize = 0,
    output_node: ?usize = null,

    /// Appends a node and returns its index.
    pub fn addNode(self: *AnimationGraph, node: AnimationGraphNode) !usize {
        if (self.node_count >= MAX_NODES) return error.GraphCapacityExceeded;
        const idx = self.node_count;
        self.nodes[idx] = node;
        self.node_count += 1;
        return idx;
    }
};

/// ECS component placed on each animatable node/bone entity, linking it to its `AnimationPlayer`.
pub const AnimationTarget = struct {
    id: clip.TargetId,
    player: engine.EntityHandle,
};

/// Morph target (blend shape) weights of a mesh node, written by the `AnimationPlayer` apply systems.
///
/// Place it next to an `AnimationTarget`. Each frame the player's active clips that have a weights track
/// for that target (`AnimationClip.addWeightsTrack`) are sampled and blended by clip weight, normalized by
/// the total weight of the clips that animate each morph, exactly like translations. Morphs no active clip
/// animates keep their value, and `count` grows to cover every animated morph. For a player in
/// `AnimationBlendMode.from_rest` the blend accumulates on top of `rest_weights` instead, exactly like the
/// TRS properties accumulate on top of `AnimationRestPose`. `AnimationGraph` nodes and
/// `Animator` controllers do not drive morph weights.
///
/// Fixed capacity: at most `MAX_WEIGHTS` weights are stored; weights of further morph targets are dropped.
/// The animation module only writes the weights. When the 3D renderer is present, its extraction forwards them
/// with each draw of the mesh (also to the primitive entities bound by `render_3d.MorphWeightsBinding` or a skin
/// binding) and the PBR backend deforms meshes uploaded with glTF morph targets in its vertex shaders.
pub const MorphWeights = struct {
    /// Maximum number of morph target weights stored per component.
    pub const MAX_WEIGHTS: usize = 64;

    weights: [MAX_WEIGHTS]f32 = @splat(0.0),
    /// Number of valid entries at the start of `weights`.
    count: usize = 0,
    /// Rest weight of each morph target, used only by `AnimationBlendMode.from_rest` players. `fromSlice`
    /// and `spawnGltfScene` (from the glTF mesh default `weights`) seed it with the initial weights; entries
    /// that were never seeded are `0.0`, the glTF default. The apply systems never write it.
    rest_weights: [MAX_WEIGHTS]f32 = @splat(0.0),

    /// Builds a component holding the first `MAX_WEIGHTS` entries of `values` as both the current weights and
    /// the rest weights.
    pub fn fromSlice(values: []const f32) MorphWeights {
        var out = MorphWeights{};
        out.count = @min(values.len, MAX_WEIGHTS);
        @memcpy(out.weights[0..out.count], values[0..out.count]);
        @memcpy(out.rest_weights[0..out.count], values[0..out.count]);
        return out;
    }

    /// Returns the valid weights.
    pub fn slice(self: *const MorphWeights) []const f32 {
        return self.weights[0..self.count];
    }
};
