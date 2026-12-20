//! Graph layer node tests (A08 wrappers of `layers.composeBone`): override and additive layers.
//!
//! Covers evaluation against hand-computed values and against the public pose functions bit for bit, the weight
//! rules shared with the Animator layer path (clamp, non-finite gives 0, weight 0 gives the base), compile errors
//! for missing, mistyped and undeclared pins and parameters, reads from an Animator-style pose source, and canonical
//! format round trips with literal text and rejection of pin declarations that do not match the descriptor.

const std = @import("std");
const animation = @import("animation");

const testing = std.testing;
const builtins = animation.graph_builtins;
const format = animation.graph_format;
const graph = animation.graph;
const BonePose = animation.BonePose;
const GraphBuilder = animation.GraphBuilder;
const AnimationGraphAsset = animation.AnimationGraphAsset;
const CompileError = animation.graph_compiler.CompileError;

/// Pose with translation `(x, 0, 0)`, identity rotation and unit scale. Every value is exact in f32.
fn posed(x: f32) BonePose {
    return .{ .translation = .{ x, 0, 0 } };
}

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

/// Checks that `actual` has the same bit pattern as `expected`, field by field, so `-0` and NaN payloads count.
fn expectSameBits(expected: BonePose, actual: BonePose) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

fn addPoseConst(b: *GraphBuilder, name: []const u8, pose: BonePose) !void {
    try b.addNode(name, builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = pose } }});
}

fn addScalarConst(b: *GraphBuilder, name: []const u8, value: f32) !void {
    try b.addNode(name, builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = value } }});
}

/// Base (x = 3) and layer (x = 8) poses feeding an override layer, then the result node. A `weight` adds a constant
/// weight pin; `null` leaves the pin unconnected so `default_weight` applies.
fn buildOverride(b: *GraphBuilder, weight: ?f32, default_weight: f32) !void {
    try addPoseConst(b, "base", posed(3));
    try addPoseConst(b, "layer", posed(8));
    if (weight) |w| try addScalarConst(b, "weight", w);
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = default_weight } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "over", "base");
    try b.connect("layer", "out", "over", "layer");
    if (weight != null) try b.connect("weight", "out", "over", "weight");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
}

/// Base (x = 1), layer (x = 5) and reference (x = `reference_x`) poses feeding an additive layer, then the result node.
/// A `weight` adds a constant weight pin; `null` leaves the pin unconnected so `default_weight` (1) applies.
fn buildAdditive(b: *GraphBuilder, reference_x: f32, weight: ?f32) !void {
    try addPoseConst(b, "base", posed(1));
    try addPoseConst(b, "layer", posed(5));
    try addPoseConst(b, "reference", posed(reference_x));
    if (weight) |w| try addScalarConst(b, "weight", w);
    try b.addNode("add", builtins.LAYER_ADDITIVE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("layer", "out", "add", "layer");
    try b.connect("reference", "out", "add", "reference");
    if (weight != null) try b.connect("weight", "out", "add", "weight");
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
}

/// Compiles `asset` against the builtins and evaluates it once at graph time zero. `source` is the Animator-style
/// pose passed to the evaluation, or `null`.
fn evaluateWith(asset: *const AnimationGraphAsset, source: ?*const animation.PoseBuffer) !BonePose {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);
    const value = try eval.evaluateWithPose(&plan, &.{}, source, 1.0 / 60.0, 0.0);
    switch (value) {
        .pose => |p| return p,
        else => return error.TestUnexpectedResult,
    }
}

/// Compiles `asset` and expects `expected`, naming the node and the pin or parameter that the compiler reports.
fn expectCompileFails(asset: *const AnimationGraphAsset, expected: CompileError, node: []const u8, pin: []const u8, param: []const u8) !void {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var diag: graph.Diagnostics = .{};
    try testing.expectError(expected, animation.compileGraph(testing.allocator, &registry, asset, &diag));
    try testing.expectEqualStrings(node, diag.node);
    try testing.expectEqualStrings(pin, diag.pin);
    try testing.expectEqualStrings(param, diag.param);
}

test "composeBone sanitizes the weight the same way for both modes and matches the public pose functions" {
    const base = posed(3);
    const layer_pose = posed(8);
    const reference = posed(2);
    for ([_]f32{ std.math.nan(f32), -1.0, std.math.inf(f32) }) |bad| {
        try expectSameBits(base, animation.layers.composeBone(.override, base, layer_pose, reference, bad));
        try expectSameBits(base, animation.layers.composeBone(.additive, base, layer_pose, reference, bad));
    }
    try expectSameBits(
        animation.layers.composeBone(.override, base, layer_pose, reference, 1),
        animation.layers.composeBone(.override, base, layer_pose, reference, 7),
    );
    try expectSameBits(
        animation.blendPose(base, layer_pose, 0.3),
        animation.layers.composeBone(.override, base, layer_pose, reference, 0.3),
    );
    try expectSameBits(
        animation.addPose(base, layer_pose, reference, 0.3),
        animation.layers.composeBone(.additive, base, layer_pose, reference, 0.3),
    );
}

