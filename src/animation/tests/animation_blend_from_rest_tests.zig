//! `AnimationBlendMode.from_rest`: absolute clip weights accumulated on top of `AnimationRestPose` /
//! `MorphWeights.rest_weights`, compared against the default `.normalized` relative weights.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const LocalTransform3D = scene.incremental.LocalTransform3D;

const tid = animation.targetIdFromName("Bone");
const eps: f32 = 1e-4;

fn yRotation(deg: f32) [4]f32 {
    const half = std.math.degreesToRadians(deg) * 0.5;
    return .{ 0.0, @sin(half), 0.0, @cos(half) };
}

fn expectVec3(expected: [3]f32, actual: [3]f32) !void {
    for (0..3) |k| try testing.expectApproxEqAbs(expected[k], actual[k], eps);
}

/// Equal up to the quaternion double cover (`q` and `-q` are the same rotation).
fn expectQuat(expected: [4]f32, actual: [4]f32) !void {
    const dot = expected[0] * actual[0] + expected[1] * actual[1] + expected[2] * actual[2] + expected[3] * actual[3];
    try testing.expectApproxEqAbs(@as(f32, 1.0), @abs(dot), eps);
}

const ClipSpec = struct {
    translation: ?[3]f32 = null,
    rotation: ?[4]f32 = null,
    scale: ?[3]f32 = null,
    morph: ?[]const f32 = null,
};

/// App with the animation module, one player entity and one target entity (`Bone`).
const Rig = struct {
    app: engine.App,
    player: engine.EntityHandle,
    bone: engine.EntityHandle,

    /// Initializes in place; `self` must not move afterwards.
    fn init(self: *Rig, mode: animation.AnimationBlendMode, rest: ?animation.AnimationRestPose, current: LocalTransform3D) !void {
        self.app = engine.App.init(testing.allocator, .{});
        errdefer self.app.deinit();
        try self.app.registerModule(animation.module());
        try self.app.initialize();
        self.player = try self.app.world.spawn();
        self.bone = try self.app.world.spawn();
        try self.app.world.set(self.player, animation.AnimationPlayer, .{ .blend_mode = mode });
        try self.app.world.set(self.bone, LocalTransform3D, current);
        try self.app.world.set(self.bone, animation.AnimationTarget, .{ .id = tid, .player = self.player });
        if (rest) |r| try self.app.world.set(self.bone, animation.AnimationRestPose, r);
    }

    fn deinit(self: *Rig) void {
        self.app.deinit();
    }

    /// Registers a 1 s clip holding constant values for the given properties of `Bone`.
    fn addClip(self: *Rig, spec: ClipSpec) !u64 {
        const svc = self.app.resources.get(animation.AnimationService).?;
        var c = try animation.AnimationClip.init(testing.allocator, 1.0, "constant");
        errdefer c.deinit();
        const times = [_]f32{ 0.0, 1.0 };
        if (spec.translation) |t| try c.addVec3Track(tid, .translation, &times, &.{ t, t }, .linear);
        if (spec.rotation) |r| try c.addQuatTrack(tid, &times, &.{ r, r }, .linear);
        if (spec.scale) |s| try c.addVec3Track(tid, .scale, &times, &.{ s, s }, .linear);
        if (spec.morph) |m| {
            var values: [2 * animation.MorphWeights.MAX_WEIGHTS]f32 = undefined;
            @memcpy(values[0..m.len], m);
            @memcpy(values[m.len .. 2 * m.len], m);
            try c.addWeightsTrack(tid, &times, values[0 .. 2 * m.len], m.len, .linear);
        }
        return svc.registerClip(c);
    }

    fn playerPtr(self: *Rig) *animation.AnimationPlayer {
        return self.app.world.get(self.player, animation.AnimationPlayer).?;
    }

    /// Plays `clip_id` looping with an explicit absolute `weight`.
    fn playWeighted(self: *Rig, clip_id: u64, weight: f32) void {
        const p = self.playerPtr();
        p.play(clip_id, .looping);
        p.get(clip_id).?.weight = weight;
    }

    fn local(self: *Rig) LocalTransform3D {
        return self.app.world.getConst(self.bone, LocalTransform3D).?.*;
    }
};

const rest_pose = animation.AnimationRestPose{
    .translation = .{ 1.0, 0.0, 0.0 },
    .rotation = .{ 0.0, 0.0, 0.0, 1.0 },
    .scale = .{ 1.0, 1.0, 1.0 },
};

