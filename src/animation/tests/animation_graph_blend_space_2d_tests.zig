//! Two-dimensional blend space graph node tests (`builtin.blend_space_2d`, a wrapper of `blend_space.BlendSpace2D`).
//!
//! Covers weights at exact sample points, the centre of a square and points outside the layout (not clamped),
//! degenerate layouts, absent samples, compile-time layout validation, the identity result without a contributor,
//! the canonical text round trip with pin declarations, bit-for-bit equality with the wrapped `evaluate`, and
//! allocation-free steady state.

const std = @import("std");
const animation = @import("animation");

const testing = std.testing;
const builtins = animation.graph_builtins;
const format = animation.graph_format;
const GraphBuilder = animation.GraphBuilder;
const BonePose = animation.BonePose;

const slots = builtins.BLEND_SPACE_2D_SAMPLES;
const Layout = [slots]?Sample;

/// One sample of the node under test: its position and the constant pose wired to its pin.
const Sample = struct { x: f32, y: f32, pose: BonePose };

const pose_names = [_][]const u8{ "pose0", "pose1", "pose2", "pose3" };
const ghost_names = [_][]const u8{ "ghost0", "ghost1", "ghost2", "ghost3" };
const pin_names = [_][]const u8{ "sample0", "sample1", "sample2", "sample3" };
const coord_x = [_][]const u8{ "s0_x", "s1_x", "s2_x", "s3_x" };
const coord_y = [_][]const u8{ "s0_y", "s1_y", "s2_y", "s3_y" };

/// Translation-only pose whose x component is `v`, so a blended x is the weighted mean of the sample values.
fn samplePose(v: f32) BonePose {
    return .{ .translation = .{ v, 0, 0 }, .scale = .{ v, 1, 1 } };
}

/// Unit square: samples 1, 2, 3 and 4 at (0,0), (1,0), (0,1) and (1,1).
const corner_layout: Layout = .{
    .{ .x = 0, .y = 0, .pose = samplePose(1) },
    .{ .x = 1, .y = 0, .pose = samplePose(2) },
    .{ .x = 0, .y = 1, .pose = samplePose(3) },
    .{ .x = 1, .y = 1, .pose = samplePose(4) },
};

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

fn expectSameBonePose(expected: BonePose, actual: BonePose) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

fn expectNearBonePose(expected: BonePose, actual: BonePose) !void {
    for (expected.translation, actual.translation) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
    for (expected.rotation, actual.rotation) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
    for (expected.scale, actual.scale) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
}

/// Builds the blend space graph: a constant pose per present sample on its `sample<k>` pin, the coordinates as
/// parameter overrides (absent samples get no override), and constant scalars `qx`, `qy` on the query pins.
/// With `wire_absent`, every absent sample pin is still connected to a far pose, which the node must ignore.
fn buildSpace(b: *GraphBuilder, layout: Layout, qx: f32, qy: f32, wire_absent: bool) !void {
    var params: [2 * slots]animation.graph_asset.Param = undefined;
    var count: usize = 0;
    for (layout, 0..) |maybe, k| {
        if (maybe) |s| {
            try b.addNode(pose_names[k], builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = s.pose } }});
            try b.connect(pose_names[k], "out", "space", pin_names[k]);
            params[count] = .{ .name = coord_x[k], .value = .{ .scalar = s.x } };
            params[count + 1] = .{ .name = coord_y[k], .value = .{ .scalar = s.y } };
            count += 2;
        } else if (wire_absent) {
            try b.addNode(ghost_names[k], builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = samplePose(1000) } }});
            try b.connect(ghost_names[k], "out", "space", pin_names[k]);
        }
    }
    try b.addNode("qx", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = qx } }});
    try b.addNode("qy", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = qy } }});
    try b.addNode("space", builtins.BLEND_SPACE_2D_ID, params[0..count]);
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("qx", "out", "space", "x");
    try b.connect("qy", "out", "space", "y");
    try b.connect("space", "out", "result", "in");
    try b.setOutput("result");
}

/// Compiles and evaluates the blend space graph once and returns its output pose.
fn evaluateSpace(layout: Layout, qx: f32, qy: f32, wire_absent: bool) !BonePose {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSpace(&b, layout, qx, qy, wire_absent);
    var asset = b.finish();
    defer asset.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);
    return (try eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0)).pose;
}

