const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const LocalTransform3D = scene.incremental.LocalTransform3D;

test "TargetId path hashing is deterministic and distinguishes hierarchy paths" {
    const a = animation.targetIdFromPath(&.{ "Root", "Arm", "Hand" });
    const b = animation.targetIdFromPath(&.{ "Root", "Arm", "Hand" });
    const c = animation.targetIdFromPath(&.{ "Root", "Leg", "Hand" });
    try std.testing.expectEqual(a, b);
    try std.testing.expect(a != c);
}

test "AnimationClip samples step, linear, and cubic_spline curves" {
    var clip = try animation.AnimationClip.init(std.testing.allocator, 2.0, "test_clip");
    defer clip.deinit();

    const t_step = animation.targetIdFromName("StepNode");
    try clip.addVec3Track(t_step, .translation, &.{ 0.0, 1.0 }, &.{
        .{ 0, 0, 0 },
        .{ 10, 0, 0 },
    }, .step);

    const t_lin = animation.targetIdFromName("LinNode");
    try clip.addVec3Track(t_lin, .translation, &.{ 0.0, 2.0 }, &.{
        .{ 0, 0, 0 },
        .{ 4, 8, 12 },
    }, .linear);

    const t_cub = animation.targetIdFromName("CubNode");
    // [in_tangent, value, out_tangent] per keyframe
    try clip.addVec3Track(t_cub, .translation, &.{ 0.0, 1.0 }, &.{
        .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 0, 0, 0 },
    }, .cubic_spline);

    try std.testing.expectApproxEqAbs(@as(f32, 0.0), clip.sampleTarget(t_step, 0.5).translation[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), clip.sampleTarget(t_step, 1.0).translation[0], 1e-5);

    const lin_mid = clip.sampleTarget(t_lin, 1.0).translation;
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), lin_mid[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), lin_mid[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), lin_mid[2], 1e-5);

    // At t = 0.5 with zero tangents, Hermite h01(0.5) = 0.5 -> value = 1.0
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), clip.sampleTarget(t_cub, 0.5).translation[0], 1e-5);
}

test "AnimationPlayer ECS integration: frame clock, multi-clip blend, and EventBus events" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const target_id = animation.targetIdFromName("BoneA");

    var clip_a = try animation.AnimationClip.init(std.testing.allocator, 1.0, "a");
    try clip_a.addVec3Track(target_id, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 10, 0, 0 } }, .linear);
    try clip_a.addEvent(.{ .time_s = 0.25, .name = "step_sound" });
    const id_a = try svc.registerClip(clip_a);

    var clip_b = try animation.AnimationClip.init(std.testing.allocator, 1.0, "b");
    try clip_b.addVec3Track(target_id, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 0, 10, 0 } }, .linear);
    const id_b = try svc.registerClip(clip_b);

    const player_ent = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.play(id_a, .looping);
    p.play(id_b, .looping);
    try app.world.set(player_ent, animation.AnimationPlayer, p);

    const bone_ent = try app.world.spawn();
    try app.world.set(bone_ent, LocalTransform3D, .{});
    try app.world.set(bone_ent, animation.AnimationTarget, .{ .id = target_id, .player = player_ent });

    const EventCounter = struct {
        var count: usize = 0;
        fn onEvent(_: ?*anyopaque, _: engine.events.EventEnvelope) void {
            count += 1;
        }
    };
    EventCounter.count = 0;
    _ = try app.events.subscribe(9999, "step_sound", EventCounter.onEvent, null);

    try app.tick(0.5);
    const xf = app.world.getConst(bone_ent, LocalTransform3D).?;
    // Equal weights (1.0 each) at t = 0.5: clip_a = (5,0,0), clip_b = (0,5,0) -> avg (2.5, 2.5, 0)
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), xf.translation[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), xf.translation[1], 1e-4);
    try std.testing.expectEqual(@as(usize, 1), EventCounter.count);
}

