//! Regression tests for animation playback correctness over long runs, weights and reverse playback.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const LocalTransform3D = scene.incremental.LocalTransform3D;

const testing = std.testing;

test "StateMachineRuntime advances state time accurately after many hours in one looping state" {
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "idle", .kind = .{ .clip = 1 } }};
    const machine = animation.AnimationStateMachine{ .states = &states, .initial_state_id = 1 };
    var params = animation.ParameterSet{};
    var runtime = animation.StateMachineRuntime.init(&machine);
    // 2^18 s (about 73 hours): an f32 accumulator rounds every 1/60 s step to the 1/32 s ulp.
    runtime.state_time = 262_144.0;
    for (0..60) |_| _ = runtime.step(&machine, &params, 1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 1.0), runtime.state_time - 262_144.0, 0.04);
}

test "Animator samples a long-running looping state at its exact time" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Hips");
    var clip = try animation.AnimationClip.init(testing.allocator, 1.0, "walk");
    try clip.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    const cid = try svc.registerClip(clip);
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "walk", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "walk_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    try app.tick(0.0);
    app.world.get(rig, animation.Animator).?.layers[0].state_machine.state_time = 262_144.0;
    for (0..6) |_| try app.tick(1.0 / 60.0);
    const x = app.world.get(bone, LocalTransform3D).?.translation[0];
    try testing.expectApproxEqAbs(@as(f32, 0.1), x, 0.01);
}

test "AnimationPlayer plays a started once clip in reverse from its end" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Door");
    var clip = try animation.AnimationClip.init(testing.allocator, 1.0, "open");
    try clip.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    const cid = try svc.registerClip(clip);

    const pe = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.start(cid, .once);
    p.get(cid).?.speed = -1.0;
    try app.world.set(pe, animation.AnimationPlayer, p);
    const bone = try app.world.spawn();
    try app.world.set(bone, LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = pe });

    try app.tick(0.25);
    const act = app.world.get(pe, animation.AnimationPlayer).?.get(cid).?;
    try testing.expect(!act.completed);
    try testing.expectApproxEqAbs(@as(f32, 0.75), act.seek_time, 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.75), app.world.get(bone, LocalTransform3D).?.translation[0], 1e-4);

    for (0..3) |_| try app.tick(0.25);
    const done = app.world.get(pe, animation.AnimationPlayer).?.get(cid).?;
    try testing.expect(done.completed);
    try testing.expectApproxEqAbs(@as(f32, 0.0), done.seek_time, 1e-4);
}

test "JointMatrices palette follows a replaced SkinnedMesh joint count" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.initialize();

    var joints: [3]engine.EntityHandle = undefined;
    for (&joints, 0..) |*j, i| {
        j.* = try app.world.spawn();
        try app.world.set(j.*, LocalTransform3D, .{ .translation = .{ 0, @floatFromInt(i + 1), 0 } });
        try app.world.set(j.*, scene.incremental.GlobalTransform3D, .{});
    }
    const mesh = try app.world.spawn();
    try app.world.set(mesh, LocalTransform3D, .{});
    try app.world.set(mesh, scene.incremental.GlobalTransform3D, .{});
    const ibms: [3][16]f32 = @splat(scene.incremental.identity4);
    try app.world.set(mesh, scene.skin.SkinnedMesh, try scene.skin.SkinnedMesh.init(testing.allocator, &joints, &ibms));
    try app.world.set(mesh, scene.skin.JointMatrices, try scene.skin.JointMatrices.init(testing.allocator, 3));
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(usize, 3), app.world.getConst(mesh, scene.skin.JointMatrices).?.matrices.len);

    // Fewer joints: the palette a renderer uploads must not keep the stale third matrix.
    try app.world.set(mesh, scene.skin.SkinnedMesh, try scene.skin.SkinnedMesh.init(testing.allocator, joints[0..1], ibms[0..1]));
    try app.tick(1.0 / 60.0);
    const shrunk = app.world.getConst(mesh, scene.skin.JointMatrices).?;
    try testing.expectEqual(@as(usize, 1), shrunk.matrices.len);
    try testing.expectEqual(@as(usize, 1), shrunk.prev_matrices.len);
    try testing.expectApproxEqAbs(@as(f32, 1.0), shrunk.matrices[0][13], 1e-5);

    // More joints than the palette: every joint gets a computed matrix.
    try app.world.set(mesh, scene.skin.SkinnedMesh, try scene.skin.SkinnedMesh.init(testing.allocator, &joints, &ibms));
    try app.tick(1.0 / 60.0);
    const grown = app.world.getConst(mesh, scene.skin.JointMatrices).?;
    try testing.expectEqual(@as(usize, 3), grown.matrices.len);
    try testing.expectApproxEqAbs(@as(f32, 3.0), grown.matrices[2][13], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 3.0), grown.prev_matrices[2][13], 1e-5);
}
