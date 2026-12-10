const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");

test "ParameterSet set/get/findByName/reset and trigger consumption" {
    const defs = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
        .{ .id = 2, .name = "grounded", .default_value = .{ .bool_ = true } },
        .{ .id = 3, .name = "combo", .default_value = .{ .int = 0 } },
        .{ .id = 4, .name = "jump", .default_value = .{ .trigger = false } },
    };

    var params = try animation.ParameterSet.initFromDefs(&defs);
    try std.testing.expectEqual(@as(?u32, 1), params.findByName("speed"));
    try std.testing.expectEqual(@as(?u32, 4), params.findByName("jump"));
    try std.testing.expectEqual(@as(?u32, null), params.findByName("missing"));

    try std.testing.expect(params.setFloat(1, 3.5));
    try std.testing.expect(!params.setBool(1, true)); // type mismatch
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), params.getFloat(1).?, 1e-6);

    try std.testing.expect(params.setBool(2, false));
    try std.testing.expectEqual(@as(?bool, false), params.getBool(2));

    try std.testing.expect(params.setInt(3, 2));
    try std.testing.expectEqual(@as(?i32, 2), params.getInt(3));

    try std.testing.expect(!params.consumeTrigger(4));
    try std.testing.expect(params.setTrigger(4));
    try std.testing.expect(params.isTriggered(4));
    try std.testing.expect(params.consumeTrigger(4));
    try std.testing.expect(!params.isTriggered(4));

    params.reset();
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), params.getFloat(1).?, 1e-6);
    try std.testing.expectEqual(@as(?bool, true), params.getBool(2));
    try std.testing.expectEqual(@as(?i32, 0), params.getInt(3));
}

test "state transition any-condition mode selects on one match and consumes matching trigger" {
    const defs = [_]animation.ParameterDef{
        .{ .id = 1, .name = "grounded", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "jump", .default_value = .{ .trigger = false } },
    };
    var params = try animation.ParameterSet.initFromDefs(&defs);
    try std.testing.expect(params.setTrigger(2));
    const conditions = [_]animation.TransitionCondition{
        .{ .param_id = 1, .op = .is_true },
        .{ .param_id = 2, .op = .triggered },
    };
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .clip = 1 } },
        .{ .id = 2, .name = "jump", .kind = .{ .clip = 2 } },
    };
    const transitions = [_]animation.StateTransition{.{
        .from_state = 1,
        .to_state = 2,
        .condition_mode = .any,
        .conditions = &conditions,
    }};
    const machine = animation.AnimationStateMachine{
        .states = &states,
        .transitions = &transitions,
        .initial_state_id = 1,
    };
    var runtime = animation.StateMachineRuntime.init(&machine);
    _ = runtime.step(&machine, &params, 0);
    try std.testing.expectEqual(@as(u32, 2), runtime.current_state);
    try std.testing.expect(!params.isTriggered(2));
}

test "PoseBuffer, slerpShortestPath, blendPose, and relative addPose" {
    // Opposite-hemisphere equivalent quaternions should take shortest path (near identity, not 180 deg).
    const q_a = [4]f32{ 0.0, 0.0, 0.0, 1.0 };
    const q_b = [4]f32{ 0.0, 0.0, 0.0, -1.0 };
    const mid = animation.slerpShortestPath(q_a, q_b, 0.5);
    const len = @sqrt(mid[0] * mid[0] + mid[1] * mid[1] + mid[2] * mid[2] + mid[3] * mid[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), len, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), @abs(mid[3]), 1e-5);

    const a = animation.BonePose{
        .translation = .{ 0.0, 0.0, 0.0 },
        .rotation = .{ 0.0, 0.0, 0.0, 1.0 },
        .scale = .{ 1.0, 1.0, 1.0 },
    };
    const b = animation.BonePose{
        .translation = .{ 2.0, 4.0, 6.0 },
        .rotation = .{ 0.0, 0.0, 0.0, 1.0 },
        .scale = .{ 3.0, 3.0, 3.0 },
    };
    const blended = animation.blendPose(a, b, 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), blended.translation[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), blended.translation[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), blended.scale[0], 1e-5);

    // Additive pose identical to ref_pose must produce no change on base.
    const ref_pose = animation.BonePose{
        .translation = .{ 1.0, 2.0, 3.0 },
        .rotation = .{ 0.0, @sin(std.math.pi * 0.25), 0.0, @cos(std.math.pi * 0.25) },
        .scale = .{ 1.0, 1.0, 1.0 },
    };
    const no_op = animation.addPose(b, ref_pose, ref_pose, 1.0);
    try std.testing.expectApproxEqAbs(b.translation[0], no_op.translation[0], 1e-5);
    try std.testing.expectApproxEqAbs(b.rotation[3], no_op.rotation[3], 1e-5);

    // PoseBuffer rest fallback.
    var buf = try animation.PoseBuffer.init(std.testing.allocator, 4);
    defer buf.deinit();
    buf.setRestPose(1, ref_pose);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), buf.getPose(1).translation[0], 1e-5);
    buf.setPose(1, b);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), buf.getPose(1).translation[0], 1e-5);
    buf.resetToRest();
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), buf.getPose(1).translation[0], 1e-5);
}

test "BlendSpace1D edge clamping, interpolation, and duplicate positions" {
    const samples = [_]animation.Sample1D{
        .{ .position = 0.0, .clip_id = 10 },
        .{ .position = 1.0, .clip_id = 20 },
        .{ .position = 1.0, .clip_id = 25 },
        .{ .position = 3.0, .clip_id = 30 },
    };
    const bs = animation.BlendSpace1D{ .id = 1, .name = "locomotion", .samples = &samples };

    const low = bs.evaluate(-5.0);
    try std.testing.expect(low.valid);
    try std.testing.expectEqual(@as(u64, 10), low.clip_a);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), low.weight, 1e-6);

    const mid = bs.evaluate(0.25);
    try std.testing.expectEqual(@as(u64, 10), mid.clip_a);
    try std.testing.expectEqual(@as(u64, 20), mid.clip_b);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), mid.weight, 1e-6);

    const dup = bs.evaluate(1.0);
    try std.testing.expect(dup.valid);
    try std.testing.expect(std.math.isFinite(dup.weight));

    const high = bs.evaluate(10.0);
    try std.testing.expectEqual(@as(u64, 30), high.clip_a);
}

test "BlendSpace2D exact hit, normalized weights, and degenerate collinear layout" {
    const samples = [_]animation.Sample2D{
        .{ .x = 0.0, .y = 0.0, .clip_id = 1 },
        .{ .x = 1.0, .y = 0.0, .clip_id = 2 },
        .{ .x = 0.0, .y = 1.0, .clip_id = 3 },
        .{ .x = 1.0, .y = 1.0, .clip_id = 4 },
    };
    const bs = animation.BlendSpace2D{ .id = 2, .name = "strafe", .samples = &samples };

    const exact = bs.evaluate(1.0, 0.0);
    try std.testing.expectEqual(@as(usize, 1), exact.count);
    try std.testing.expectEqual(@as(u64, 2), exact.clips[0].clip_id);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), exact.clips[0].weight, 1e-6);

    const center = bs.evaluate(0.5, 0.5);
    try std.testing.expectEqual(@as(usize, 4), center.count);
    var sum: f32 = 0.0;
    for (center.clips[0..center.count]) |c| sum += c.weight;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), sum, 1e-5);

    // Degenerate collinear samples.
    const col_samples = [_]animation.Sample2D{
        .{ .x = 0.0, .y = 0.0, .clip_id = 10 },
        .{ .x = 1.0, .y = 0.0, .clip_id = 11 },
        .{ .x = 2.0, .y = 0.0, .clip_id = 12 },
    };
    const col_bs = animation.BlendSpace2D{ .id = 3, .name = "collinear", .samples = &col_samples };
    const col_res = col_bs.evaluate(0.5, 0.0);
    try std.testing.expect(col_res.count > 0);
    var col_sum: f32 = 0.0;
    for (col_res.clips[0..col_res.count]) |c| {
        try std.testing.expect(std.math.isFinite(c.weight));
        col_sum += c.weight;
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), col_sum, 1e-5);
}