/// Reference result for the same layout and query: `BlendSpace2D.evaluate` over the present samples, with
/// `clip_id` equal to the compact index, then the contributing poses blended by `BlendResult2D.blendPoses`.
/// The node must return these bits.
fn referencePose(layout: Layout, x: f32, y: f32) BonePose {
    var samples: [slots]animation.Sample2D = undefined;
    var poses: [slots]BonePose = undefined;
    var present: usize = 0;
    for (layout) |maybe| {
        if (maybe) |s| {
            samples[present] = .{ .x = s.x, .y = s.y, .clip_id = @intCast(present) };
            poses[present] = s.pose;
            present += 1;
        }
    }
    const space = animation.BlendSpace2D{ .samples = samples[0..present] };
    const result = space.evaluate(x, y);
    var contributing: [slots]BonePose = undefined;
    for (0..result.count) |k| contributing[k] = poses[@intCast(result.clips[k].clip_id)];
    return result.blendPoses(contributing[0..result.count]);
}

/// Independent inverse-distance oracle for the output translation x, over the present samples. Written from the
/// formula in `BLEND_SPACE_2D_ID`, not from the library code. Only for finite queries.
fn oracleX(layout: Layout, x: f32, y: f32) f32 {
    var d2: [slots]f32 = undefined;
    var values: [slots]f32 = undefined;
    var n: usize = 0;
    for (layout) |maybe| {
        if (maybe) |s| {
            const dx = x - s.x;
            const dy = y - s.y;
            d2[n] = dx * dx + dy * dy;
            values[n] = s.pose.translation[0];
            n += 1;
        }
    }
    for (0..n) |k| {
        if (d2[k] <= 1e-8) return values[k];
    }
    var total: f32 = 0;
    var acc: f32 = 0;
    for (0..n) |k| {
        const inv = 1.0 / @max(d2[k], 1e-8);
        total += inv;
        acc += inv * values[k];
    }
    return acc / total;
}

test "BlendSpace2D returns the sample pose bit for bit at each sample position" {
    try expectSameBonePose(samplePose(1), try evaluateSpace(corner_layout, 0, 0, false));
    try expectSameBonePose(samplePose(2), try evaluateSpace(corner_layout, 1, 0, false));
    try expectSameBonePose(samplePose(3), try evaluateSpace(corner_layout, 0, 1, false));
    try expectSameBonePose(samplePose(4), try evaluateSpace(corner_layout, 1, 1, false));
}

test "BlendSpace2D at the centre of the square gives four weights of one quarter" {
    // Four equal distances (0.5) give equal inverse-distance weights, so the output is the mean of the corners.
    const centre = try evaluateSpace(corner_layout, 0.5, 0.5, false);
    try testing.expectApproxEqAbs(@as(f32, 2.5), centre.translation[0], 1e-5);
    try expectNearBonePose(referencePose(corner_layout, 0.5, 0.5), centre);
}

test "BlendSpace2D between samples matches the inverse-distance weights of the formula" {
    for ([_][2]f32{ .{ 0.25, 0 }, .{ 0.8, 0.3 }, .{ 0.4, 0.9 } }) |q| {
        const actual = try evaluateSpace(corner_layout, q[0], q[1], false);
        try testing.expectApproxEqAbs(oracleX(corner_layout, q[0], q[1]), actual.translation[0], 1e-5);
    }
}

test "BlendSpace2D outside the layout keeps the inverse-distance weights and is not clamped" {
    // The existing evaluate does not clamp the query to the layout. The node reproduces it, so a far query
    // differs from the query clamped to the edge of the square.
    const outside = try evaluateSpace(corner_layout, 2, 0.5, false);
    try testing.expectApproxEqAbs(oracleX(corner_layout, 2, 0.5), outside.translation[0], 1e-5);
    try expectNearBonePose(referencePose(corner_layout, 2, 0.5), outside);
    const clamped = try evaluateSpace(corner_layout, 1, 0.5, false);
    try testing.expect(@abs(outside.translation[0] - clamped.translation[0]) > 1e-3);
}

test "BlendSpace2D with coincident samples splits evenly, and an exact hit returns the first sample" {
    const coincident: Layout = .{
        .{ .x = 0, .y = 0, .pose = samplePose(1) },
        .{ .x = 0, .y = 0, .pose = samplePose(2) },
        .{ .x = 0, .y = 0, .pose = samplePose(3) },
        .{ .x = 0, .y = 0, .pose = samplePose(4) },
    };
    // Every distance is 0.5, so each sample has weight one quarter: the mean of 1, 2, 3 and 4.
    try testing.expectApproxEqAbs(@as(f32, 2.5), (try evaluateSpace(coincident, 0.5, 0, false)).translation[0], 1e-5);
    // An exact hit takes the first sample at that position, bit for bit.
    try expectSameBonePose(samplePose(1), try evaluateSpace(coincident, 0, 0, false));
}