test "SkinnedMesh and JointMatrices compute palette from animated joint hierarchy" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const joint_tid = animation.targetIdFromName("Joint0");
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "move_joint");
    try clip.addVec3Track(joint_tid, .translation, &.{ 0.0, 1.0 }, &.{
        .{ 0, 0, 0 },
        .{ 0, 4, 0 },
    }, .linear);
    const cid = try svc.registerClip(clip);

    const root = try app.world.spawn();
    try app.world.set(root, LocalTransform3D, .{});
    try app.world.set(root, scene.incremental.GlobalTransform3D, .{});
    var p = animation.AnimationPlayer{};
    p.play(cid, .looping);
    try app.world.set(root, animation.AnimationPlayer, p);

    const joint = try app.world.spawn();
    try app.world.set(joint, LocalTransform3D, .{});
    try app.world.set(joint, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(joint, scene.Parent, .{ .entity = root });
    try app.world.set(joint, animation.AnimationTarget, .{ .id = joint_tid, .player = root });

    const mesh_ent = try app.world.spawn();
    try app.world.set(mesh_ent, LocalTransform3D, .{});
    try app.world.set(mesh_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(mesh_ent, scene.Parent, .{ .entity = root });
    var sm = try scene.skin.SkinnedMesh.init(std.testing.allocator, &.{joint}, &.{scene.incremental.identity4});
    errdefer sm.deinit();
    var jm = try scene.skin.JointMatrices.init(std.testing.allocator, 1);
    errdefer jm.deinit();
    try app.world.set(mesh_ent, scene.skin.SkinnedMesh, sm);
    try app.world.set(mesh_ent, scene.skin.JointMatrices, jm);

    try app.tick(0.5);
    const out_jm = app.world.getConst(mesh_ent, scene.skin.JointMatrices).?;
    // At t = 0.5, joint translation.y = 2.0 -> palette[0] translation.y = 2.0 (m[13]).
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), out_jm.matrices[0][13], 1e-4);
}

test "SkinnedMesh and JointMatrices hooks free allocations on remove, replace, and despawn" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.initialize();

    const j = try app.world.spawn();
    const e1 = try app.world.spawn();
    const sm1 = try scene.skin.SkinnedMesh.init(std.testing.allocator, &.{j}, &.{scene.incremental.identity4});
    const jm1 = try scene.skin.JointMatrices.init(std.testing.allocator, 1);
    try app.world.set(e1, scene.skin.SkinnedMesh, sm1);
    try app.world.set(e1, scene.skin.JointMatrices, jm1);

    // Replace triggers on_replace hook
    const sm2 = try scene.skin.SkinnedMesh.init(std.testing.allocator, &.{j}, &.{scene.incremental.identity4});
    try app.world.set(e1, scene.skin.SkinnedMesh, sm2);

    // Remove triggers on_remove hook
    try std.testing.expect(try app.world.remove(e1, scene.skin.SkinnedMesh));
    // Despawn triggers on_remove for remaining JointMatrices
    try std.testing.expect(try app.world.despawn(e1));
}

test "AnimationClip appendTrack is transactional under FailingAllocator" {
    var fail_alloc = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 2 });
    var clip = try animation.AnimationClip.init(fail_alloc.allocator(), 1.0, "fail_test");
    defer clip.deinit();
    const tid = animation.targetIdFromPath(&.{ "Root", "Bone" });
    const res = clip.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    try std.testing.expectError(error.OutOfMemory, res);
}

test "AnimationPlayer play is idempotent, start resets, and infinite/reverse multi-loop is safe" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "loop_clip");
    try clip.addEvent(.{ .time_s = 0.5, .name = "mid", .payload = "ok" });
    const cid = try svc.registerClip(clip);

    const Counter = struct {
        var count: usize = 0;
        var saw_payload: bool = false;
        fn onEv(_: ?*anyopaque, env: engine.events.EventEnvelope) void {
            count += 1;
            if (std.mem.eql(u8, env.payload, "ok")) saw_payload = true;
        }
    };
    Counter.count = 0;
    Counter.saw_payload = false;
    _ = try app.events.subscribe(9998, "mid", Counter.onEv, null);

    const pe = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.play(cid, .looping);
    try app.world.set(pe, animation.AnimationPlayer, p);

    try app.tick(0.3);
    // Idempotent play must not reset seek_time
    app.world.get(pe, animation.AnimationPlayer).?.play(cid, .looping);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), app.world.get(pe, animation.AnimationPlayer).?.get(cid).?.seek_time, 1e-4);

    // Reverse playback across 2 loops (-2.0s)
    app.world.get(pe, animation.AnimationPlayer).?.get(cid).?.speed = -1.0;
    try app.tick(2.0);
    try std.testing.expect(Counter.count >= 2);
    try std.testing.expect(Counter.saw_payload);

    // Infinite speed must not hang
    app.world.get(pe, animation.AnimationPlayer).?.get(cid).?.speed = std.math.inf(f32);
    try app.tick(0.1);

    // Explicit start resets seek_time
    app.world.get(pe, animation.AnimationPlayer).?.start(cid, .looping);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.world.get(pe, animation.AnimationPlayer).?.get(cid).?.seek_time, 1e-4);
}