test "StateMachineRuntime priority, exit_time, selective trigger consumption, and interruption" {
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .clip = 100 } },
        .{ .id = 2, .name = "walk", .kind = .{ .clip = 101 } },
        .{ .id = 3, .name = "jump", .kind = .{ .clip = 102 }, .looping = false },
        .{ .id = 4, .name = "hurt", .kind = .{ .clip = 103 }, .looping = false },
    };

    const cond_walk = [_]animation.TransitionCondition{
        .{ .param_id = 1, .op = .gt, .threshold = .{ .float = 0.1 } },
    };
    const cond_jump = [_]animation.TransitionCondition{
        .{ .param_id = 2, .op = .triggered },
    };
    const cond_hurt = [_]animation.TransitionCondition{
        .{ .param_id = 3, .op = .triggered },
    };

    const transitions = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .priority = 1, .duration_s = 0.5, .conditions = &cond_walk },
        .{ .from_state = 1, .to_state = 3, .priority = 5, .duration_s = 0.2, .conditions = &cond_jump },
        .{ .from_state = 3, .to_state = 1, .priority = 1, .exit_time = 0.4, .duration_s = 0.0 },
        .{ .any_state = true, .to_state = 4, .priority = 10, .duration_s = 0.1, .can_interrupt = true, .conditions = &cond_hurt },
    };

    const sm = animation.AnimationStateMachine{
        .states = &states,
        .transitions = &transitions,
        .initial_state_id = 1,
    };
    try sm.validate();

    const defs = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
        .{ .id = 2, .name = "jump", .default_value = .{ .trigger = false } },
        .{ .id = 3, .name = "hurt", .default_value = .{ .trigger = false } },
    };
    var params = try animation.ParameterSet.initFromDefs(&defs);
    var rt = animation.StateMachineRuntime.init(&sm);

    // Both walk (priority 1) and jump (priority 5) are satisfied -> jump wins, jump trigger consumed.
    _ = params.setFloat(1, 2.0);
    _ = params.setTrigger(2);
    _ = rt.step(&sm, &params, 0.1);
    try std.testing.expectEqual(@as(u32, 3), rt.current_state);
    try std.testing.expect(!params.isTriggered(2));
    try std.testing.expect(rt.active_transition != null);

    // Interrupt active transition with hurt (any_state, can_interrupt = true).
    _ = params.setTrigger(3);
    _ = rt.step(&sm, &params, 0.05);
    try std.testing.expectEqual(@as(u32, 4), rt.current_state);
    try std.testing.expect(!params.isTriggered(3));
    try std.testing.expectEqual(@as(?u32, 3), rt.prev_state);
    try std.testing.expect(rt.interrupted_blend_alpha > 0.0);

    // Test exit_time on jump -> idle.
    rt = animation.StateMachineRuntime{ .current_state = 3 };
    _ = rt.step(&sm, &params, 0.2);
    try std.testing.expectEqual(@as(u32, 3), rt.current_state);
    _ = rt.step(&sm, &params, 0.25);
    try std.testing.expectEqual(@as(u32, 1), rt.current_state);
}

test "RootMotionExtractor loop wrap and zeroVisualRoot" {
    var ext = animation.RootMotionExtractor{};
    const start_pose = animation.BonePose{ .translation = .{ 0.0, 0.0, 0.0 } };
    const end_pose = animation.BonePose{ .translation = .{ 0.0, 0.0, 10.0 } };

    // First sample establishes baseline (zero delta).
    const d0 = ext.extract(.{ .translation = .{ 0.0, 0.0, 8.0 } }, false, start_pose, end_pose);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), d0.translation[2], 1e-5);

    // Normal forward step: 8.0 -> 9.5 = +1.5
    const d1 = ext.extract(.{ .translation = .{ 0.0, 0.0, 9.5 } }, false, start_pose, end_pose);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), d1.translation[2], 1e-5);

    // Loop wrap: 9.5 -> 10.0 (+0.5) then 0.0 -> 1.0 (+1.0) = +1.5 (no -8.5 snap!)
    const d2 = ext.extract(.{ .translation = .{ 0.0, 0.0, 1.0 } }, true, start_pose, end_pose);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), d2.translation[2], 1e-5);

    var visual_root = animation.BonePose{
        .translation = .{ 1.0, 2.0, 3.0 },
        .rotation = .{ 0.0, 0.7071, 0.0, 0.7071 },
    };
    animation.RootMotionExtractor.zeroVisualRoot(&visual_root, animation.BonePose.identity);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), visual_root.translation[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), visual_root.rotation[3], 1e-6);
}

test "BoneAttachment syncs transform and safely no-ops when bone or skeleton despawned" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(animation.module());
    try app.initialize();

    const skel = try app.world.spawn();
    const bone = try app.world.spawn();
    const sword = try app.world.spawn();

    var bone_gxf = scene.incremental.GlobalTransform3D{};
    bone_gxf.m[12] = 5.0;
    bone_gxf.m[13] = 2.0;
    bone_gxf.m[14] = -1.0;
    try app.world.set(bone, scene.incremental.GlobalTransform3D, bone_gxf);

    try app.world.set(sword, scene.incremental.LocalTransform3D, .{});
    try app.world.set(sword, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(sword, animation.BoneAttachment, .{
        .skeleton_entity = skel,
        .bone_entity = bone,
        .offset_pos = .{ 0.0, 1.0, 0.0 },
    });

    try app.tick(0.016);
    const sword_lxf = app.world.getConst(sword, scene.incremental.LocalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), sword_lxf.translation[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), sword_lxf.translation[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), sword_lxf.translation[2], 1e-4);

    // Despawn bone and verify system does not crash or corrupt sword transform.
    try std.testing.expect(try app.world.despawn(bone));
    try app.tick(0.016);
    const sword_after = app.world.getConst(sword, scene.incremental.LocalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), sword_after.translation[0], 1e-4);
}

test "LookAt and TwoBoneIK handle normal, unreachable, and degenerate poses safely" {
    const q_look = animation.solveLookAt(
        .{ 0.0, 0.0, 0.0 },
        .{ 0.0, 0.0, 1.0 },
        .{ 10.0, 0.0, 0.0 },
        .{ .max_yaw_rad = 0.5, .max_pitch_rad = 0.5, .weight = 1.0 },
    );
    const q_len = @sqrt(q_look[0] * q_look[0] + q_look[1] * q_look[1] + q_look[2] * q_look[2] + q_look[3] * q_look[3]);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), q_len, 1e-5);

    // Degenerate look-at (target == origin) returns identity.
    const q_deg = animation.solveLookAt(.{ 0, 0, 0 }, .{ 0, 0, 1 }, .{ 0, 0, 0 }, .{});
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), q_deg[3], 1e-5);

    // Reachable 2-bone IK.
    const reach = animation.TwoBoneIK.solveTwoBone(
        .{ 0, 0, 0 },
        .{ 0, 1, 0 },
        .{ 0, 2, 0 },
        .{ 0, 1.2, 0.8 },
        .{ 0, 1, 1 },
    );
    try std.testing.expect(reach.reached);
    try std.testing.expect(std.math.isFinite(reach.root_rotation[3]));
    try std.testing.expect(std.math.isFinite(reach.mid_rotation[3]));

    // Unreachable 2-bone IK (target far beyond L1 + L2).
    const far = animation.TwoBoneIK.solveTwoBone(
        .{ 0, 0, 0 },
        .{ 0, 1, 0 },
        .{ 0, 2, 0 },
        .{ 0, 100, 0 },
        .{ 0, 1, 0 }, // collinear pole too
    );
    try std.testing.expect(!far.reached);
    try std.testing.expect(std.math.isFinite(far.root_rotation[3]));
    try std.testing.expect(std.math.isFinite(far.mid_rotation[3]));
}

test "AnimationControllerAsset validation catches invalid schemas and accepts valid ones" {
    const valid_states = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .blend_space_1d = 7 } },
    };
    const valid_sm = [_]animation.AnimationStateMachine{
        .{ .states = &valid_states, .initial_state_id = 1 },
    };
    const valid_bs1_samples = [_]animation.Sample1D{
        .{ .position = 0.0, .clip_id = 10 },
    };
    const valid_bs1 = [_]animation.BlendSpace1D{
        .{ .id = 7, .name = "move", .param_x_id = 1, .samples = &valid_bs1_samples },
    };
    const valid_params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
    };

    const good = animation.AnimationControllerAsset{
        .name = "hero_controller",
        .version = 1,
        .parameters = &valid_params,
        .state_machines = &valid_sm,
        .blend_spaces_1d = &valid_bs1,
    };
    try good.validate();

    const bad_name = animation.AnimationControllerAsset{ .name = "" };
    try std.testing.expectError(error.EmptyControllerName, bad_name.validate());

    const bad_bs_ref = animation.AnimationControllerAsset{
        .name = "missing_bs",
        .state_machines = &valid_sm,
    };
    try std.testing.expectError(error.InvalidBlendSpaceReference, bad_bs_ref.validate());
}