test "override layer at weight 0 returns the base pose bit for bit" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildOverride(&b, 0, 1);
    var asset = b.finish();
    defer asset.deinit();
    try expectSameBits(posed(3), try evaluateWith(&asset, null));
}

test "override layer blends by the weight pin and gives the bits of blendPose" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildOverride(&b, 0.25, 1);
    var asset = b.finish();
    defer asset.deinit();
    const actual = try evaluateWith(&asset, null);
    // Hand computation: 3 + (8 - 3) * 0.25 = 4.25.
    try testing.expectEqual(@as(f32, 4.25), actual.translation[0]);
    try expectSameBits(animation.blendPose(posed(3), posed(8), 0.25), actual);
}

test "override layer at weight 1 gives the layer pose" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildOverride(&b, 1, 0);
    var asset = b.finish();
    defer asset.deinit();
    const actual = try evaluateWith(&asset, null);
    try testing.expectEqual(@as(f32, 8), actual.translation[0]);
    try expectSameBits(animation.blendPose(posed(3), posed(8), 1), actual);
}

test "override layer uses default_weight when its weight pin is unconnected" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildOverride(&b, null, 0.5);
    var asset = b.finish();
    defer asset.deinit();
    const actual = try evaluateWith(&asset, null);
    // Hand computation: 3 + (8 - 3) * 0.5 = 5.5.
    try testing.expectEqual(@as(f32, 5.5), actual.translation[0]);
    try expectSameBits(animation.blendPose(posed(3), posed(8), 0.5), actual);
}

test "override layer clamps weights above 1 and treats NaN and infinite weights as 0" {
    const weights = [_]f32{ 2.0, std.math.nan(f32), std.math.inf(f32) };
    for (weights, 0..) |w, i| {
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildOverride(&b, w, 1);
        var asset = b.finish();
        defer asset.deinit();
        const expected = if (i == 0) animation.blendPose(posed(3), posed(8), 1) else posed(3);
        try expectSameBits(expected, try evaluateWith(&asset, null));
    }
}

test "additive layer adds the offset of the layer from its reference pose" {
    // Hand computation with reference x = 2: 1 + (5 - 2) * 1 = 4. With reference x = 0 the offset is 5, so 6.
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditive(&b, 2, 1);
    var asset = b.finish();
    defer asset.deinit();
    const actual = try evaluateWith(&asset, null);
    try testing.expectEqual(@as(f32, 4), actual.translation[0]);
    try expectSameBits(animation.addPose(posed(1), posed(5), posed(2), 1), actual);

    var b2 = GraphBuilder.init(testing.allocator);
    defer b2.deinit();
    try buildAdditive(&b2, 0, 1);
    var asset2 = b2.finish();
    defer asset2.deinit();
    const moved = try evaluateWith(&asset2, null);
    try testing.expectEqual(@as(f32, 6), moved.translation[0]);
    try expectSameBits(animation.addPose(posed(1), posed(5), posed(0), 1), moved);
}

test "additive layer at weight 0.5 scales the offset, and weight 0 returns the base bit for bit" {
    var half = GraphBuilder.init(testing.allocator);
    defer half.deinit();
    try buildAdditive(&half, 2, 0.5);
    var half_asset = half.finish();
    defer half_asset.deinit();
    const scaled = try evaluateWith(&half_asset, null);
    // Hand computation: 1 + (5 - 2) * 0.5 = 2.5.
    try testing.expectEqual(@as(f32, 2.5), scaled.translation[0]);
    try expectSameBits(animation.addPose(posed(1), posed(5), posed(2), 0.5), scaled);

    var none = GraphBuilder.init(testing.allocator);
    defer none.deinit();
    try buildAdditive(&none, 2, 0);
    var none_asset = none.finish();
    defer none_asset.deinit();
    try expectSameBits(posed(1), try evaluateWith(&none_asset, null));
}

test "override layer over an Animator bone reads the source pose through the evaluator" {
    const spine = animation.targetIdFromName("Spine");
    var source = try animation.PoseBuffer.init(testing.allocator, 1);
    defer source.deinit();
    source.setTargetId(0, spine);
    source.setPose(0, posed(3));

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("spine", builtins.ANIMATOR_POSE_ID, &.{.{ .name = "target", .value = .{ .target = spine } }});
    try addPoseConst(&b, "layer", posed(8));
    try addScalarConst(&b, "weight", 0.25);
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("spine", "out", "over", "base");
    try b.connect("layer", "out", "over", "layer");
    try b.connect("weight", "out", "over", "weight");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    try expectSameBits(animation.blendPose(posed(3), posed(8), 0.25), try evaluateWith(&asset, &source));
}