test "AnimationTransitions preserves interrupted weights and AnimationGraph evaluates mask/blend/add" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromPath(&.{ "Root", "Arm" });
    const other_tid = animation.targetIdFromPath(&.{ "Root", "Leg" });

    var c1 = try animation.AnimationClip.init(std.testing.allocator, 1.0, "c1");
    try c1.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 10, 0, 0 }, .{ 10, 0, 0 } }, .step);
    const id1 = try svc.registerClip(c1);

    var c2 = try animation.AnimationClip.init(std.testing.allocator, 1.0, "c2");
    try c2.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 10, 0 }, .{ 0, 10, 0 } }, .step);
    const id2 = try svc.registerClip(c2);

    var c3 = try animation.AnimationClip.init(std.testing.allocator, 1.0, "c3");
    try c3.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 10 }, .{ 0, 0, 10 } }, .step);
    const id3 = try svc.registerClip(c3);

    const pe = try app.world.spawn();
    var pl = animation.AnimationPlayer{};
    var tr = animation.AnimationTransitions{};
    tr.play(&pl, id1, .looping, 0.0);
    tr.play(&pl, id2, .looping, 1.0);
    tr.update(&pl, 0.2); // id1 = 0.8, id2 = 0.2
    tr.play(&pl, id3, .looping, 1.0);
    tr.update(&pl, 0.1); // id1 = 0.72, id2 = 0.18, id3 = 0.1
    try std.testing.expectApproxEqAbs(@as(f32, 0.72), pl.get(id1).?.weight, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.18), pl.get(id2).?.weight, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.10), pl.get(id3).?.weight, 1e-4);

    // Graph with mask + blend + add
    var mask = animation.AnimationMask{};
    mask.add(tid);
    var graph = animation.AnimationGraph{};
    const n1 = try graph.addNode(.{ .clip = .{ .clip_id = id1, .mask = mask } });
    const n2 = try graph.addNode(.{ .clip = .{ .clip_id = id2, .mask = mask } });
    const nb = try graph.addNode(.{ .blend = .{ .a = n1, .b = n2, .weight = 0.5 } });
    const n3 = try graph.addNode(.{ .clip = .{ .clip_id = id3, .mask = mask } });
    const na = try graph.addNode(.{ .add = .{ .base = nb, .additive = n3, .weight = 0.5 } });

    const s = animation.evaluateGraphNode(&graph, svc, &pl, na, tid, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), s.translation[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), s.translation[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), s.translation[2], 1e-4);

    const s_masked = animation.evaluateGraphNode(&graph, svc, &pl, na, other_tid, 0);
    try std.testing.expect(!s_masked.has_translation);
    _ = pe;
}

test "AnimationTransitions A -> B -> A preserves weight without snapping" {
    var pl = animation.AnimationPlayer{};
    var tr = animation.AnimationTransitions{};
    tr.play(&pl, 1, .looping, 0.0);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), pl.get(1).?.weight, 1e-4);

    // A -> B (50% through)
    tr.play(&pl, 2, .looping, 1.0);
    tr.update(&pl, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pl.get(1).?.weight, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pl.get(2).?.weight, 1e-4);

    // Interrupt back to A while A is still at 0.5: weight must NOT snap to 0.001
    tr.play(&pl, 1, .looping, 1.0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pl.get(1).?.weight, 1e-4);
    tr.update(&pl, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.75), pl.get(1).?.weight, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), pl.get(2).?.weight, 1e-4);
}

test "AnimationGraph cycle protection terminates cleanly" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    var graph = animation.AnimationGraph{};
    const n0 = try graph.addNode(.{ .blend = .{ .a = 0, .b = 0, .weight = 0.5 } });
    const s = animation.evaluateGraphNode(&graph, svc, null, n0, 1, 0);
    try std.testing.expect(!s.has_translation);
    try std.testing.expect(!s.has_rotation);
    try std.testing.expect(!s.has_scale);
}

fn buildClipForOomTest(allocator: std.mem.Allocator) !void {
    var clip = try animation.AnimationClip.init(allocator, 1.0, "oom_clip");
    defer clip.deinit();
    const tid: animation.TargetId = 1;
    try clip.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 2, 3 } }, .linear);
    try clip.addQuatTrack(tid, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0, 1 }, .{ 0, 0, 0, 1 } }, .linear);
    try clip.addEvent(.{ .time_s = 0.5, .name = "step", .payload = "left" });
}