fn makeTranslationClip(
    allocator: std.mem.Allocator,
    target: animation.TargetId,
    duration: f32,
    p0: [3]f32,
    p1: [3]f32,
) !animation.AnimationClip {
    var c = try animation.AnimationClip.init(allocator, duration, "test_clip");
    errdefer c.deinit();
    try c.addVec3Track(target, .translation, &.{ 0.0, duration }, &.{ p0, p1 }, .linear);
    return c;
}

test "Dynamic PoseBuffer supports 200+ bones without truncation" {
    var buf = try animation.PoseBuffer.init(std.testing.allocator, 200);
    defer buf.deinit();
    try std.testing.expectEqual(@as(usize, 200), buf.bone_count);

    buf.setTargetId(199, 9999);
    buf.setRestPose(199, .{ .translation = .{ 1.0, 2.0, 3.0 } });
    try std.testing.expectEqual(@as(?usize, 199), buf.findBoneByTargetId(9999));
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), buf.getPose(199).translation[2], 1e-5);

    buf.setPose(199, .{ .translation = .{ 4.0, 5.0, 6.0 } });
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), buf.getPose(199).translation[0], 1e-5);

    try buf.resize(250);
    try std.testing.expectEqual(@as(usize, 250), buf.bone_count);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), buf.getPose(199).translation[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), buf.getPose(249).translation[0], 1e-5);

    var copy = try animation.PoseBuffer.init(std.testing.allocator, 1);
    defer copy.deinit();
    try copy.copyFrom(&buf);
    try std.testing.expectEqual(@as(usize, 250), copy.bone_count);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), copy.getPose(199).translation[0], 1e-5);
}

test "AnimationControllerAsset register/retain/release lifecycle and expanded validation errors" {
    var svc = animation.AnimationService.init(std.testing.allocator);
    defer svc.deinit();

    const tid = animation.targetIdFromName("Root");
    const cid1 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    const cid2 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 2, 0, 0 }));
    const cid3 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 3, 0, 0 }));
    std.debug.assert(cid1 == 1 and cid2 == 2 and cid3 == 3);

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
        .{ .id = 2, .name = "is_airborne", .default_value = .{ .bool_ = false } },
    };
    const bs_samples = [_]animation.Sample1D{
        .{ .position = 0.0, .clip_id = cid1 },
        .{ .position = 5.0, .clip_id = cid2 },
    };
    const bs1 = [_]animation.BlendSpace1D{
        .{ .id = 10, .name = "locomotion", .param_x_id = 1, .samples = &bs_samples },
    };
    const conds_ok = [_]animation.TransitionCondition{
        .{ .param_id = 2, .op = .is_true },
    };
    const states_ok = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .blend_space_1d = 10 } },
        .{ .id = 2, .name = "air", .kind = .{ .clip = cid3 } },
    };
    const trans_ok = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 0.2, .conditions = &conds_ok },
    };
    const sms_ok = [_]animation.AnimationStateMachine{
        .{ .states = &states_ok, .transitions = &trans_ok, .initial_state_id = 1 },
    };

    const ctrl = animation.AnimationControllerAsset{
        .name = "lifecycle_ctrl",
        .parameters = &params,
        .state_machines = &sms_ok,
        .blend_spaces_1d = &bs1,
    };
    try ctrl.validate();
    try ctrl.validateWithClips(&.{ cid1, cid2, cid3 });
    try std.testing.expectError(error.InvalidClipReference, ctrl.validateWithClips(&.{ cid1, cid2 }));

    const ctrl_id = try svc.registerController(ctrl);
    try std.testing.expect(svc.getController(ctrl_id) != null);
    try std.testing.expect(svc.retainController(ctrl_id));
    try std.testing.expect(!svc.releaseController(ctrl_id)); // ref_count 2 -> 1
    try std.testing.expect(svc.getController(ctrl_id) != null);
    try std.testing.expect(svc.releaseController(ctrl_id)); // ref_count 1 -> 0 (destroyed)
    try std.testing.expect(svc.getController(ctrl_id) == null);

    // Type mismatch: bool param with .gt float threshold.
    const bad_conds = [_]animation.TransitionCondition{
        .{ .param_id = 2, .op = .gt, .threshold = .{ .float = 1.0 } },
    };
    const bad_trans = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .conditions = &bad_conds },
    };
    const bad_sm_type = [_]animation.AnimationStateMachine{
        .{ .states = &states_ok, .transitions = &bad_trans, .initial_state_id = 1 },
    };
    const bad_type_ctrl = animation.AnimationControllerAsset{
        .name = "bad_type",
        .parameters = &params,
        .state_machines = &bad_sm_type,
        .blend_spaces_1d = &bs1,
    };
    try std.testing.expectError(error.IncompatibleParameterType, bad_type_ctrl.validate());

    // Empty blend space error.
    const empty_bs = [_]animation.BlendSpace1D{.{ .id = 10, .name = "empty" }};
    const empty_bs_ctrl = animation.AnimationControllerAsset{
        .name = "empty_bs",
        .parameters = &params,
        .state_machines = &sms_ok,
        .blend_spaces_1d = &empty_bs,
    };
    try std.testing.expectError(error.EmptyBlendSpace, empty_bs_ctrl.validate());

    // Unsorted 1D samples error.
    const unsorted_samples = [_]animation.Sample1D{
        .{ .position = 2.0, .clip_id = 1 },
        .{ .position = 1.0, .clip_id = 2 },
    };
    const unsorted_bs = [_]animation.BlendSpace1D{.{ .id = 10, .name = "unsorted", .samples = &unsorted_samples }};
    const unsorted_ctrl = animation.AnimationControllerAsset{
        .name = "unsorted",
        .parameters = &params,
        .state_machines = &sms_ok,
        .blend_spaces_1d = &unsorted_bs,
    };
    try std.testing.expectError(error.UnsortedBlendSpaceSamples, unsorted_ctrl.validate());

    // Self-transition error.
    const self_trans = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 1 },
    };
    const self_sm = [_]animation.AnimationStateMachine{
        .{ .states = &states_ok, .transitions = &self_trans, .initial_state_id = 1 },
    };
    const self_ctrl = animation.AnimationControllerAsset{
        .name = "self_tr",
        .parameters = &params,
        .state_machines = &self_sm,
        .blend_spaces_1d = &bs1,
    };
    try std.testing.expectError(error.SelfTransition, self_ctrl.validate());

    // Negative duration error.
    const neg_trans = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = -0.5 },
    };
    const neg_sm = [_]animation.AnimationStateMachine{
        .{ .states = &states_ok, .transitions = &neg_trans, .initial_state_id = 1 },
    };
    const neg_ctrl = animation.AnimationControllerAsset{
        .name = "neg_dur",
        .parameters = &params,
        .state_machines = &neg_sm,
        .blend_spaces_1d = &bs1,
    };
    try std.testing.expectError(error.NegativeDuration, neg_ctrl.validate());
}