test "graph-authored skeleton target mask blends only its selected bone and round-trips" {
    const spine = animation.targetIdFromName("Spine");
    const leg = animation.targetIdFromName("Leg");
    const foot = animation.targetIdFromName("Foot");
    var source = try animation.PoseBuffer.init(testing.allocator, 3);
    defer source.deinit();
    source.setTargetId(0, spine);
    source.setTargetId(1, leg);
    source.setTargetId(2, foot);
    source.setPose(0, posed(3));
    source.setPose(1, posed(4));
    source.setPose(2, posed(6));

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("layer_base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try addPoseConst(&b, "spine_layer", posed(8));
    try b.addNode("layer_pose", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = spine } }});
    try addPoseConst(&b, "leg_layer", posed(9));
    try b.addNode("layer_pose_b", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = leg } }});
    try b.addNode("mask", builtins.SKELETON_MASK_OVERRIDE_ID, &.{.{ .name = "target", .value = .{ .target = spine } }});
    try b.addNode("mask_b", builtins.SKELETON_MASK_OVERRIDE_ID, &.{.{ .name = "target", .value = .{ .target = leg } }});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("layer_base", "out", "layer_pose", "base");
    try b.connect("spine_layer", "out", "layer_pose", "pose");
    try b.connect("layer_pose", "out", "layer_pose_b", "base");
    try b.connect("leg_layer", "out", "layer_pose_b", "pose");
    try b.connect("base", "out", "mask", "base");
    try b.connect("layer_pose_b", "out", "mask", "layer");
    try b.connect("mask", "out", "mask_b", "base");
    try b.connect("layer_pose_b", "out", "mask_b", "layer");
    try b.connect("mask_b", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var registry = try builtinRegistry();
    defer registry.deinit();
    const encoded = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(encoded);
    var restored = try format.read(testing.allocator, &registry, encoded, null);
    defer restored.deinit();

    var plan = try animation.compileGraph(testing.allocator, &registry, &restored, null);
    defer plan.deinit();
    var evaluator = animation.GraphEvaluator.init(testing.allocator);
    defer evaluator.deinit();
    try evaluator.prepare(&plan);
    const value = try evaluator.evaluateWithPose(&plan, &.{}, &source, 1.0 / 60.0, 1.0 / 60.0);
    const poses = switch (value) {
        .skeleton_pose => |skeleton| skeleton,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(f32, 8), poses[0].translation[0]);
    try testing.expectEqual(@as(f32, 9), poses[1].translation[0]);
    try testing.expectEqual(@as(f32, 6), poses[2].translation[0]);
}

test "override layer rejects an unconnected layer pin and names it" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(3));
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "over", "base");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    try expectCompileFails(&asset, error.MissingRequiredInput, "over", "layer", "");
}

test "additive layer without a reference pose is rejected and the reference pin is named" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(1));
    try addPoseConst(&b, "layer", posed(5));
    try b.addNode("add", builtins.LAYER_ADDITIVE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("layer", "out", "add", "layer");
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    try expectCompileFails(&asset, error.MissingRequiredInput, "add", "reference", "");
}

test "a scalar wired into a layer pose pin is a pin type mismatch" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(3));
    try addScalarConst(&b, "scalar", 1);
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "over", "base");
    try b.connect("scalar", "out", "over", "layer");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    try expectCompileFails(&asset, error.PinTypeMismatch, "over", "layer", "");
}

test "override layer has no reference pin, and an undeclared layer parameter is rejected by name" {
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(3));
    try addPoseConst(&b, "layer", posed(8));
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "over", "base");
    try b.connect("layer", "out", "over", "reference");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    try expectCompileFails(&asset, error.UnknownPin, "over", "reference", "");

    var c = GraphBuilder.init(testing.allocator);
    defer c.deinit();
    try addPoseConst(&c, "base", posed(3));
    try addPoseConst(&c, "layer", posed(8));
    try c.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{.{ .name = "mask", .value = .{ .scalar = 1 } }});
    try c.addNode("result", builtins.OUTPUT_ID, &.{});
    try c.connect("base", "out", "over", "base");
    try c.connect("layer", "out", "over", "layer");
    try c.connect("over", "out", "result", "in");
    try c.setOutput("result");
    var asset_c = c.finish();
    defer asset_c.deinit();
    try expectCompileFails(&asset_c, error.UnknownParam, "over", "", "mask");
}

