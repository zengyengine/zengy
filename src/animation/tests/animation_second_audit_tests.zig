//! Regression tests from the second 0.4 animation audit.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const LocalTransform3D = scene.incremental.LocalTransform3D;

const testing = std.testing;

const StartCounter = struct {
    var count: usize = 0;
    fn onEv(_: ?*anyopaque, _: engine.events.EventEnvelope) void {
        count += 1;
    }
};

test "AnimationPlayer reverse looping event at t=0 fires once when a step lands exactly on the start" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    var clip = try animation.AnimationClip.init(testing.allocator, 1.0, "loop");
    try clip.addEvent(.{ .time_s = 0.0, .name = "rev_start" });
    const cid = try svc.registerClip(clip);

    StartCounter.count = 0;
    _ = try app.events.subscribe(9201, "rev_start", StartCounter.onEv, null);

    const pe = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.play(cid, .looping);
    p.active[0].speed = -1.0;
    p.active[0].seek_time = 0.5;
    try app.world.set(pe, animation.AnimationPlayer, p);

    // 0.5 -> 0.25 -> 0.0 (lands exactly on the start) -> 0.75 -> 0.5
    // Time 0 is crossed once, on the step that reaches it.
    for (0..4) |_| try app.tick(0.25);
    try testing.expectEqual(@as(usize, 1), StartCounter.count);
}

test "AnimationPlayer ignores a non-finite clip weight on a frame that does not advance" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Bone");
    var clip_a = try animation.AnimationClip.init(testing.allocator, 1.0, "a");
    try clip_a.addVec3Track(tid, .translation, &.{0.0}, &.{.{ 1, 2, 3 }}, .linear);
    try clip_a.addQuatTrack(tid, &.{0.0}, &.{.{ 0, 0, 0, 1 }}, .linear);
    const a = try svc.registerClip(clip_a);
    var clip_b = try animation.AnimationClip.init(testing.allocator, 1.0, "b");
    try clip_b.addVec3Track(tid, .translation, &.{0.0}, &.{.{ 5, 5, 5 }}, .linear);
    try clip_b.addQuatTrack(tid, &.{0.0}, &.{.{ 0, 1, 0, 0 }}, .linear);
    const b = try svc.registerClip(clip_b);

    const pe = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.play(a, .looping);
    p.play(b, .looping);
    // An infinite weight used to turn the blended translation into inf / inf = NaN.
    p.active[1].weight = std.math.inf(f32);
    try app.world.set(pe, animation.AnimationPlayer, p);
    const bone = try app.world.spawn();
    try app.world.set(bone, LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = pe });

    // A zero-length frame (for example a paused game) applies the pose without advancing the clocks.
    try app.tick(0.0);
    const lxf = app.world.getConst(bone, LocalTransform3D).?;
    for (lxf.translation) |c| try testing.expect(std.math.isFinite(c));
    for (lxf.rotation) |c| try testing.expect(std.math.isFinite(c));
    try testing.expectEqual([3]f32{ 1, 2, 3 }, lxf.translation);
}

const RootRig = struct {
    app: engine.App,
    rig: engine.EntityHandle,

    fn init(rig_out: *RootRig) !void {
        rig_out.app = engine.App.init(testing.allocator, .{});
        errdefer rig_out.app.deinit();
        try rig_out.app.registerModule(animation.module());
        try rig_out.app.initialize();
        const app = &rig_out.app;
        const svc = app.resources.get(animation.AnimationService).?;
        const a = animation.targetIdFromName("RootA");
        const b = animation.targetIdFromName("RootB");
        // Both bones move +1 unit per second along x; B is offset by 10 so a stale A pose shows up as a jump.
        var clip = try animation.AnimationClip.init(testing.allocator, 1.0, "walk");
        try clip.addVec3Track(a, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
        try clip.addVec3Track(b, .translation, &.{ 0.0, 1.0 }, &.{ .{ 10, 0, 0 }, .{ 11, 0, 0 } }, .linear);
        const cid = try svc.registerClip(clip);
        const states = [_]animation.AnimationState{.{ .id = 1, .name = "walk", .kind = .{ .clip = cid } }};
        const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
        const ctrl = try svc.registerController(.{ .name = "walk_ctrl", .state_machines = &sms });
        rig_out.rig = try app.world.spawn();
        try app.world.set(rig_out.rig, animation.Animator, .{ .controller_id = ctrl, .root_bone_target = a });
        for ([_]u64{ a, b }) |tid| {
            const bone = try app.world.spawn();
            try app.world.set(bone, LocalTransform3D, .{});
            try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig_out.rig });
        }
    }

    fn rootDx(self: *RootRig) f32 {
        return self.app.world.getConst(self.rig, animation.Animator).?.root_motion.translation[0];
    }

    fn setRoot(self: *RootRig, target: u64) void {
        self.app.world.get(self.rig, animation.Animator).?.root_bone_target = target;
    }
};

test "Animator root motion does not jump when root motion is re-enabled after a pause" {
    var r: RootRig = undefined;
    try RootRig.init(&r);
    defer r.app.deinit();
    for (0..3) |_| try r.app.tick(0.1);
    r.setRoot(0);
    for (0..3) |_| try r.app.tick(0.1);
    r.setRoot(animation.targetIdFromName("RootA"));
    try r.app.tick(0.1);
    // At most one frame of travel (0.1); the stale pose from 0.3 s earlier gave 0.4.
    try testing.expect(@abs(r.rootDx()) <= 0.1 + 1e-4);
}

test "Animator root motion does not jump when the root bone target changes" {
    var r: RootRig = undefined;
    try RootRig.init(&r);
    defer r.app.deinit();
    for (0..3) |_| try r.app.tick(0.1);
    r.setRoot(animation.targetIdFromName("RootB"));
    try r.app.tick(0.1);
    // Differencing RootB against RootA's previous pose reported a 10-unit jump.
    try testing.expect(@abs(r.rootDx()) <= 0.1 + 1e-4);
    try r.app.tick(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0.1), r.rootDx(), 1e-4);
}