test "Animator ECS runtime drives AnimationTarget LocalTransform3D (Idle -> Walk -> Run)" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const bone_tid = animation.targetIdFromName("Spine");

    const idle_id = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    const walk_id = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 2, 0, 0 }, .{ 2, 0, 0 }));
    const run_id = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 6, 0, 0 }, .{ 6, 0, 0 }));

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
    };
    const bs_samples = [_]animation.Sample1D{
        .{ .position = 1.0, .clip_id = walk_id },
        .{ .position = 5.0, .clip_id = run_id },
    };
    const bs1 = [_]animation.BlendSpace1D{
        .{ .id = 1, .name = "move", .param_x_id = 1, .samples = &bs_samples },
    };
    const cond_move = [_]animation.TransitionCondition{
        .{ .param_id = 1, .op = .gt, .threshold = .{ .float = 0.5 } },
    };
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .clip = idle_id } },
        .{ .id = 2, .name = "move", .kind = .{ .blend_space_1d = 1 } },
    };
    const transitions = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 0.0, .conditions = &cond_move },
    };
    const sms = [_]animation.AnimationStateMachine{
        .{ .states = &states, .transitions = &transitions, .initial_state_id = 1 },
    };
    const ctrl_id = try svc.registerController(.{
        .name = "loco",
        .parameters = &params,
        .state_machines = &sms,
        .blend_spaces_1d = &bs1,
    });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = bone_tid, .player = rig });

    // Frame 1: Idle -> translation.x == 0.
    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);

    // Transition to Walk (speed = 1.0 -> walk_id, x == 2.0).
    _ = app.world.get(rig, animation.Animator).?.params.setFloat(1, 1.0);
    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);

    // Blend Space -> Run (speed = 5.0 -> run_id, x == 6.0).
    _ = app.world.get(rig, animation.Animator).?.params.setFloat(1, 5.0);
    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 6.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
}

test "Transition interruption preserves composite pose without snapping" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const bone_tid = animation.targetIdFromName("Arm");

    // State 1 = x=0, State 2 = x=10, State 3 = x=10.
    const c1 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    const c2 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 10, 0, 0 }, .{ 10, 0, 0 }));
    const c3 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 10, 0, 0 }, .{ 10, 0, 0 }));

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "go2", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "hurt", .default_value = .{ .trigger = false } },
    };
    const cond2 = [_]animation.TransitionCondition{.{ .param_id = 1, .op = .is_true }};
    const cond3 = [_]animation.TransitionCondition{.{ .param_id = 2, .op = .triggered }};
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "s1", .kind = .{ .clip = c1 } },
        .{ .id = 2, .name = "s2", .kind = .{ .clip = c2 } },
        .{ .id = 3, .name = "s3", .kind = .{ .clip = c3 } },
    };
    const transitions = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .priority = 1, .duration_s = 1.0, .conditions = &cond2 },
        .{ .any_state = true, .to_state = 3, .priority = 10, .duration_s = 1.0, .can_interrupt = true, .conditions = &cond3 },
    };
    const sms = [_]animation.AnimationStateMachine{
        .{ .states = &states, .transitions = &transitions, .initial_state_id = 1 },
    };
    const ctrl_id = try svc.registerController(.{ .name = "int_ctrl", .parameters = &params, .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = bone_tid, .player = rig });

    // Initialize runtime, then start transition 1 -> 2 and advance 0.5s -> midpoint pose x = 5.0.
    try app.tick(0.016);
    _ = app.world.get(rig, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.0); // starts transition 1 -> 2
    try app.tick(0.5); // advances transition halfway (alpha = 0.5 -> x = 5.0)
    const mid_x = app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0];
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), mid_x, 1e-4);

    // Interrupt with hurt -> 3 (duration 1.0s). At dt=0.0, composite pose must stay near 5.0, not snap to 10.0!
    _ = app.world.get(rig, animation.Animator).?.params.setTrigger(2);
    try app.tick(0.0);
    const post_int_x = app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0];
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), post_int_x, 1e-4);
    try std.testing.expect(svc.hasInterruptedPose(rig, 0));
}

test "Multi-layer blending (override + additive with AnimationMask)" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const leg_tid = animation.targetIdFromName("Leg");
    const arm_tid = animation.targetIdFromName("Arm");

    var base_clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "base");
    try base_clip.addVec3Track(leg_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 1, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    try base_clip.addVec3Track(arm_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 2, 0, 0 }, .{ 2, 0, 0 } }, .linear);
    const base_id = try svc.registerClip(base_clip);

    var add_clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "add");
    try add_clip.addVec3Track(leg_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 10, 0, 0 }, .{ 10, 0, 0 } }, .linear);
    try add_clip.addVec3Track(arm_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0.5, 0, 0 }, .{ 0.5, 0, 0 } }, .linear);
    const add_id = try svc.registerClip(add_clip);

    const s0 = [_]animation.AnimationState{.{ .id = 1, .name = "base", .kind = .{ .clip = base_id } }};
    const s1 = [_]animation.AnimationState{.{ .id = 1, .name = "add", .kind = .{ .clip = add_id } }};
    const sms = [_]animation.AnimationStateMachine{
        .{ .states = &s0, .initial_state_id = 1 },
        .{ .states = &s1, .initial_state_id = 1 },
    };
    const ctrl_id = try svc.registerController(.{ .name = "layers_ctrl", .state_machines = &sms });

    var arm_mask = animation.AnimationMask{};
    arm_mask.add(arm_tid);

    var anim_comp = animation.Animator{ .controller_id = ctrl_id, .layer_count = 2 };
    anim_comp.layers[0] = .{ .id = 0, .weight = 1.0, .blend_mode = .override, .state_machine = .{ .current_state = 1 } };
    anim_comp.layers[1] = .{ .id = 1, .weight = 1.0, .blend_mode = .additive, .mask = arm_mask, .state_machine = .{ .current_state = 1 } };

    const rig = try app.world.spawn();
    const leg = try app.world.spawn();
    const arm = try app.world.spawn();
    try app.world.set(rig, animation.Animator, anim_comp);
    try app.world.set(leg, scene.incremental.LocalTransform3D, .{});
    try app.world.set(leg, animation.AnimationTarget, .{ .id = leg_tid, .player = rig });
    try app.world.set(arm, scene.incremental.LocalTransform3D, .{});
    try app.world.set(arm, animation.AnimationTarget, .{ .id = arm_tid, .player = rig });

    try app.tick(0.016);
    // Leg is masked out from layer 1 -> stays at base 1.0.
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.world.getConst(leg, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
    // Arm receives additive +0.5 on top of base 2.0 -> 2.5.
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), app.world.getConst(arm, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
}

test "BoneAttachment converts to parent-local space when Parent is present" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const skel = try app.world.spawn();
    const bone = try app.world.spawn();
    const holder = try app.world.spawn();
    const sword = try app.world.spawn();

    var bone_gxf = scene.incremental.GlobalTransform3D{};
    bone_gxf.m[12] = 10.0;
    try app.world.set(bone, scene.incremental.GlobalTransform3D, bone_gxf);

    var holder_gxf = scene.incremental.GlobalTransform3D{};
    holder_gxf.m[12] = 4.0;
    try app.world.set(holder, scene.incremental.GlobalTransform3D, holder_gxf);

    try scene.graph.reparent(&app.world, sword, holder, .{});
    try app.world.set(sword, scene.incremental.LocalTransform3D, .{});
    try app.world.set(sword, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(sword, animation.BoneAttachment, .{
        .skeleton_entity = skel,
        .bone_entity = bone,
        .offset_pos = .{ 1.0, 0.0, 0.0 },
    });

    try app.tick(0.016);
    // World target = 10 + 1 = 11; parent is at 4 -> local translation must be 7.
    const sword_lxf = app.world.getConst(sword, scene.incremental.LocalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), sword_lxf.translation[0], 1e-4);
}

test "RootMotion integrated with Animator preserves non-identity rest pose" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const root_tid = animation.targetIdFromName("Root");

    // Clip moves root along +Z from 1.0 to 3.0 over 1.0s.
    const walk_id = try svc.registerClip(try makeTranslationClip(std.testing.allocator, root_tid, 1.0, .{ 0, 1, 1 }, .{ 0, 1, 3 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "walk", .kind = .{ .clip = walk_id } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "rm_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    const root_bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id, .root_bone_target = root_tid });
    // Non-identity rest pose Y = 1.0, Z = 1.0.
    try app.world.set(root_bone, scene.incremental.LocalTransform3D, .{ .translation = .{ 0.0, 1.0, 1.0 } });
    try app.world.set(root_bone, animation.AnimationTarget, .{ .id = root_tid, .player = rig });

    try app.tick(0.25); // baseline sample at t=0.25 (z=1.5)
    try app.tick(0.25); // t=0.50 (z=2.0) -> delta Z = +0.5
    const rm = app.world.getConst(rig, animation.Animator).?.root_motion;
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), rm.translation[2], 1e-4);

    // Visual root must be reset to its non-identity rest pose (Y=1.0, Z=1.0), not zeroed to (0,0,0)!
    const root_lxf = app.world.getConst(root_bone, scene.incremental.LocalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), root_lxf.translation[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), root_lxf.translation[2], 1e-4);
}

