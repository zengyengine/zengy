//! Regression tests for animation graph, IK node, root motion and additive pose bugs found in the 0.4 audit.

const std = @import("std");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const pose = animation.pose;
const builtins = animation.graph_builtins;
const BonePose = animation.BonePose;

fn rot(q: [4]f32, v: [3]f32) [3]f32 {
    const n = pose.normalizeQuat(q);
    const p = pose.quatMul(pose.quatMul(n, .{ v[0], v[1], v[2], 0 }), pose.quatInverse(n));
    return .{ p[0], p[1], p[2] };
}

fn add3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn dist3(a: [3]f32, b: [3]f32) f32 {
    const d = [3]f32{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
    return @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]);
}

fn axisAngle(axis: [3]f32, angle: f32) [4]f32 {
    const s = @sin(angle * 0.5);
    return .{ axis[0] * s, axis[1] * s, axis[2] * s, @cos(angle * 0.5) };
}

test "addPose reproduces the additive pose when the base equals the reference pose" {
    // The additive layer is authored on top of `reference`; applying it to that same pose must give it back,
    // also when the reference and the layer rotate about different axes.
    const reference = BonePose{ .rotation = axisAngle(.{ 0, 1, 0 }, std.math.pi / 2.0) };
    const local_delta = axisAngle(.{ 1, 0, 0 }, std.math.pi / 6.0);
    const additive = BonePose{ .rotation = pose.quatMul(reference.rotation, local_delta) };
    const result = animation.addPose(reference, additive, reference, 1.0);
    for ([_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } }) |v| {
        try testing.expect(dist3(rot(result.rotation, v), rot(additive.rotation, v)) < 1e-4);
    }
}

const ROOT_ID: u64 = 11;
const MID_ID: u64 = 12;
const END_ID: u64 = 13;

/// Runs the registered `builtin.two_bone_ik` callback on a 3-bone chain and returns the end effector
/// position in the root bone's input local frame (the frame the node documents for target and pole).
fn graphIkEnd(root_pose: BonePose, mid_pose: BonePose, end_pose: BonePose, target: [3]f32, pole: [3]f32) ![3]f32 {
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    const desc = registry.get(registry.find(builtins.TWO_BONE_IK_ID).?);

    var source = try animation.PoseBuffer.init(testing.allocator, 3);
    defer source.deinit();
    source.setTargetId(0, ROOT_ID);
    source.setTargetId(1, MID_ID);
    source.setTargetId(2, END_ID);
    source.setParentIndex(0, null);
    source.setParentIndex(1, 0);
    source.setParentIndex(2, 1);
    const base = [_]BonePose{ root_pose, mid_pose, end_pose };
    for (base, 0..) |b, i| source.setPose(i, b);

    var out: [3]BonePose = undefined;
    const inputs = [_]?animation.graph.PinValue{
        .{ .skeleton_pose = &base },
        .{ .pose = .{ .translation = target } },
        .{ .pose = .{ .translation = pole } },
        null,
    };
    const params = [_]animation.graph.ParamValue{
        .{ .target = ROOT_ID },
        .{ .target = MID_ID },
        .{ .target = END_ID },
        .{ .scalar = 1 },
    };
    const ctx = animation.node_registry.NodeContext{
        .inputs = &inputs,
        .params = &params,
        .clip = null,
        .delta_s = 0,
        .time_s = 0,
        .pose_source = &source,
        .skeleton_out = &out,
    };
    _ = try desc.evaluate(&ctx);

    // Forward kinematics in the root's parent frame with the root at the origin (unit scales).
    const mid_p = rot(out[0].rotation, out[1].translation);
    const end_p = add3(mid_p, rot(pose.quatMul(out[0].rotation, out[1].rotation), out[2].translation));
    return rot(pose.quatInverse(root_pose.rotation), end_p);
}

test "graph two-bone IK reaches the target when the pole is off the chain plane" {
    const target = [3]f32{ 1.5, 0, 0 };
    const e = try graphIkEnd(.{}, .{ .translation = .{ 0, 1, 0 } }, .{ .translation = .{ 0, 1, 0 } }, target, .{ 0, 0, 1 });
    try testing.expect(dist3(e, target) < 1e-3);
}