test "AnimationClip exhaustive allocation failure safety" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, buildClipForOomTest, .{});
}

test "AnimationTransitions resumes same clip after stopAll" {
    var pl = animation.AnimationPlayer{};
    var tr = animation.AnimationTransitions{};
    tr.play(&pl, 1, .looping, 0.2);
    try std.testing.expectEqual(@as(usize, 1), pl.active_count);

    pl.stopAll();
    try std.testing.expectEqual(@as(usize, 0), pl.active_count);

    tr.play(&pl, 1, .looping, 0.2);
    try std.testing.expectEqual(@as(usize, 1), pl.active_count);
}

test "AnimationGraph zero-weight blend input does not leak channels and additive respects active weight" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid: animation.TargetId = 1;

    var c_trans = try animation.AnimationClip.init(std.testing.allocator, 1.0, "trans");
    try c_trans.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 4, 0, 0 }, .{ 4, 0, 0 } }, .step);
    const id_trans = try svc.registerClip(c_trans);

    var c_rot = try animation.AnimationClip.init(std.testing.allocator, 1.0, "rot");
    try c_rot.addQuatTrack(tid, &.{ 0.0, 1.0 }, &.{ .{ 0, 1, 0, 0 }, .{ 0, 1, 0, 0 } }, .step);
    const id_rot = try svc.registerClip(c_rot);

    var c_add = try animation.AnimationClip.init(std.testing.allocator, 1.0, "add");
    try c_add.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 10, 0, 0 }, .{ 10, 0, 0 } }, .step);
    const id_add = try svc.registerClip(c_add);

    var pl = animation.AnimationPlayer{};
    pl.play(id_trans, .looping);
    pl.play(id_rot, .looping);
    pl.play(id_add, .looping);
    pl.get(id_trans).?.weight = 1.0;
    pl.get(id_rot).?.weight = 1.0;
    pl.get(id_add).?.weight = 0.1;

    var graph = animation.AnimationGraph{};
    const n_t = try graph.addNode(.{ .clip = .{ .clip_id = id_trans } });
    const n_r = try graph.addNode(.{ .clip = .{ .clip_id = id_rot } });
    const n_b = try graph.addNode(.{ .blend = .{ .a = n_t, .b = n_r, .weight = 0.0 } });
    const n_a_clip = try graph.addNode(.{ .clip = .{ .clip_id = id_add } });
    const n_add = try graph.addNode(.{ .add = .{ .base = n_b, .additive = n_a_clip, .weight = 0.5 } });

    const s = animation.evaluateGraphNode(&graph, svc, &pl, n_add, tid, 0);
    // Zero-weight rot must NOT leak into result.
    try std.testing.expect(!s.has_rotation);
    // Additive: 4.0 + 10.0 * (0.5 * 0.1) = 4.5
    try std.testing.expectApproxEqAbs(@as(f32, 4.5), s.translation[0], 1e-4);
}

test "AnimationGraph 32-node diamond DAG evaluates in linear time via memoization" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid: animation.TargetId = 1;
    var c = try animation.AnimationClip.init(std.testing.allocator, 1.0, "base");
    try c.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 3, 0, 0 }, .{ 3, 0, 0 } }, .step);
    const cid = try svc.registerClip(c);

    var graph = animation.AnimationGraph{};
    var prev = try graph.addNode(.{ .clip = .{ .clip_id = cid } });
    for (1..animation.AnimationGraph.MAX_NODES) |_| {
        prev = try graph.addNode(.{ .blend = .{ .a = prev, .b = prev, .weight = 0.5 } });
    }
    const s = animation.evaluateGraphNode(&graph, svc, null, prev, tid, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), s.translation[0], 1e-4);
}

test "AnimationService retainClip and releaseClip manage clip lifetime" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const c = try animation.AnimationClip.init(std.testing.allocator, 1.0, "refcounted");
    const cid = try svc.registerClip(c);
    try std.testing.expect(svc.getClip(cid) != null);

    // Retain once (now ref_count == 2)
    try std.testing.expect(svc.retainClip(cid));
    try std.testing.expect(!svc.releaseClip(cid));
    try std.testing.expect(svc.getClip(cid) != null);

    // Final release destroys the clip
    try std.testing.expect(svc.releaseClip(cid));
    try std.testing.expect(svc.getClip(cid) == null);
}