test "IK components apply in default animation.module() pipeline" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const head = try app.world.spawn();
    try app.world.set(head, scene.incremental.LocalTransform3D, .{});
    try app.world.set(head, animation.IKRig, .{ .enabled = true, .weight = 1.0 });
    try app.world.set(head, animation.LookAtConstraintComponent, .{
        .target_position = .{ 5.0, 0.0, 5.0 },
        .forward = .{ 0.0, 0.0, 1.0 },
    });

    try app.tick(0.016);
    const lxf = app.world.getConst(head, scene.incremental.LocalTransform3D).?;
    // Looking toward (+5, 0, +5) from origin rotates away from identity quaternion (w < 1.0).
    try std.testing.expect(lxf.rotation[3] < 0.99);
}

test "1000 Animator spawn and despawn leaves zero animator_runtimes" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const bone_tid = animation.targetIdFromName("Root");
    const clip_id = try svc.registerClip(try makeTranslationClip(std.testing.allocator, bone_tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "idle", .kind = .{ .clip = clip_id } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "spawn_ctrl", .state_machines = &sms });

    var entities: [1000]engine.EntityHandle = undefined;
    for (0..1000) |i| {
        const e = try app.world.spawn();
        try app.world.set(e, animation.Animator, .{ .controller_id = ctrl_id });
        entities[i] = e;
    }
    try app.tick(0.016);
    try std.testing.expectEqual(@as(usize, 1000), svc.animator_runtimes.count());

    for (entities) |e| {
        try std.testing.expect(try app.world.despawn(e));
    }
    try app.tick(0.016);
    try std.testing.expectEqual(@as(usize, 0), svc.animator_runtimes.count());
}

test "Despawn Animator mid-transition with interrupted pose leaks zero memory" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Arm");
    const c1 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    const c2 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 10, 0, 0 }, .{ 10, 0, 0 }));
    const c3 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 20, 0, 0 }, .{ 20, 0, 0 }));

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "go2", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "hurt", .default_value = .{ .trigger = false } },
    };
    const cond2 = [_]animation.TransitionCondition{.{ .param_id = 1, .op = .is_true }};
    const cond3 = [_]animation.TransitionCondition{.{ .param_id = 2, .op = .triggered }};
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "s1", .kind = .{ .clip = c1 } },
        .{ .id = 2, .name = "s2", .kind = .{ .clip = c2 } },
        .{ .id = 3, .name = "s3", .kind = .{ .clip = c3 } },
    };
    const transitions = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 1.0, .conditions = &cond2 },
        .{ .any_state = true, .to_state = 3, .priority = 5, .duration_s = 1.0, .conditions = &cond3 },
    };
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &transitions, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "mid_despawn", .parameters = &params, .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    try app.tick(0.016);
    _ = app.world.get(rig, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.0);
    try app.tick(0.4);
    _ = app.world.get(rig, animation.Animator).?.params.setTrigger(2);
    try app.tick(0.0);
    try std.testing.expect(svc.hasInterruptedPose(rig, 0));

    // Despawn rig mid-interrupted-transition; std.testing.allocator verifies 0 leaks.
    try std.testing.expect(try app.world.despawn(rig));
    try app.tick(0.016);
    try std.testing.expectEqual(@as(usize, 0), svc.animator_runtimes.count());
}

test "Controller and clip ownership: retain/release and removeClip error.ClipInUse" {
    var svc = animation.AnimationService.init(std.testing.allocator);
    defer svc.deinit();

    const tid = animation.targetIdFromName("Root");
    const cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "idle", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "own_ctrl", .state_machines = &sms });

    // Clip is retained by controller (ref_count == 2), so removeClip must fail with error.ClipInUse.
    try std.testing.expectError(error.ClipInUse, svc.removeClip(cid));
    // Releasing caller's ref drops ref_count 2 -> 1; clip remains alive for the controller.
    try std.testing.expect(!svc.releaseClip(cid));
    try std.testing.expect(svc.getClip(cid) != null);

    // Releasing controller destroys controller and releases its retained clip (1 -> 0).
    try std.testing.expect(svc.releaseController(ctrl_id));
    try std.testing.expect(svc.getController(ctrl_id) == null);
    try std.testing.expect(svc.getClip(cid) == null);
}

test "Controller replacement releases old controller, resets layers/params, and binds new controller" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Spine");
    const c1 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 1, 0, 0 }, .{ 1, 0, 0 }));
    const c2 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 5, 0, 0 }, .{ 5, 0, 0 }));

    const p1 = [_]animation.ParameterDef{.{ .id = 1, .name = "alpha", .default_value = .{ .float = 0.0 } }};
    const s1 = [_]animation.AnimationState{.{ .id = 1, .name = "a", .kind = .{ .clip = c1 } }};
    const sm1 = [_]animation.AnimationStateMachine{.{ .states = &s1, .initial_state_id = 1 }};
    const ctrl1 = try svc.registerController(.{ .name = "ctrl1", .parameters = &p1, .state_machines = &sm1 });

    const p2 = [_]animation.ParameterDef{.{ .id = 2, .name = "beta", .default_value = .{ .bool_ = true } }};
    const s2 = [_]animation.AnimationState{.{ .id = 10, .name = "b", .kind = .{ .clip = c2 } }};
    const sm2 = [_]animation.AnimationStateMachine{.{ .states = &s2, .initial_state_id = 10 }};
    const ctrl2 = try svc.registerController(.{ .name = "ctrl2", .parameters = &p2, .state_machines = &sm2 });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl1 });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
    try std.testing.expectEqual(@as(?u32, 1), app.world.getConst(rig, animation.Animator).?.params.findByName("alpha"));

    // Release caller's ref to ctrl1; AnimatorRuntime still holds a ref so ctrl1 stays alive.
    try std.testing.expect(!svc.releaseController(ctrl1));
    try std.testing.expect(svc.getController(ctrl1) != null);

    // Switch Animator to ctrl2: old ctrl1 ref is released (destroying ctrl1), params/layers reset to ctrl2.
    app.world.get(rig, animation.Animator).?.controller_id = ctrl2;
    try app.tick(0.016);
    try std.testing.expect(svc.getController(ctrl1) == null);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
    try std.testing.expectEqual(@as(?u32, null), app.world.getConst(rig, animation.Animator).?.params.findByName("alpha"));
    try std.testing.expectEqual(@as(?u32, 2), app.world.getConst(rig, animation.Animator).?.params.findByName("beta"));
}

test "Crossfade fires outgoing clip events once and frozen_pose freezes outgoing clock" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Foot");

    const c_out = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 10, 0, 0 }));
    try svc.addClipEvent(c_out, .{ .time_s = 0.25, .name = "step_out" });
    const c_in = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 20, 0, 0 }, .{ 20, 0, 0 }));

    const params = [_]animation.ParameterDef{.{ .id = 1, .name = "go", .default_value = .{ .bool_ = false } }};
    const cond = [_]animation.TransitionCondition{.{ .param_id = 1, .op = .is_true }};
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "out", .kind = .{ .clip = c_out } },
        .{ .id = 2, .name = "in", .kind = .{ .clip = c_in } },
    };
    const trans = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 0.5, .mode = .crossfade, .conditions = &cond },
    };
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &trans, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "ev_ctrl", .parameters = &params, .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    const Counter = struct {
        step_count: usize = 0,
        frozen_hits: usize = 0,
        frozen_entity: u64 = 0,

        fn onStep(ctx: ?*anyopaque, env: engine.events.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.frozen_entity != 0 and env.entity_handle == self.frozen_entity) {
                self.frozen_hits += 1;
            } else {
                self.step_count += 1;
            }
        }
    };
    var counter = Counter{};
    _ = try app.events.subscribe(9991, "step_out", Counter.onStep, &counter);

    // Advance 0.1s in state 1 (before event at 0.25s).
    try app.tick(0.1);
    _ = app.world.get(rig, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.0); // trigger crossfade at exit_pose_time = 0.1

    // Step 4 frames of 0.1s each across the crossfade (outgoing clock goes 0.1 -> 0.5).
    for (0..4) |_| {
        try app.tick(0.1);
    }
    try std.testing.expectEqual(@as(usize, 1), counter.step_count);

    // Also verify TransitionMode.frozen_pose holds exit_pose_time without advancing outgoing clock.
    const trans_frozen = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 0.5, .mode = .frozen_pose, .conditions = &cond },
    };
    const sms_f = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &trans_frozen, .initial_state_id = 1 }};
    const ctrl_f = try svc.registerController(.{ .name = "ev_ctrl_f", .parameters = &params, .state_machines = &sms_f });
    const rig_f = try app.world.spawn();
    counter.frozen_entity = @bitCast(rig_f);
    try app.world.set(rig_f, animation.Animator, .{ .controller_id = ctrl_f });
    try app.tick(0.2); // exit_pose_time will be 0.2 (before 0.25)
    _ = app.world.get(rig_f, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.0);
    for (0..3) |_| {
        try app.tick(0.1);
    }
    try std.testing.expectEqual(@as(usize, 0), counter.frozen_hits);
}