test "graph two-bone IK reaches the target when the root bone is rotated" {
    const target = [3]f32{ 1.2, 1.0, 0 };
    const e = try graphIkEnd(
        .{ .rotation = axisAngle(.{ 0, 1, 0 }, std.math.pi / 2.0) },
        .{ .translation = .{ 0, 1, 0 } },
        .{ .translation = .{ 0, 1, 0 } },
        target,
        .{ 1, 0, 0 },
    );
    try testing.expect(dist3(e, target) < 1e-3);
}

test "event_signal rejects an out-of-range event_id set at runtime instead of panicking" {
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();

    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("trigger", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 1 } }});
    try builder.addNode("signal", builtins.EVENT_SIGNAL_ID, &.{.{ .name = "event_id", .value = .{ .scalar = 7 } }});
    try builder.addNode("pose", builtins.CONSTANT_POSE_ID, &.{});
    try builder.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder.connect("trigger", "out", "signal", "trigger");
    try builder.connect("pose", "out", "result", "in");
    try builder.setOutput("result");
    var asset = builder.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &service,
        1,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    defer _ = instance.deinit();

    // compileGraph validated event_id = 7, but setParam does not re-run the validator.
    try instance.setParam("signal", "event_id", .{ .scalar = -1 });
    try testing.expectError(error.InvalidParamValue, instance.evaluate(0.1));
}

test "root motion loop counting does not overflow on very long state times" {
    var extractor = animation.RootMotionExtractor{};
    const start = BonePose{};
    const end = BonePose{ .translation = .{ 1, 0, 0 } };
    _ = extractor.extractWithTime(0, 0, 1.0, start, start, end);
    const delta = extractor.extractWithTime(3.0e9, 3.0e9, 1.0, start, start, end);
    for (delta.translation) |c| try testing.expect(std.math.isFinite(c));
}

fn sub3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// End effector after applying the solver deltas in world space, as `ik.applyIKSystem` does:
/// the root delta rotates the whole chain about the root, then the mid delta (a world-space
/// rotation) rotates the already-moved lower segment about the mid joint.
fn worldEnd(root: [3]f32, mid: [3]f32, end: [3]f32, r: animation.TwoBoneIKResult) [3]f32 {
    const upper = rot(r.root_rotation, sub3(mid, root));
    const lower = rot(r.mid_rotation, rot(r.root_rotation, sub3(end, mid)));
    return add3(add3(root, upper), lower);
}

test "two-bone solver reaches a reachable target from a straight chain (sanity)" {
    const root = [3]f32{ 0, 0, 0 };
    const mid = [3]f32{ 0, 1, 0 };
    const end = [3]f32{ 0, 2, 0 };
    const target = [3]f32{ 1.5, 0, 0 };
    const r = animation.solveTwoBone(root, mid, end, target, .{ 0, 0, 1 });
    try testing.expect(r.reached);
    try testing.expect(dist3(worldEnd(root, mid, end, r), target) < 1e-3);
}

test "two-bone solver reaches a reachable target from an already bent chain" {
    // Upper arm along +y, forearm along +x (elbow bent 90 degrees). Target is reachable (dist 1.2 < 2).
    const root = [3]f32{ 0, 0, 0 };
    const mid = [3]f32{ 0, 1, 0 };
    const end = [3]f32{ 1, 1, 0 };
    const target = [3]f32{ 0, 1.2, 0 };
    const r = animation.solveTwoBone(root, mid, end, target, .{ 1, 0, 0 });
    try testing.expect(r.reached);
    const reached_at = worldEnd(root, mid, end, r);
    try testing.expect(dist3(reached_at, target) < 1e-3);
}

test "two-bone solver bends the mid joint toward the pole" {
    const root = [3]f32{ 0, 0, 0 };
    const mid = [3]f32{ 0, 1, 0 };
    const end = [3]f32{ 1, 1, 0 }; // bent toward +x
    const target = [3]f32{ 0, 1.5, 0 };
    for ([_][3]f32{ .{ 1, 0.5, 0 }, .{ -1, 0.5, 0 }, .{ 0, 0.5, 1 } }) |pole| {
        const r = animation.solveTwoBone(root, mid, end, target, pole);
        const new_mid = rot(r.root_rotation, mid);
        try testing.expect(dist3(worldEnd(root, mid, end, r), target) < 1e-3);
        // The mid joint lies on the pole's side of the root-target axis.
        const side = new_mid[0] * pole[0] + new_mid[2] * pole[2];
        try testing.expect(side > 0.1);
    }
}