/// Canonical text of the override graph built by `buildOverride(_, 0.5, 1)`: base (x = 3), layer (x = 8) and a
/// constant weight 0.5 on the weight pin. `default_weight` is not overridden, so no param line is written.
const override_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node base builtin.constant_pose
    \\pin out out pose
    \\param value pose 40400000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node layer builtin.constant_pose
    \\pin out out pose
    \\param value pose 41000000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node weight builtin.constant_scalar
    \\pin out out scalar
    \\param value scalar 3f000000
    \\node over builtin.layer_override
    \\pin in base pose
    \\pin in layer pose
    \\pin in weight scalar
    \\pin out out pose
    \\node result builtin.output
    \\pin in in pose
    \\edge base out over base
    \\edge layer out over layer
    \\edge weight out over weight
    \\edge over out result in
    \\output result
    \\end
    \\
;

/// Canonical text of the additive graph: base (x = 1), layer (x = 5), reference (x = 2), and a `default_weight`
/// override of 0.5 on the additive node, which therefore has a param line after its pins.
const additive_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node base builtin.constant_pose
    \\pin out out pose
    \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node layer builtin.constant_pose
    \\pin out out pose
    \\param value pose 40a00000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node reference builtin.constant_pose
    \\pin out out pose
    \\param value pose 40000000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node add builtin.layer_additive
    \\pin in base pose
    \\pin in layer pose
    \\pin in reference pose
    \\pin in weight scalar
    \\pin out out pose
    \\param default_weight scalar 3f000000
    \\node result builtin.output
    \\pin in in pose
    \\edge base out add base
    \\edge layer out add layer
    \\edge reference out add reference
    \\edge add out result in
    \\output result
    \\end
    \\
;

/// Checks that `asset` writes exactly `text`, that `text` reads back and writes the same bytes, and that the restored
/// graph compiles to the plan fingerprint of `asset`.
fn expectCanonical(registry: *const animation.NodeRegistry, asset: *const AnimationGraphAsset, text: []const u8) !void {
    const written = try format.write(testing.allocator, registry, asset);
    defer testing.allocator.free(written);
    try testing.expectEqualStrings(text, written);

    var restored = try format.read(testing.allocator, registry, text, null);
    defer restored.deinit();
    const rewritten = try format.write(testing.allocator, registry, &restored);
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings(text, rewritten);

    var plan_asset = try animation.compileGraph(testing.allocator, registry, asset, null);
    defer plan_asset.deinit();
    var plan_restored = try animation.compileGraph(testing.allocator, registry, &restored, null);
    defer plan_restored.deinit();
    try testing.expectEqual(plan_asset.fingerprint(), plan_restored.fingerprint());
}

test "override layer canonical text is read and written back byte for byte, with the fingerprint of the built graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(3));
    try addPoseConst(&b, "layer", posed(8));
    try addScalarConst(&b, "weight", 0.5);
    try b.addNode("over", builtins.LAYER_OVERRIDE_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "over", "base");
    try b.connect("layer", "out", "over", "layer");
    try b.connect("weight", "out", "over", "weight");
    try b.connect("over", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    try expectCanonical(&registry, &asset, override_text);
}

test "additive layer canonical text is read and written back byte for byte, with the fingerprint of the built graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addPoseConst(&b, "base", posed(1));
    try addPoseConst(&b, "layer", posed(5));
    try addPoseConst(&b, "reference", posed(2));
    try b.addNode("add", builtins.LAYER_ADDITIVE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("layer", "out", "add", "layer");
    try b.connect("reference", "out", "add", "reference");
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    try expectCanonical(&registry, &asset, additive_text);
}

test "reader rejects layer documents whose pin declarations do not match the descriptor, at the failing line" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // Additive without its reference pin: the `weight` declaration appears where `reference` is expected (line 15).
    const without_reference = try std.mem.replaceOwned(u8, testing.allocator, additive_text, "pin in reference pose\n", "");
    defer testing.allocator.free(without_reference);
    var diag: format.ReadDiagnostics = .{};
    try testing.expectError(error.DeclaredPinMismatch, format.read(testing.allocator, &registry, without_reference, &diag));
    try testing.expectEqual(@as(u32, 15), diag.line);

    // Override with a reference pin declared before its weight pin: `reference` is not a pin of the override layer (line 15).
    const with_reference = try std.mem.replaceOwned(u8, testing.allocator, override_text, "pin in weight scalar\n", "pin in reference pose\npin in weight scalar\n");
    defer testing.allocator.free(with_reference);
    var diag_override: format.ReadDiagnostics = .{};
    try testing.expectError(error.DeclaredPinMismatch, format.read(testing.allocator, &registry, with_reference, &diag_override));
    try testing.expectEqual(@as(u32, 15), diag_override.line);
}