test "Disabled Animator or invalid controller_id does not overwrite LocalTransform3D" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Hand");
    const cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 9, 0, 0 }, .{ 9, 0, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "pose", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "dis_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id, .enabled = false });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{ .translation = .{ 42, 0, 0 } });
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 42.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);

    // Enable with invalid controller_id -> still does not overwrite.
    app.world.get(rig, animation.Animator).?.enabled = true;
    app.world.get(rig, animation.Animator).?.controller_id = 999999;
    try app.tick(0.016);
    try std.testing.expectApproxEqAbs(@as(f32, 42.0), app.world.getConst(bone, scene.incremental.LocalTransform3D).?.translation[0], 1e-4);
}

test "Parented rotated IK (90 deg and 180 deg) converts to parent-local space without accumulating" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const head_tid = animation.targetIdFromName("Head");
    const idle_cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, head_tid, 1.0, .{ 0, 1, 0 }, .{ 0, 1, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "idle", .kind = .{ .clip = idle_cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "ik_ctrl", .state_machines = &sms });

    // Parent rotated 90 degrees around Y: q = (0, sin(45), 0, cos(45)).
    const s45 = @sin(std.math.pi * 0.25);
    const parent = try app.world.spawn();
    try app.world.set(parent, scene.incremental.LocalTransform3D, .{ .rotation = .{ 0, s45, 0, s45 } });
    try app.world.set(parent, scene.incremental.GlobalTransform3D, .{});

    const rig = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });

    const head = try app.world.spawn();
    try scene.graph.reparent(&app.world, head, parent, .{});
    try app.world.set(head, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try app.world.set(head, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(head, animation.AnimationTarget, .{ .id = head_tid, .player = rig });
    // Target is at (0, 1, 5) in world space (+Z). Since parent is rotated +90 deg around Y,
    // head's local rotation must counter-rotate -90 deg around Y so world forward aligns with +Z.
    try app.world.set(head, animation.LookAtConstraintComponent, .{
        .target_position = .{ 0.0, 1.0, 5.0 },
        .forward = .{ 0.0, 0.0, 1.0 },
    });

    // Run 5 frames; Animator restores base pose before IK each frame so rotation stays stable!
    for (0..5) |_| {
        try app.tick(0.016);
    }
    const g_rot = app.world.getConst(head, scene.incremental.GlobalTransform3D).?.m;
    // Column 2 (world +Z axis of head) should point toward (0, 0, +1).
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), g_rot[8], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), g_rot[10], 1e-3);

    // Rotate parent 180 degrees around Y and target (5, 1, 0) (+X world).
    app.world.get(parent, scene.incremental.LocalTransform3D).?.rotation = .{ 0, 1, 0, 0 };
    app.world.get(head, animation.LookAtConstraintComponent).?.target_position = .{ 5.0, 1.0, 0.0 };
    for (0..5) |_| {
        try app.tick(0.016);
    }
    const g_rot2 = app.world.getConst(head, scene.incremental.GlobalTransform3D).?.m;
    // Column 2 (world forward of head) should point toward +X (1, 0, 0).
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), g_rot2[8], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), g_rot2[10], 1e-3);
}

test "BoneAttachment has zero 1-frame lag behind Animator" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const hand_tid = animation.targetIdFromName("RightHand");
    const cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, hand_tid, 1.0, .{ 7, 2, 0 }, .{ 7, 2, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "hold", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "att_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    const hand = try app.world.spawn();
    const sword = try app.world.spawn();

    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(hand, scene.incremental.LocalTransform3D, .{});
    try app.world.set(hand, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(hand, animation.AnimationTarget, .{ .id = hand_tid, .player = rig });
    try app.world.set(sword, scene.incremental.LocalTransform3D, .{});
    try app.world.set(sword, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(sword, animation.BoneAttachment, .{
        .skeleton_entity = rig,
        .bone_entity = hand,
        .offset_pos = .{ 1.0, 0.0, 0.0 },
    });

    // On the VERY FIRST tick, sword must already be at hand (7, 2, 0) + offset (1, 0, 0) = (8, 2, 0)!
    try app.tick(0.016);
    const sword_gxf = app.world.getConst(sword, scene.incremental.GlobalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), sword_gxf.m[12], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), sword_gxf.m[13], 1e-4);
}

test "AssetService loads .animctrl JSON and registers AnimationControllerAsset" {
    const assets_pkg = animation.assets_pkg;

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.resources.insert(assets_pkg.AssetService, assets_pkg.AssetService.init(std.testing.allocator));
    errdefer _ = app.resources.remove(assets_pkg.AssetService);
    const asset_svc = app.resources.get(assets_pkg.AssetService).?;

    var mem_src = assets_pkg.MemoryAssetSource.init(std.testing.allocator);
    defer mem_src.deinit();
    const json_src =
        \\{
        \\  "name": "hero_ctrl",
        \\  "version": 1,
        \\  "parameters": [
        \\    { "id": 1, "name": "speed", "type": "float", "default": 0.0 },
        \\    { "id": 2, "name": "jump", "type": "trigger", "default": false }
        \\  ],
        \\  "blend_spaces_1d": [
        \\    {
        \\      "id": 10,
        \\      "name": "loco",
        \\      "param_x_id": 1,
        \\      "samples": [
        \\        { "position": 0.0, "clip_id": 1 },
        \\        { "position": 5.0, "clip_id": 2 }
        \\      ]
        \\    }
        \\  ],
        \\  "state_machines": [
        \\    {
        \\      "initial_state_id": 1,
        \\      "states": [
        \\        { "id": 1, "name": "idle", "clip_id": 1 },
        \\        { "id": 2, "name": "move", "blend_space_1d": 10 }
        \\      ],
        \\      "transitions": [
        \\        {
        \\          "from_state": 1,
        \\          "to_state": 2,
        \\          "duration_s": 0.25,
        \\          "mode": "crossfade",
        \\          "condition_mode": "any",
        \\          "conditions": [
        \\            { "param_id": 1, "op": "gt", "threshold": 1 }
        \\          ]
        \\        }
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    try mem_src.put("hero.animctrl", json_src);
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 9999));

    try app.registerModule(animation.module());
    try app.initialize();

    const anim_svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Root");
    _ = try anim_svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    _ = try anim_svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 2, 0, 0 }));

    const handle = try asset_svc.loadUri("memory://hero.animctrl");
    const loaded_ctrl = asset_svc.getTyped(animation.LoadedControllerAsset, handle) orelse return error.TestUnexpectedResult;
    try std.testing.expect(loaded_ctrl.registered);
    const ctrl = anim_svc.getController(loaded_ctrl.controller_id).?;
    try std.testing.expectEqualStrings("hero_ctrl", ctrl.name);
    try std.testing.expectEqual(@as(usize, 2), ctrl.parameters.len);
    try std.testing.expectEqual(@as(usize, 1), ctrl.state_machines.len);
    try std.testing.expectEqual(@as(usize, 2), ctrl.state_machines[0].states.len);
    try std.testing.expectEqual(animation.ConditionMode.any, ctrl.state_machines[0].transitions[0].condition_mode);
}