test "from_rest: a single clip at weight 0.3 lands 30% from the rest pose; normalized applies it in full" {
    const clip_rot = yRotation(90.0);
    inline for (.{ animation.AnimationBlendMode.from_rest, animation.AnimationBlendMode.normalized }) |mode| {
        var rig: Rig = undefined;
        try rig.init(mode, rest_pose, .{});
        defer rig.deinit();
        const cid = try rig.addClip(.{ .translation = .{ 11.0, 0.0, 0.0 }, .rotation = clip_rot, .scale = .{ 3.0, 3.0, 3.0 } });
        rig.playWeighted(cid, 0.3);
        try rig.app.tick(0.1);

        const l = rig.local();
        if (mode == .from_rest) {
            try expectVec3(.{ 4.0, 0.0, 0.0 }, l.translation);
            try expectQuat(yRotation(27.0), l.rotation);
            try expectVec3(.{ 1.6, 1.6, 1.6 }, l.scale);
        } else {
            try expectVec3(.{ 11.0, 0.0, 0.0 }, l.translation);
            try expectQuat(clip_rot, l.rotation);
            try expectVec3(.{ 3.0, 3.0, 3.0 }, l.scale);
        }
    }
}

test "from_rest: total weight 0 writes the rest pose for every animated property" {
    var rig: Rig = undefined;
    try rig.init(.from_rest, .{ .translation = .{ 1.0, 2.0, 3.0 }, .rotation = yRotation(30.0), .scale = .{ 2.0, 2.0, 2.0 } }, .{});
    defer rig.deinit();
    const cid = try rig.addClip(.{ .translation = .{ 11.0, 0.0, 0.0 }, .rotation = yRotation(90.0), .scale = .{ 3.0, 3.0, 3.0 } });
    rig.playWeighted(cid, 0.0);
    try rig.app.tick(0.1);

    const l = rig.local();
    try expectVec3(.{ 1.0, 2.0, 3.0 }, l.translation);
    try expectQuat(yRotation(30.0), l.rotation);
    try expectVec3(.{ 2.0, 2.0, 2.0 }, l.scale);
}

test "from_rest: two clips at 0.25 + 0.25 land halfway between the rest pose and their average" {
    var rig: Rig = undefined;
    try rig.init(.from_rest, .{}, .{});
    defer rig.deinit();
    const a = try rig.addClip(.{ .translation = .{ 10.0, 0.0, 0.0 }, .rotation = yRotation(80.0) });
    const b = try rig.addClip(.{ .translation = .{ 0.0, 10.0, 0.0 }, .rotation = yRotation(40.0) });
    rig.playWeighted(a, 0.25);
    rig.playWeighted(b, 0.25);
    try rig.app.tick(0.1);

    const l = rig.local();
    try expectVec3(.{ 2.5, 2.5, 0.0 }, l.translation);
    // Average of 80 and 40 degrees is 60; half of it from the identity rest is 30 degrees.
    try expectQuat(yRotation(30.0), l.rotation);
    try expectVec3(.{ 1.0, 1.0, 1.0 }, l.scale);
}

test "from_rest: a clip missing a track contributes the rest value at its weight" {
    const untouched_rot = yRotation(15.0);
    inline for (.{ animation.AnimationBlendMode.from_rest, animation.AnimationBlendMode.normalized }) |mode| {
        var rig: Rig = undefined;
        try rig.init(mode, .{ .translation = .{ 2.0, 0.0, 0.0 } }, .{ .rotation = untouched_rot });
        defer rig.deinit();
        const a = try rig.addClip(.{ .translation = .{ 10.0, 0.0, 0.0 } });
        const b = try rig.addClip(.{ .scale = .{ 3.0, 3.0, 3.0 } });
        rig.playWeighted(a, 0.5);
        rig.playWeighted(b, 0.5);
        try rig.app.tick(0.1);

        const l = rig.local();
        if (mode == .from_rest) {
            try expectVec3(.{ 6.0, 0.0, 0.0 }, l.translation);
            try expectVec3(.{ 2.0, 2.0, 2.0 }, l.scale);
        } else {
            try expectVec3(.{ 10.0, 0.0, 0.0 }, l.translation);
            try expectVec3(.{ 3.0, 3.0, 3.0 }, l.scale);
        }
        // No active clip animates rotation, so neither mode writes it.
        try expectQuat(untouched_rot, l.rotation);
    }
}

test "from_rest: a total weight above 1 is normalized like the default mode" {
    inline for (.{ animation.AnimationBlendMode.from_rest, animation.AnimationBlendMode.normalized }) |mode| {
        var rig: Rig = undefined;
        try rig.init(mode, rest_pose, .{});
        defer rig.deinit();
        const a = try rig.addClip(.{ .translation = .{ 10.0, 0.0, 0.0 } });
        const b = try rig.addClip(.{ .translation = .{ 0.0, 10.0, 0.0 } });
        rig.playWeighted(a, 1.5);
        rig.playWeighted(b, 0.5);
        try rig.app.tick(0.1);
        try expectVec3(.{ 7.5, 2.5, 0.0 }, rig.local().translation);
    }
}