test "BlendSpace2D with collinear samples keeps weights normalized and the output inside the sample span" {
    const collinear: Layout = .{
        .{ .x = 0, .y = 0, .pose = samplePose(0) },
        .{ .x = 1, .y = 0, .pose = samplePose(1) },
        .{ .x = 2, .y = 0, .pose = samplePose(2) },
        .{ .x = 3, .y = 0, .pose = samplePose(3) },
    };
    // Distances squared 2.25, 0.25, 0.25, 2.25 give weights 0.05, 0.45, 0.45, 0.05; the mean position is 1.5.
    const mid = try evaluateSpace(collinear, 1.5, 0, false);
    try testing.expectApproxEqAbs(@as(f32, 1.5), mid.translation[0], 1e-5);
    try testing.expectApproxEqAbs(oracleX(collinear, 1.5, 0), mid.translation[0], 1e-5);
    try expectSameBonePose(samplePose(1), try evaluateSpace(collinear, 1, 0, false));
}

test "absent samples are ignored, whether their pins stay unconnected or are wired to a far pose" {
    const layout: Layout = .{
        .{ .x = 0, .y = 0, .pose = samplePose(1) },
        null,
        .{ .x = 1, .y = 1, .pose = samplePose(3) },
        null,
    };
    const bare = try evaluateSpace(layout, 0.25, 0.5, false);
    const wired = try evaluateSpace(layout, 0.25, 0.5, true);
    try expectSameBonePose(bare, wired);
    try expectNearBonePose(referencePose(layout, 0.25, 0.5), bare);
    try testing.expectApproxEqAbs(oracleX(layout, 0.25, 0.5), bare.translation[0], 1e-5);
}

test "BlendSpace2D without any contributor gives the identity pose" {
    // A finite query whose squared distances overflow to infinity has no contributor (evaluate returns count 0).
    try expectSameBonePose(BonePose.identity, try evaluateSpace(corner_layout, 1e30, 0, false));
}

test "BlendSpace2D rejects a layout without samples, a half-set sample and an infinite coordinate at compile time" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const empty: Layout = .{ null, null, null, null };
    const half_set: Layout = .{ .{ .x = 0, .y = std.math.nan(f32), .pose = samplePose(1) }, null, null, null };
    const infinite: Layout = .{ null, .{ .x = std.math.inf(f32), .y = 0, .pose = samplePose(2) }, null, null };
    for ([_]Layout{ empty, half_set, infinite }) |layout| {
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildSpace(&b, layout, 0, 0, false);
        var asset = b.finish();
        defer asset.deinit();
        var diagnostics: animation.graph.Diagnostics = .{};
        try testing.expectError(error.InvalidParamValue, animation.compileGraph(testing.allocator, &registry, &asset, &diagnostics));
        try testing.expectEqualStrings("space", diagnostics.node);
    }
}