test "Steady-state Animator evaluation performs zero AnimationService allocations" {
    const CountingAllocator = struct {
        child: std.mem.Allocator,
        alloc_count: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.alloc_count += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    // Swap AnimationService's allocator with a CountingAllocator before registering clips/controllers.
    const svc = app.resources.get(animation.AnimationService).?;
    var counting = CountingAllocator{ .child = std.testing.allocator };
    svc.allocator = counting.allocator();

    const tid = animation.targetIdFromName("Spine");
    const cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 5, 0, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "walk", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "zero_alloc", .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    // Warmup tick allocates PoseBuffers and SkeletonBinding once.
    try app.tick(0.016);
    counting.alloc_count = 0;

    // 10 steady-state ticks must perform 0 allocations in AnimationService!
    for (0..10) |_| {
        try app.tick(0.016);
    }
    try std.testing.expectEqual(@as(usize, 0), counting.alloc_count);
}

test "P0-01 & P0-02: Async .animctrl loading via AssetService.requestLoad and unload releases controller & clips" {
    const assets_pkg = animation.assets_pkg;

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.resources.insert(assets_pkg.AssetService, assets_pkg.AssetService.init(std.testing.allocator));
    errdefer _ = app.resources.remove(assets_pkg.AssetService);
    const asset_svc = app.resources.get(assets_pkg.AssetService).?;

    var mem_src = assets_pkg.MemoryAssetSource.init(std.testing.allocator);
    defer mem_src.deinit();
    const json_src =
        \\{
        \\  "name": "async_hero",
        \\  "version": 1,
        \\  "parameters": [
        \\    { "id": 1, "name": "speed", "type": "float", "default": 0.0 }
        \\  ],
        \\  "state_machines": [
        \\    {
        \\      "initial_state_id": 1,
        \\      "states": [
        \\        { "id": 1, "name": "idle", "clip_id": 1 }
        \\      ]
        \\    }
        \\  ]
        \\}
    ;
    try mem_src.put("async_hero.animctrl", json_src);
    try asset_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 9999));

    try app.registerModule(animation.module());
    try app.initialize();

    const anim_svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Root");
    const cid = try anim_svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));

    var pool = try engine.TaskPool.init(std.testing.allocator, std.testing.io, .{});
    defer pool.deinit();

    var req = try asset_svc.requestLoad(&pool, "memory://async_hero.animctrl");
    defer req.deinit();
    try std.testing.expect(try pool.runOne());
    const handle = (try req.complete()).?;

    const loaded = asset_svc.getTyped(animation.LoadedControllerAsset, handle) orelse return error.TestUnexpectedResult;
    try std.testing.expect(loaded.registered);
    const ctrl_id = loaded.controller_id;
    try std.testing.expect(anim_svc.getController(ctrl_id) != null);

    // Clip ref_count is 2 (caller + controller); releasing caller leaves controller's ref alive.
    try std.testing.expect(!anim_svc.releaseClip(cid));
    try std.testing.expect(anim_svc.getClip(cid) != null);

    // Unloading the .animctrl asset + collecting garbage releases the controller and its retained clip.
    try std.testing.expect(try asset_svc.unload(handle));
    asset_svc.collectGarbage();
    try std.testing.expect(anim_svc.getController(ctrl_id) == null);
    try std.testing.expect(anim_svc.getClip(cid) == null);
}

test "P1-01: 120 spawn/despawn streaming cycles leave scratch_gather and animator_runtimes empty" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Root");
    const cid = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "idle", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "stream_ctrl", .state_machines = &sms });

    // Also spawn an AnimationTarget pointing to a non-Animator entity (e.g. plain AnimationPlayer).
    const plain_player = try app.world.spawn();
    try app.world.set(plain_player, animation.AnimationPlayer, .{});
    const plain_bone = try app.world.spawn();
    try app.world.set(plain_bone, scene.incremental.LocalTransform3D, .{});
    try app.world.set(plain_bone, animation.AnimationTarget, .{ .id = tid, .player = plain_player });

    for (0..120) |_| {
        const rig = try app.world.spawn();
        const bone = try app.world.spawn();
        try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
        try app.world.set(bone, scene.incremental.LocalTransform3D, .{});
        try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

        try app.tick(0.016);
        try std.testing.expectEqual(@as(usize, 1), svc.animator_runtimes.count());
        try std.testing.expectEqual(@as(usize, 1), svc.scratch_gather.count());

        try std.testing.expect(try app.world.despawn(bone));
        try std.testing.expect(try app.world.despawn(rig));
        try app.tick(0.016);
        try std.testing.expectEqual(@as(usize, 0), svc.animator_runtimes.count());
        try std.testing.expectEqual(@as(usize, 0), svc.scratch_gather.count());
    }
}

test "P1-02: OOM during registerController leaves zero leaked clip ref_counts" {
    const tid = animation.targetIdFromName("Root");
    var base_svc = animation.AnimationService.init(std.testing.allocator);
    defer base_svc.deinit();
    const c1 = try base_svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    const c2 = try base_svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 2, 0, 0 }));

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } },
    };
    const bs_samples = [_]animation.Sample1D{
        .{ .position = 0.0, .clip_id = c1 },
        .{ .position = 1.0, .clip_id = c2 },
    };
    const bs1 = [_]animation.BlendSpace1D{
        .{ .id = 1, .name = "bs", .param_x_id = 1, .samples = &bs_samples },
    };
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .clip = c1 } },
        .{ .id = 2, .name = "move", .kind = .{ .blend_space_1d = 1 } },
    };
    const sms = [_]animation.AnimationStateMachine{
        .{ .states = &states, .initial_state_id = 1 },
    };
    const ctrl = animation.AnimationControllerAsset{
        .name = "oom_ctrl",
        .parameters = &params,
        .state_machines = &sms,
        .blend_spaces_1d = &bs1,
    };

    // Missing clip reference is rejected immediately.
    const bad_states = [_]animation.AnimationState{.{ .id = 1, .name = "bad", .kind = .{ .clip = 99999 } }};
    const bad_sms = [_]animation.AnimationStateMachine{.{ .states = &bad_states, .initial_state_id = 1 }};
    try std.testing.expectError(error.InvalidClipReference, base_svc.registerController(.{
        .name = "missing_clip_ctrl",
        .state_machines = &bad_sms,
    }));

    // Induce OOM at every allocation index up to success.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        base_svc.allocator = failing.allocator();
        if (base_svc.registerController(ctrl)) |ctrl_id| {
            base_svc.allocator = std.testing.allocator;
            try std.testing.expect(base_svc.releaseController(ctrl_id));
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            base_svc.allocator = std.testing.allocator;
            try std.testing.expectEqual(@as(u32, 1), base_svc.clips.getPtr(c1).?.ref_count);
            try std.testing.expectEqual(@as(u32, 1), base_svc.clips.getPtr(c2).?.ref_count);
        }
    }
}

test "P1-03 & P1-04: Transition boundary events and reverse playback (speed < 0) events" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Foot");

    const c_out = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    try svc.addClipEvent(c_out, .{ .time_s = 0.24, .name = "boundary_ev" });
    try svc.addClipEvent(c_out, .{ .time_s = 0.45, .name = "final_fade_ev" });

    const c_rev = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid, 1.0, .{ 0, 0, 0 }, .{ 1, 0, 0 }));
    try svc.addClipEvent(c_rev, .{ .time_s = 0.75, .name = "rev_ev" });

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "go", .default_value = .{ .bool_ = false } },
    };
    const cond = [_]animation.TransitionCondition{.{ .param_id = 1, .op = .is_true }};
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "s_out", .kind = .{ .clip = c_out } },
        .{ .id = 2, .name = "s_rev", .kind = .{ .clip = c_rev }, .looping = true, .speed = -1.0 },
    };
    // Transition triggers at exit_time = 0.25 with crossfade duration = 0.25 (finishes at outgoing 0.50).
    const trans = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .exit_time = 0.25, .duration_s = 0.25, .mode = .crossfade, .conditions = &cond },
    };
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &trans, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "ev_boundary_ctrl", .parameters = &params, .state_machines = &sms });

    const EventLog = struct {
        boundary_hits: usize = 0,
        final_fade_hits: usize = 0,
        rev_hits: usize = 0,

        fn onBoundary(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.boundary_hits += 1;
        }
        fn onFinalFade(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.final_fade_hits += 1;
        }
        fn onRev(ctx: ?*anyopaque, _: engine.events.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.rev_hits += 1;
        }
    };
    var log = EventLog{};
    _ = try app.events.subscribe(9901, "boundary_ev", EventLog.onBoundary, &log);
    _ = try app.events.subscribe(9902, "final_fade_ev", EventLog.onFinalFade, &log);
    _ = try app.events.subscribe(9903, "rev_ev", EventLog.onRev, &log);

    const rig = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });

    try app.tick(0.20); // state 1 at 0.20
    _ = app.world.get(rig, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.05); // state 1 steps 0.20 -> 0.25, crosses 0.24s AND triggers transition!
    try std.testing.expectEqual(@as(usize, 1), log.boundary_hits);

    // Crossfade runs 0.25s in 2 steps: 0.25->0.40, then 0.40->0.50 (finishes in this tick, crossing 0.45!).
    try app.tick(0.15);
    try app.tick(0.10);
    try std.testing.expectEqual(@as(usize, 1), log.final_fade_hits);

    // State 2 has speed = -1.0 (looping): 0.0 -> -0.35 wraps to 0.65, crossing 0.75 in reverse!
    try app.tick(0.15);
    try std.testing.expectEqual(@as(usize, 1), log.rev_hits);
}