test "from_rest: a target without AnimationRestPose blends from the identity TRS" {
    var rig: Rig = undefined;
    try rig.init(.from_rest, null, .{ .translation = .{ 7.0, 7.0, 7.0 } });
    defer rig.deinit();
    const cid = try rig.addClip(.{ .translation = .{ 10.0, 0.0, 0.0 }, .scale = .{ 3.0, 3.0, 3.0 } });
    rig.playWeighted(cid, 0.5);
    try rig.app.tick(0.1);

    const l = rig.local();
    try expectVec3(.{ 5.0, 0.0, 0.0 }, l.translation);
    try expectVec3(.{ 2.0, 2.0, 2.0 }, l.scale);
}

test "from_rest: rotation blends from rest along the shortest path" {
    var rig: Rig = undefined;
    try rig.init(.from_rest, .{}, .{});
    defer rig.deinit();
    const q = yRotation(90.0);
    // The negated quaternion is the same 90 degree rotation; a long-path blend would land near -135 degrees.
    const cid = try rig.addClip(.{ .rotation = .{ -q[0], -q[1], -q[2], -q[3] } });
    rig.playWeighted(cid, 0.5);
    try rig.app.tick(0.1);
    try expectQuat(yRotation(45.0), rig.local().rotation);
}

test "from_rest: AnimationTransitions fades in from the rest pose on an idle player" {
    inline for (.{ animation.AnimationBlendMode.from_rest, animation.AnimationBlendMode.normalized }) |mode| {
        var rig: Rig = undefined;
        try rig.init(mode, .{ .translation = .{ 2.0, 0.0, 0.0 } }, .{ .translation = .{ 2.0, 0.0, 0.0 } });
        defer rig.deinit();
        const cid = try rig.addClip(.{ .translation = .{ 10.0, 0.0, 0.0 } });

        var transitions = animation.AnimationTransitions{};
        transitions.play(rig.playerPtr(), cid, .looping, 1.0);
        try rig.app.world.set(rig.player, animation.AnimationTransitions, transitions);

        try rig.app.tick(0.25);
        const quarter = rig.local().translation;
        try rig.app.tick(0.25);
        const half = rig.local().translation;
        if (mode == .from_rest) {
            try expectVec3(.{ 4.0, 0.0, 0.0 }, quarter);
            try expectVec3(.{ 6.0, 0.0, 0.0 }, half);
        } else {
            // Relative weights: a lone fading-in clip snaps to its full pose.
            try expectVec3(.{ 10.0, 0.0, 0.0 }, quarter);
            try expectVec3(.{ 10.0, 0.0, 0.0 }, half);
        }
        for (0..3) |_| try rig.app.tick(0.25);
        try expectVec3(.{ 10.0, 0.0, 0.0 }, rig.local().translation);
    }
}

test "from_rest: morph weights blend on top of MorphWeights.rest_weights" {
    inline for (.{ animation.AnimationBlendMode.from_rest, animation.AnimationBlendMode.normalized }) |mode| {
        var rig: Rig = undefined;
        try rig.init(mode, null, .{});
        defer rig.deinit();
        const seeded = animation.MorphWeights.fromSlice(&.{ 0.2, 0.4 });
        try testing.expectEqualSlices(f32, &.{ 0.2, 0.4 }, seeded.rest_weights[0..2]);
        try rig.app.world.set(rig.bone, animation.MorphWeights, seeded);
        // `a` animates both morphs; `b` animates only morph 0.
        const a = try rig.addClip(.{ .morph = &.{ 1.0, 1.0 } });
        const b = try rig.addClip(.{ .morph = &.{0.0} });
        rig.playWeighted(a, 0.25);
        rig.playWeighted(b, 0.25);
        try rig.app.tick(0.1);

        const mw = rig.app.world.getConst(rig.bone, animation.MorphWeights).?;
        try testing.expectEqual(@as(usize, 2), mw.count);
        if (mode == .from_rest) {
            // Morph 0: average 0.5, half way from 0.2. Morph 1: `b` contributes rest 0.4, average 0.7, half way from 0.4.
            try testing.expectApproxEqAbs(@as(f32, 0.35), mw.weights[0], eps);
            try testing.expectApproxEqAbs(@as(f32, 0.55), mw.weights[1], eps);
        } else {
            try testing.expectApproxEqAbs(@as(f32, 0.5), mw.weights[0], eps);
            try testing.expectApproxEqAbs(@as(f32, 1.0), mw.weights[1], eps);
        }
        try testing.expectEqualSlices(f32, &.{ 0.2, 0.4 }, mw.rest_weights[0..2]);

        if (mode == .from_rest) {
            rig.playerPtr().get(a).?.weight = 0.0;
            rig.playerPtr().get(b).?.weight = 0.0;
            try rig.app.tick(0.1);
            const rested = rig.app.world.getConst(rig.bone, animation.MorphWeights).?;
            try testing.expectApproxEqAbs(@as(f32, 0.2), rested.weights[0], eps);
            try testing.expectApproxEqAbs(@as(f32, 0.4), rested.weights[1], eps);
        }
    }
}