test "a present sample whose pin is left unconnected fails evaluation with MissingInput" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("qx", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode("qy", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode("space", builtins.BLEND_SPACE_2D_ID, &.{
        .{ .name = "s0_x", .value = .{ .scalar = 0 } },
        .{ .name = "s0_y", .value = .{ .scalar = 0 } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("qx", "out", "space", "x");
    try b.connect("qy", "out", "space", "y");
    try b.connect("space", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);
    try testing.expectError(error.MissingInput, eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0));
}

test "BlendSpace2D node equals the wrapped evaluate bit for bit over a grid of queries" {
    const sparse: Layout = .{
        .{ .x = -1, .y = 0.5, .pose = samplePose(5) },
        null,
        .{ .x = 0.5, .y = -1, .pose = samplePose(6) },
        .{ .x = 2, .y = 2, .pose = samplePose(7) },
    };
    const queries = [_]f32{ -2, -0.5, 0, 0.37, 1, 1.5, 2.9 };
    for ([_]Layout{ corner_layout, sparse }) |layout| {
        for (queries) |qx| {
            for (queries) |qy| {
                try expectSameBonePose(referencePose(layout, qx, qy), try evaluateSpace(layout, qx, qy, false));
            }
        }
        // A NaN query takes the non-finite branch of evaluate, which returns the first present sample.
        const nan = std.math.nan(f32);
        try expectSameBonePose(referencePose(layout, nan, 0), try evaluateSpace(layout, nan, 0, false));
        try expectSameBonePose(referencePose(layout, 0, std.math.inf(f32)), try evaluateSpace(layout, 0, std.math.inf(f32), false));
    }
}

test "BlendSpace2D canonical text round trips byte for byte, with pin declarations and the plan fingerprint" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const layout: Layout = .{
        .{ .x = 0, .y = 0, .pose = samplePose(1) },
        .{ .x = 1, .y = 0, .pose = samplePose(2) },
        null,
        .{ .x = 1, .y = 1, .pose = samplePose(4) },
    };
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSpace(&b, layout, 0.25, 0.5, false);
    var built = b.finish();
    defer built.deinit();

    const first = try format.write(testing.allocator, &registry, &built);
    defer testing.allocator.free(first);
    try testing.expect(std.mem.indexOf(u8, first, "pin in sample3 pose\n") != null);
    try testing.expect(std.mem.indexOf(u8, first, "pin in x scalar\n") != null);
    try testing.expect(std.mem.indexOf(u8, first, "pin in y scalar\n") != null);
    try testing.expect(std.mem.indexOf(u8, first, "pin out out pose\n") != null);
    // The absent sample (index 2) has no override, so its NaN default is not written.
    try testing.expect(std.mem.indexOf(u8, first, "param s2_x ") == null);
    try testing.expect(std.mem.indexOf(u8, first, "param s0_x scalar 00000000\n") != null);

    var restored = try format.read(testing.allocator, &registry, first, null);
    defer restored.deinit();
    const second = try format.write(testing.allocator, &registry, &restored);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);

    var plan_built = try animation.compileGraph(testing.allocator, &registry, &built, null);
    defer plan_built.deinit();
    var plan_restored = try animation.compileGraph(testing.allocator, &registry, &restored, null);
    defer plan_restored.deinit();
    try testing.expectEqual(plan_built.fingerprint(), plan_restored.fingerprint());
}

test "BlendSpace2D pin declarations are checked on read: a changed pin type is DeclaredPinTypeMismatch" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSpace(&b, corner_layout, 0, 0, false);
    var asset = b.finish();
    defer asset.deinit();
    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);

    const bad = try std.mem.replaceOwned(u8, testing.allocator, bytes, "pin in x scalar\n", "pin in x pose\n");
    defer testing.allocator.free(bad);
    try testing.expect(!std.mem.eql(u8, bad, bytes));
    try testing.expectError(error.DeclaredPinTypeMismatch, format.read(testing.allocator, &registry, bad, null));
}

test "BlendSpace2D steady state: evaluation allocates nothing after warm-up" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSpace(&b, corner_layout, 0.25, 0.5, false);
    var asset = b.finish();
    defer asset.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var eval = animation.GraphEvaluator.init(failing.allocator());
    defer eval.deinit();
    try eval.prepare(&plan);
    // Warm-up: the first evaluation may not allocate; every later evaluation must reuse the slots.
    _ = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0);
    const allocations_after_warmup = failing.alloc_index;
    const expected = oracleX(corner_layout, 0.25, 0.5);
    for (0..1000) |frame| {
        const time_s: f64 = @as(f64, @floatFromInt(frame)) / 60.0;
        const value = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, time_s);
        try testing.expectApproxEqAbs(expected, value.pose.translation[0], 1e-5);
    }
    try testing.expectEqual(allocations_after_warmup, failing.alloc_index);
}

test "BlendResult2D.blendPoses is the sequential weighted mean and skips zero-weight contributors" {
    // Weights 0.5, 0.25, 0.25 over translations 0, 4, 8 give 0 * 0.5 + 4 * 0.25 + 8 * 0.25 = 3. The sequential
    // blend reaches it in two steps: 4 / 3 after the first two contributors, then 3.
    var result = animation.BlendResult2D{};
    result.clips[0] = .{ .clip_id = 0, .weight = 0.5 };
    result.clips[1] = .{ .clip_id = 1, .weight = 0.25 };
    result.clips[2] = .{ .clip_id = 2, .weight = 0.25 };
    result.count = 3;
    const poses = [_]BonePose{ samplePose(0), samplePose(4), samplePose(8) };
    try testing.expectApproxEqAbs(@as(f32, 3), result.blendPoses(&poses).translation[0], 1e-5);

    // A zero-weight contributor does not change the output.
    result.clips[0].weight = 0.5;
    result.clips[1].weight = 0.5;
    result.clips[2].weight = 0;
    const with_skipped = [_]BonePose{ samplePose(0), samplePose(4), samplePose(100) };
    try testing.expectApproxEqAbs(@as(f32, 2), result.blendPoses(&with_skipped).translation[0], 1e-5);

    result.count = 0;
    try expectSameBonePose(BonePose.identity, result.blendPoses(&.{}));
}