test "P1-05: Parameter names > 32 bytes and duplicate parameter names are rejected" {
    const long_name = "this_parameter_name_is_longer_than_32_bytes";
    try std.testing.expect(long_name.len > animation.ParameterSet.MAX_NAME_LEN);

    var set = animation.ParameterSet{};
    try std.testing.expectError(error.ParameterNameTooLong, set.register(.{
        .id = 1,
        .name = long_name,
        .default_value = .{ .float = 0.0 },
    }));

    try set.register(.{ .id = 1, .name = "speed", .default_value = .{ .float = 0.0 } });
    try std.testing.expectError(error.DuplicateParameterName, set.register(.{
        .id = 2,
        .name = "speed",
        .default_value = .{ .float = 1.0 },
    }));

    const bad_long_params = [_]animation.ParameterDef{
        .{ .id = 1, .name = long_name, .default_value = .{ .bool_ = false } },
    };
    const bad_long_ctrl = animation.AnimationControllerAsset{
        .name = "long_param_ctrl",
        .parameters = &bad_long_params,
    };
    try std.testing.expectError(error.ParameterNameTooLong, bad_long_ctrl.validate());

    const dup_name_params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "dup", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "dup", .default_value = .{ .bool_ = true } },
    };
    const dup_name_ctrl = animation.AnimationControllerAsset{
        .name = "dup_param_ctrl",
        .parameters = &dup_name_params,
    };
    try std.testing.expectError(error.DuplicateParameterName, dup_name_ctrl.validate());
}

test "P1-08 & P2-01: Arbitrary bone spawn order (Child before Parent) computes exact GlobalTransform3D and BoneAttachment" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const parent_tid = animation.targetIdFromName("ParentBone");
    const child_tid = animation.targetIdFromName("ChildBone");

    var clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "hier");
    try clip.addVec3Track(parent_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 10, 0, 0 }, .{ 10, 0, 0 } }, .linear);
    try clip.addVec3Track(child_tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 5, 0 }, .{ 0, 5, 0 } }, .linear);
    const cid = try svc.registerClip(clip);

    const states = [_]animation.AnimationState{.{ .id = 1, .name = "pose", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "hier_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });

    // Spawn Child BEFORE Parent!
    const child = try app.world.spawn();
    const parent = try app.world.spawn();
    const sword = try app.world.spawn();

    try scene.graph.reparent(&app.world, child, parent, .{});
    try app.world.set(child, scene.incremental.LocalTransform3D, .{});
    try app.world.set(child, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(child, animation.AnimationTarget, .{ .id = child_tid, .player = rig });

    try app.world.set(parent, scene.incremental.LocalTransform3D, .{});
    try app.world.set(parent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(parent, animation.AnimationTarget, .{ .id = parent_tid, .player = rig });

    try app.world.set(sword, scene.incremental.LocalTransform3D, .{});
    try app.world.set(sword, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(sword, animation.BoneAttachment, .{
        .skeleton_entity = rig,
        .bone_entity = child,
        .offset_pos = .{ 0, 0, 2 },
    });

    try app.tick(0.016);
    const child_gxf = app.world.getConst(child, scene.incremental.GlobalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), child_gxf.m[12], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), child_gxf.m[13], 1e-4);

    const sword_gxf = app.world.getConst(sword, scene.incremental.GlobalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), sword_gxf.m[12], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), sword_gxf.m[13], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), sword_gxf.m[14], 1e-4);
}

test "P1-06 & P1-07: Bone topology change mid-transition invalidates interrupted pose and captures new entity rest pose" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid_a = animation.targetIdFromName("BoneA");
    const tid_b = animation.targetIdFromName("BoneB");

    const c1 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid_a, 1.0, .{ 0, 0, 0 }, .{ 0, 0, 0 }));
    const c2 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid_a, 1.0, .{ 10, 0, 0 }, .{ 10, 0, 0 }));
    const c3 = try svc.registerClip(try makeTranslationClip(std.testing.allocator, tid_a, 1.0, .{ 20, 0, 0 }, .{ 20, 0, 0 }));

    const params = [_]animation.ParameterDef{
        .{ .id = 1, .name = "go2", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "hurt", .default_value = .{ .trigger = false } },
    };
    const cond2 = [_]animation.TransitionCondition{.{ .param_id = 1, .op = .is_true }};
    const cond3 = [_]animation.TransitionCondition{.{ .param_id = 2, .op = .triggered }};
    const states = [_]animation.AnimationState{
        .{ .id = 1, .name = "s1", .kind = .{ .clip = c1 } },
        .{ .id = 2, .name = "s2", .kind = .{ .clip = c2 } },
        .{ .id = 3, .name = "s3", .kind = .{ .clip = c3 } },
    };
    const transitions = [_]animation.StateTransition{
        .{ .from_state = 1, .to_state = 2, .duration_s = 1.0, .conditions = &cond2 },
        .{ .any_state = true, .to_state = 3, .priority = 5, .duration_s = 1.0, .conditions = &cond3 },
    };
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &transitions, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "topo_ctrl", .parameters = &params, .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone_a = try app.world.spawn();
    const bone_b = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone_a, scene.incremental.LocalTransform3D, .{});
    try app.world.set(bone_a, animation.AnimationTarget, .{ .id = tid_a, .player = rig });
    try app.world.set(bone_b, scene.incremental.LocalTransform3D, .{ .translation = .{ 1, 2, 3 } });
    try app.world.set(bone_b, animation.AnimationTarget, .{ .id = tid_b, .player = rig });

    try app.tick(0.016);
    _ = app.world.get(rig, animation.Animator).?.params.setBool(1, true);
    try app.tick(0.0);
    try app.tick(0.4);
    _ = app.world.get(rig, animation.Animator).?.params.setTrigger(2);
    try app.tick(0.0);
    try std.testing.expect(svc.hasInterruptedPose(rig, 0));

    // Replace bone_b with a new entity reusing tid_b with a different rest pose (7, 8, 9) mid-transition!
    try std.testing.expect(try app.world.despawn(bone_b));
    const bone_b2 = try app.world.spawn();
    try app.world.set(bone_b2, scene.incremental.LocalTransform3D, .{ .translation = .{ 7, 8, 9 } });
    try app.world.set(bone_b2, animation.AnimationTarget, .{ .id = tid_b, .player = rig });

    try app.tick(0.016);
    // Topology change must invalidate interrupted_poses so bone_count mismatch cannot happen.
    try std.testing.expect(!svc.hasInterruptedPose(rig, 0));
    // New entity bone_b2 must keep its own rest pose (7, 8, 9), not old bone_b's (1, 2, 3)!
    const b2_lxf = app.world.getConst(bone_b2, scene.incremental.LocalTransform3D).?;
    try std.testing.expectApproxEqAbs(@as(f32, 7.0), b2_lxf.translation[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 8.0), b2_lxf.translation[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 9.0), b2_lxf.translation[2], 1e-4);

    // Removing all targets must also cleanly rebuild SkeletonBinding to 0 bones.
    try std.testing.expect(try app.world.despawn(bone_a));
    try std.testing.expect(try app.world.despawn(bone_b2));
    try app.tick(0.016);
    const rt = svc.getAnimatorRuntime(rig).?;
    try std.testing.expectEqual(@as(usize, 0), rt.binding.entities.items.len);
}
