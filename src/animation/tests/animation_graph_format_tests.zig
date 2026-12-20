//! Animation graph asset format tests (A08.4): canonical text encoding, reader validation, round trips,
//! pin declarations, byte-level robustness and allocation-failure sweeps for `graph_format.write` and
//! `graph_format.read`.
//!
//! Round trips compare bytes and plan fingerprints. Rejections check the explicit error and, for syntax
//! errors and pin mismatches, the reported line. Truncation and single-byte mutation must never panic or leak.

const std = @import("std");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;
const format = animation.graph_format;
const graph = animation.graph;
const Clip = animation.AnimationClip;
const AnimationGraphAsset = animation.AnimationGraphAsset;
const GraphBuilder = animation.GraphBuilder;

const hand_uri = "project://anim/hand.bin#Hand";

/// Canonical text of the constant graph: a constant pose (translation x = 1) feeding the output node.
const constant_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node pose builtin.constant_pose
    \\pin out out pose
    \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node result builtin.output
    \\pin in in pose
    \\edge pose out result in
    \\output result
    \\end
    \\
;

/// Canonical text of the whole-skeleton graph: the Animator skeleton pose feeding the skeleton output.
const skeleton_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node src builtin.animator_skeleton
    \\pin out out skeleton_pose
    \\node result builtin.skeleton_output
    \\pin in in skeleton_pose
    \\edge src out result in
    \\output result
    \\end
    \\
;

/// Canonical text of the blend space graph built by `buildBlendSpaceGraph(_, 0.25, 0, 2)`: pose `a` (x = 0), pose `b`
/// (x = 10), a scalar `weight` of 0.25 on pin `p`, thresholds 0 and 2. Revision 3.
const blend_space_text =
    \\zengy-animation-graph 2
    \\revision 3
    \\node pose_a builtin.constant_pose
    \\pin out out pose
    \\param value pose 00000000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node pose_b builtin.constant_pose
    \\pin out out pose
    \\param value pose 41200000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node weight builtin.constant_scalar
    \\pin out out scalar
    \\param value scalar 3e800000
    \\node space builtin.blend_space_1d
    \\pin in a pose
    \\pin in b pose
    \\pin in p scalar
    \\pin out out pose
    \\param t0 scalar 00000000
    \\param t1 scalar 40000000
    \\node result builtin.output
    \\pin in in pose
    \\edge pose_a out space a
    \\edge pose_b out space b
    \\edge weight out space p
    \\edge space out result in
    \\output result
    \\end
    \\
;

/// A complete version 1 document (no pin declarations). Version 2 readers must reject it by version.
const version_one_text =
    \\zengy-animation-graph 1
    \\revision 1
    \\node pose builtin.constant_pose
    \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node result builtin.output
    \\edge pose out result in
    \\output result
    \\end
    \\
;

fn poseAt(x: f32) animation.BonePose {
    return .{ .translation = .{ x, 0, 0 } };
}

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

/// Two constant poses and a constant weight feeding a blend with an overridden default weight. Revision 7.
fn buildBlendGraph(b: *GraphBuilder) !void {
    b.revision = 7;
    try b.addNode("pose_a", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(0) } }});
    try b.addNode("pose_b", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(10) } }});
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0.75 } }});
    try b.addNode("blend", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.25 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_a", "out", "blend", "a");
    try b.connect("pose_b", "out", "blend", "b");
    try b.connect("weight", "out", "blend", "weight");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Constant pose feeding the output node; the smallest graph with a result.
fn buildConstantGraph(b: *GraphBuilder) !void {
    try b.addNode("pose", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(1) } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "result", "in");
    try b.setOutput("result");
}

/// Clip sampler on `uri` (target "Hand") feeding the output node.
fn buildClipGraph(b: *GraphBuilder, uri: []const u8) !void {
    try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(uri) } },
        .{ .name = "target", .value = .{ .target = animation.targetIdFromName("Hand") } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("clip", "out", "result", "in");
    try b.setOutput("result");
}

/// Animator bone `Spine` (Animator source node) blended with a constant pose.
fn buildAnimatorGraph(b: *GraphBuilder) !void {
    try b.addNode("spine", builtins.ANIMATOR_POSE_ID, &.{
        .{ .name = "target", .value = .{ .target = animation.targetIdFromName("Spine") } },
    });
    try b.addNode("offset", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(3) } }});
    try b.addNode("blend", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("spine", "out", "blend", "a");
    try b.connect("offset", "out", "blend", "b");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Blend space graph (A08.2 `BLEND_SPACE_1D_ID`): poses `pose_a` (x = 0) and `pose_b` (x = 10) on pins `a` and `b`,
/// the scalar `p` fed by a constant `p` on pin `p`, and thresholds `t0` and `t1` as parameters. Revision 3.
/// The thresholds are not checked here, so the same builder also produces documents that must be rejected.
fn buildBlendSpaceGraph(b: *GraphBuilder, p: f32, t0: f32, t1: f32) !void {
    b.revision = 3;
    try b.addNode("pose_a", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(0) } }});
    try b.addNode("pose_b", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(10) } }});
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = p } }});
    try b.addNode("space", builtins.BLEND_SPACE_1D_ID, &.{
        .{ .name = "t0", .value = .{ .scalar = t0 } },
        .{ .name = "t1", .value = .{ .scalar = t1 } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_a", "out", "space", "a");
    try b.connect("pose_b", "out", "space", "b");
    try b.connect("weight", "out", "space", "p");
    try b.connect("space", "out", "result", "in");
    try b.setOutput("result");
}

/// Checks the round trip of `original`: the restored graph writes the same bytes and compiles to the same plan.
fn expectRoundTrip(registry: *const animation.NodeRegistry, original: *const AnimationGraphAsset) !void {
    const first = try format.write(testing.allocator, registry, original);
    defer testing.allocator.free(first);

    var restored = try format.read(testing.allocator, registry, first, null);
    defer restored.deinit();

    const second = try format.write(testing.allocator, registry, &restored);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);

    var plan_original = try animation.compileGraph(testing.allocator, registry, original, null);
    defer plan_original.deinit();
    var plan_restored = try animation.compileGraph(testing.allocator, registry, &restored, null);
    defer plan_restored.deinit();
    try testing.expectEqual(plan_original.fingerprint(), plan_restored.fingerprint());
}

/// Returns `base` with every occurrence of `needle` replaced by `replacement`. Fails if `needle` is absent.
/// Caller frees.
fn mutate(base: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    const bytes = try std.mem.replaceOwned(u8, testing.allocator, base, needle, replacement);
    errdefer testing.allocator.free(bytes);
    try testing.expect(!std.mem.eql(u8, bytes, base));
    return bytes;
}

/// Returns `constant_text` with every occurrence of `needle` replaced by `replacement`. Caller frees.
fn mutateConstant(needle: []const u8, replacement: []const u8) ![]u8 {
    return mutate(constant_text, needle, replacement);
}

test "graph format writes the documented canonical text" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildConstantGraph(&b);
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(constant_text, bytes);
}

test "round trip keeps bytes and plan fingerprint for a constant graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildConstantGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    try expectRoundTrip(&registry, &asset);
}

test "round trip keeps bytes and plan fingerprint for a blend graph with a scalar weight edge" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    try testing.expectEqual(@as(u64, 7), asset.revision);
    try expectRoundTrip(&registry, &asset);
}

test "round trip keeps bytes and plan fingerprint for a clip sample graph with an asset URI" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, hand_uri);
    var asset = b.finish();
    defer asset.deinit();
    try expectRoundTrip(&registry, &asset);
}

test "round trip keeps bytes and plan fingerprint for a graph with an Animator source node" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAnimatorGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    try expectRoundTrip(&registry, &asset);
}

test "round trip preserves negative zero, NaN payloads and subnormal values exactly" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const negative_zero: f32 = @bitCast(@as(u32, 0x80000000));
    const nan_payload: f32 = @bitCast(@as(u32, 0x7fc00123));
    const subnormal: f32 = @bitCast(@as(u32, 0x00000001));
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("pose", builtins.CONSTANT_POSE_ID, &.{.{
        .name = "value",
        .value = .{ .pose = .{ .translation = .{ negative_zero, nan_payload, subnormal } } },
    }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "param value pose 80000000 7fc00123 00000001 ") != null);

    var restored = try format.read(testing.allocator, &registry, bytes, null);
    defer restored.deinit();
    const pose = restored.nodes[0].params[0].value.pose;
    try testing.expectEqual(@as(u32, 0x80000000), @as(u32, @bitCast(pose.translation[0])));
    try testing.expectEqual(@as(u32, 0x7fc00123), @as(u32, @bitCast(pose.translation[1])));
    try testing.expectEqual(@as(u32, 0x00000001), @as(u32, @bitCast(pose.translation[2])));
    try expectRoundTrip(&registry, &asset);
}

test "clip URI with spaces, quotes and non-ASCII bytes is escaped and restored" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const uri = "project://anim/a b \"q\"\\\xc3\xa9.bin#Hand";
    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, uri);
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"project://anim/a\\x20b\\x20\\x22q\\x22\\x5c\\xc3\\xa9.bin#Hand\"") != null);

    var restored = try format.read(testing.allocator, &registry, bytes, null);
    defer restored.deinit();
    try testing.expectEqualStrings(uri, restored.nodes[0].params[0].value.clip.uri);
    try expectRoundTrip(&registry, &asset);
}

test "reader accepts equivalent escapes and the writer emits the canonical form" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, hand_uri);
    var asset = b.finish();
    defer asset.deinit();

    const canonical = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(canonical);
    // `\x68` is 'h': same URI, different bytes in the document.
    const escaped = try std.mem.replaceOwned(u8, testing.allocator, canonical, "hand.bin", "\\x68and.bin");
    defer testing.allocator.free(escaped);

    var restored = try format.read(testing.allocator, &registry, escaped, null);
    defer restored.deinit();
    const rewritten = try format.write(testing.allocator, &registry, &restored);
    defer testing.allocator.free(rewritten);
    try testing.expectEqualStrings(canonical, rewritten);
}

test "reader does not resolve or load the clip URI it returns" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // No asset service exists in this test, and the URI names no asset anywhere.
    const doc =
        \\zengy-animation-graph 2
        \\revision 1
        \\node clip builtin.clip_sample
        \\pin out out pose
        \\param clip clip "project://anim/not_loaded.bin#Hand"
        \\param target target 1234
        \\node result builtin.output
        \\pin in in pose
        \\edge clip out result in
        \\output result
        \\end
        \\
    ;
    var asset = try format.read(testing.allocator, &registry, doc, null);
    defer asset.deinit();
    try testing.expectEqualStrings("project://anim/not_loaded.bin#Hand", asset.nodes[0].params[0].value.clip.uri);
    try testing.expectEqual(@as(u64, 1234), asset.nodes[0].params[1].value.target);
}

test "reader rejects malformed text and reports the failing line" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const Case = struct { needle: []const u8, replacement: []const u8, line: u32 };
    const cases = [_]Case{
        .{ .needle = "zengy-animation-graph 2", .replacement = "zengy-animation-graph 2x", .line = 1 },
        .{ .needle = "revision 1\n", .replacement = "revision 1x\n", .line = 2 },
        .{ .needle = "revision 1\n", .replacement = "\n", .line = 2 },
        .{ .needle = "revision 1\n", .replacement = "", .line = 2 },
        .{ .needle = "node pose builtin", .replacement = "node  pose builtin", .line = 3 },
        .{ .needle = "node pose builtin.constant_pose\n", .replacement = "param x scalar 00000000\n", .line = 3 },
        .{ .needle = "node result builtin.output\n", .replacement = "\nnode result builtin.output\n", .line = 6 },
        .{ .needle = "3f800000 00000000 00000000", .replacement = "3F800000 00000000 00000000", .line = 5 },
        .{ .needle = "3f800000 00000000 00000000", .replacement = "3f80000 00000000 00000000", .line = 5 },
        .{ .needle = "output result\n", .replacement = "frob result\n", .line = 9 },
        .{ .needle = "output result\n", .replacement = "output result extra\n", .line = 9 },
        .{ .needle = "output result\nend\n", .replacement = "output result\nnode late builtin.output\nend\n", .line = 10 },
        .{ .needle = "end\n", .replacement = "end\nextra\n", .line = 10 },
    };
    for (cases) |case| {
        const bytes = try mutateConstant(case.needle, case.replacement);
        defer testing.allocator.free(bytes);
        var diagnostics: format.ReadDiagnostics = .{};
        try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, bytes, &diagnostics));
        try testing.expectEqual(case.line, diagnostics.line);
    }
}

test "reader rejects empty input and a document without its final newline" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, "", null));
    const no_newline = constant_text[0 .. constant_text.len - 1];
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, no_newline, null));
}

test "reader rejects an unsupported format version, including a complete version 1 document" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // The old layout is rejected by its version, before its pins or graph are read.
    try testing.expectError(error.UnsupportedSchemaVersion, format.read(testing.allocator, &registry, version_one_text, null));

    const newer = try mutateConstant("zengy-animation-graph 2", "zengy-animation-graph 3");
    defer testing.allocator.free(newer);
    try testing.expectError(error.UnsupportedSchemaVersion, format.read(testing.allocator, &registry, newer, null));

    const version_one = try mutateConstant("zengy-animation-graph 2", "zengy-animation-graph 1");
    defer testing.allocator.free(version_one);
    try testing.expectError(error.UnsupportedSchemaVersion, format.read(testing.allocator, &registry, version_one, null));
}

test "reader rejects unknown parameter kinds and invalid identifiers and URIs" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const unknown_kind = try mutateConstant("param value pose", "param value colour");
    defer testing.allocator.free(unknown_kind);
    try testing.expectError(error.UnknownParamKind, format.read(testing.allocator, &registry, unknown_kind, null));

    const quoted_name = try mutateConstant("node result builtin.output", "node \"result\" builtin.output");
    defer testing.allocator.free(quoted_name);
    try testing.expectError(error.InvalidIdentifier, format.read(testing.allocator, &registry, quoted_name, null));

    const empty_uri =
        \\zengy-animation-graph 2
        \\revision 1
        \\node clip builtin.clip_sample
        \\pin out out pose
        \\param clip clip ""
        \\param target target 1
        \\node result builtin.output
        \\pin in in pose
        \\edge clip out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.InvalidAssetUri, format.read(testing.allocator, &registry, empty_uri, null));

    const scheme_only =
        \\zengy-animation-graph 2
        \\revision 1
        \\node clip builtin.clip_sample
        \\pin out out pose
        \\param clip clip "://anim/hand.bin"
        \\param target target 1
        \\node result builtin.output
        \\pin in in pose
        \\edge clip out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.InvalidAssetUri, format.read(testing.allocator, &registry, scheme_only, null));
}

test "reader rejects clip URIs with bad escapes or raw spaces as malformed text" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const bad_escape =
        \\zengy-animation-graph 2
        \\revision 1
        \\node clip builtin.clip_sample
        \\pin out out pose
        \\param clip clip "project://anim/a\xZZ"
        \\param target target 1
        \\node result builtin.output
        \\pin in in pose
        \\edge clip out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, bad_escape, null));

    const raw_space =
        \\zengy-animation-graph 2
        \\revision 1
        \\node clip builtin.clip_sample
        \\pin out out pose
        \\param clip clip "project://anim/a b.bin"
        \\param target target 1
        \\node result builtin.output
        \\pin in in pose
        \\edge clip out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, raw_space, null));
}

test "reader rejects semantically invalid graphs through the compiler" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const unknown_type = try mutateConstant("builtin.constant_pose", "builtin.nope");
    defer testing.allocator.free(unknown_type);
    try testing.expectError(error.UnknownNodeType, format.read(testing.allocator, &registry, unknown_type, null));

    const duplicate_name = try mutateConstant("node result builtin.output", "node pose builtin.output");
    defer testing.allocator.free(duplicate_name);
    try testing.expectError(error.DuplicateNodeName, format.read(testing.allocator, &registry, duplicate_name, null));

    const missing_input = try mutateConstant("edge pose out result in\n", "");
    defer testing.allocator.free(missing_input);
    try testing.expectError(error.MissingRequiredInput, format.read(testing.allocator, &registry, missing_input, null));

    const unknown_pin = try mutateConstant("edge pose out result in", "edge pose out result nope");
    defer testing.allocator.free(unknown_pin);
    try testing.expectError(error.UnknownPin, format.read(testing.allocator, &registry, unknown_pin, null));

    const unknown_source = try mutateConstant("edge pose out", "edge ghost out");
    defer testing.allocator.free(unknown_source);
    try testing.expectError(error.UnknownNode, format.read(testing.allocator, &registry, unknown_source, null));

    const duplicate_edge = try mutateConstant("edge pose out result in\n", "edge pose out result in\nedge pose out result in\n");
    defer testing.allocator.free(duplicate_edge);
    try testing.expectError(error.DuplicateInputEdge, format.read(testing.allocator, &registry, duplicate_edge, null));

    const unknown_param = try mutateConstant("param value pose", "param nope pose");
    defer testing.allocator.free(unknown_param);
    try testing.expectError(error.UnknownParam, format.read(testing.allocator, &registry, unknown_param, null));

    const missing_output = try mutateConstant("output result", "output nothere");
    defer testing.allocator.free(missing_output);
    try testing.expectError(error.MissingOutput, format.read(testing.allocator, &registry, missing_output, null));

    const source_as_output = try mutateConstant("output result", "output pose");
    defer testing.allocator.free(source_as_output);
    try testing.expectError(error.InvalidOutputNode, format.read(testing.allocator, &registry, source_as_output, null));

    const param_kind_mismatch =
        \\zengy-animation-graph 2
        \\revision 1
        \\node pose builtin.constant_pose
        \\pin out out pose
        \\param value target 5
        \\node result builtin.output
        \\pin in in pose
        \\edge pose out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.ParamTypeMismatch, format.read(testing.allocator, &registry, param_kind_mismatch, null));

    const pin_type_mismatch =
        \\zengy-animation-graph 2
        \\revision 1
        \\node scalar builtin.constant_scalar
        \\pin out out scalar
        \\param value scalar 3f800000
        \\node blend builtin.blend
        \\pin in a pose
        \\pin in b pose
        \\pin in weight scalar
        \\pin out out pose
        \\node result builtin.output
        \\pin in in pose
        \\edge scalar out blend a
        \\edge blend out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.PinTypeMismatch, format.read(testing.allocator, &registry, pin_type_mismatch, null));

    const cycle =
        \\zengy-animation-graph 2
        \\revision 1
        \\node pose builtin.constant_pose
        \\pin out out pose
        \\node blend builtin.blend
        \\pin in a pose
        \\pin in b pose
        \\pin in weight scalar
        \\pin out out pose
        \\node result builtin.output
        \\pin in in pose
        \\edge blend out blend a
        \\edge pose out blend b
        \\edge blend out result in
        \\output result
        \\end
        \\
    ;
    try testing.expectError(error.CycleDetected, format.read(testing.allocator, &registry, cycle, null));
}

test "reader rejects a pin type that differs from the registered descriptor with DeclaredPinTypeMismatch" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // The output of the constant pose is declared as a scalar. The edge into the output would also fail, but the
    // declaration is checked first, at its own line.
    const scalar_output = try mutateConstant("pin out out pose", "pin out out scalar");
    defer testing.allocator.free(scalar_output);
    var diagnostics: format.ReadDiagnostics = .{};
    try testing.expectError(error.DeclaredPinTypeMismatch, format.read(testing.allocator, &registry, scalar_output, &diagnostics));
    try testing.expectEqual(@as(u32, 4), diagnostics.line);

    // A whole-skeleton source declared as a bone pose, and a skeleton sink declared as a bone pose.
    const bone_source = try mutate(skeleton_text, "pin out out skeleton_pose", "pin out out pose");
    defer testing.allocator.free(bone_source);
    diagnostics = .{};
    try testing.expectError(error.DeclaredPinTypeMismatch, format.read(testing.allocator, &registry, bone_source, &diagnostics));
    try testing.expectEqual(@as(u32, 4), diagnostics.line);

    const bone_sink = try mutate(skeleton_text, "pin in in skeleton_pose", "pin in in pose");
    defer testing.allocator.free(bone_sink);
    diagnostics = .{};
    try testing.expectError(error.DeclaredPinTypeMismatch, format.read(testing.allocator, &registry, bone_sink, &diagnostics));
    try testing.expectEqual(@as(u32, 6), diagnostics.line);
}

test "reader rejects pin declarations that do not match the registered descriptor, at the failing line" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    const Case = struct { needle: []const u8, replacement: []const u8, err: anyerror, line: u32 };
    const cases = [_]Case{
        // A pin with another name on the source node.
        .{ .needle = "pin out out pose", .replacement = "pin out result pose", .err = error.DeclaredPinMismatch, .line = 4 },
        // The output declared as an input.
        .{ .needle = "pin out out pose", .replacement = "pin in out pose", .err = error.DeclaredPinMismatch, .line = 4 },
        // An unknown direction word is malformed text, not a pin mismatch.
        .{ .needle = "pin out out pose", .replacement = "pin sideways out pose", .err = error.MalformedDocument, .line = 4 },
        // The output pin is missing: the node's own line is reported.
        .{ .needle = "pin out out pose\n", .replacement = "", .err = error.DeclaredPinMismatch, .line = 3 },
        // A pin the descriptor does not have.
        .{ .needle = "pin out out pose\n", .replacement = "pin out out pose\npin out extra pose\n", .err = error.DeclaredPinMismatch, .line = 5 },
        // The sink's input under another name.
        .{ .needle = "pin in in pose", .replacement = "pin in input pose", .err = error.DeclaredPinMismatch, .line = 7 },
        // A pin type word the format does not know.
        .{ .needle = "pin out out pose", .replacement = "pin out out colour", .err = error.UnknownPinType, .line = 4 },
    };
    for (cases) |case| {
        const bytes = try mutateConstant(case.needle, case.replacement);
        defer testing.allocator.free(bytes);
        var diagnostics: format.ReadDiagnostics = .{};
        try testing.expectError(case.err, format.read(testing.allocator, &registry, bytes, &diagnostics));
        try testing.expectEqual(case.line, diagnostics.line);
    }

    // A pin declared after one of its node's parameters breaks the canonical order.
    const pin_after_param =
        \\zengy-animation-graph 2
        \\revision 1
        \\node pose builtin.constant_pose
        \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
        \\pin out out pose
        \\node result builtin.output
        \\pin in in pose
        \\edge pose out result in
        \\output result
        \\end
        \\
    ;
    var diagnostics: format.ReadDiagnostics = .{};
    try testing.expectError(error.MalformedDocument, format.read(testing.allocator, &registry, pin_after_param, &diagnostics));
    try testing.expectEqual(@as(u32, 5), diagnostics.line);
}

test "pins of an unregistered node type are not checked, and the compiler reports the type" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    // The type is unknown, so its pin declarations have nothing to be checked against. Pin type words are still
    // syntax-checked, so this uses a valid word; the compiler then names the unknown type.
    const unknown_with_pins = try mutateConstant("node pose builtin.constant_pose\npin out out pose\n", "node pose builtin.nope\npin out out scalar\n");
    defer testing.allocator.free(unknown_with_pins);
    try testing.expectError(error.UnknownNodeType, format.read(testing.allocator, &registry, unknown_with_pins, null));
}

test "reader rejects graphs over the node limit before reading them all" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(testing.allocator);
    try text.appendSlice(testing.allocator, "zengy-animation-graph 2\nrevision 1\n");
    var i: usize = 0;
    while (i <= graph.MAX_NODES) : (i += 1) {
        try text.print(testing.allocator, "node n{d} builtin.output\npin in in pose\n", .{i});
    }
    try testing.expectError(error.GraphTooLarge, format.read(testing.allocator, &registry, text.items, null));
}

test "writer rejects unsupported schema versions, invalid identifiers and oversized graphs" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildConstantGraph(&b);
    var asset = b.finish();
    defer asset.deinit();

    asset.schema_version = graph.SCHEMA_VERSION + 1;
    try testing.expectError(error.UnsupportedSchemaVersion, format.write(testing.allocator, &registry, &asset));
    asset.schema_version = graph.SCHEMA_VERSION;

    var named = GraphBuilder.init(testing.allocator);
    defer named.deinit();
    try named.addNode("bad name", builtins.OUTPUT_ID, &.{});
    try named.setOutput("bad name");
    var bad_name = named.finish();
    defer bad_name.deinit();
    try testing.expectError(error.InvalidIdentifier, format.write(testing.allocator, &registry, &bad_name));

    const nodes = try testing.allocator.alloc(animation.graph_asset.Node, graph.MAX_NODES + 1);
    defer testing.allocator.free(nodes);
    @memset(nodes, .{ .name = "n", .type_id = builtins.OUTPUT_ID });
    var oversized: AnimationGraphAsset = .{
        .nodes = nodes,
        .edges = &.{},
        .output = "n",
        .arena = std.heap.ArenaAllocator.init(testing.allocator),
    };
    defer oversized.deinit();
    try testing.expectError(error.GraphTooLarge, format.write(testing.allocator, &registry, &oversized));
}

test "writer emits no pin lines for a node type the registry does not know" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("pose", "builtin.not_registered", &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "node pose builtin.not_registered\nnode result builtin.output\n") != null);
    // The text reads back to the same bytes, and the reader reports the unknown type.
    try testing.expectError(error.UnknownNodeType, format.read(testing.allocator, &registry, bytes, null));
}

test "reader rejects every truncation of a valid document with a malformed-text error" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b);
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    // Every proper prefix lacks the final `end` line, so every cut must fail as malformed text.
    for (0..bytes.len) |cut| {
        if (format.read(testing.allocator, &registry, bytes[0..cut], null)) |value| {
            var owned = value;
            owned.deinit();
            return error.TestUnexpectedResult;
        } else |err| {
            try testing.expectEqual(error.MalformedDocument, err);
        }
    }
}

test "reader survives every single-byte mutation of a valid document" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b);
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    const mutated = try testing.allocator.dupe(u8, bytes);
    defer testing.allocator.free(mutated);

    const replacements = [_]u8{ ' ', '\n', '"', '\\', 'x', '0', 'g', 0x00, 0xff };
    for (0..mutated.len) |i| {
        const original = mutated[i];
        for (replacements) |replacement| {
            mutated[i] = replacement;
            if (format.read(testing.allocator, &registry, mutated, null)) |value| {
                var owned = value;
                owned.deinit();
            } else |_| {}
        }
        mutated[i] = original;
    }
}

/// Canonical text of the additive graph built by `buildAdditive(_, 0.25)`: constant base (x = 1) and delta (x = -2)
/// feeding `builtin.additive`, whose default weight is 0.25 (bits 3e800000).
const additive_text =
    \\zengy-animation-graph 2
    \\revision 1
    \\node base builtin.constant_pose
    \\pin out out pose
    \\param value pose 3f800000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node delta builtin.constant_pose
    \\pin out out pose
    \\param value pose c0000000 00000000 00000000 00000000 00000000 00000000 3f800000 3f800000 3f800000 3f800000
    \\node add builtin.additive
    \\pin in base pose
    \\pin in additive pose
    \\pin in weight scalar
    \\pin out out pose
    \\param default_weight scalar 3e800000
    \\node result builtin.output
    \\pin in in pose
    \\edge base out add base
    \\edge delta out add additive
    \\edge add out result in
    \\output result
    \\end
    \\
;

/// Additive graph with `default_weight` on the node. The base and delta are constant poses.
fn buildAdditive(b: *GraphBuilder, default_weight: f32) !void {
    try b.addNode("base", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(1) } }});
    try b.addNode("delta", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(-2) } }});
    try b.addNode("add", builtins.ADDITIVE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = default_weight } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("delta", "out", "add", "additive");
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
}

/// Additive graph whose weight arrives on a scalar edge (0.5) instead of the default parameter. Revision 4.
fn buildAdditiveWeightGraph(b: *GraphBuilder) !void {
    b.revision = 4;
    try b.addNode("base", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(1) } }});
    try b.addNode("delta", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(-2) } }});
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0.5 } }});
    try b.addNode("add", builtins.ADDITIVE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.25 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("delta", "out", "add", "additive");
    try b.connect("weight", "out", "add", "weight");
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
}

/// Whole-skeleton graph: the Animator skeleton pose feeding the skeleton output.
fn buildSkeletonGraph(b: *GraphBuilder) !void {
    try b.addNode("src", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("src", "out", "result", "in");
    try b.setOutput("result");
}

/// Compiles `asset` against `registry` and returns the plan fingerprint.
fn fingerprintOf(registry: *const animation.NodeRegistry, asset: *const AnimationGraphAsset) !u64 {
    var plan = try animation.compileGraph(testing.allocator, registry, asset, null);
    defer plan.deinit();
    return plan.fingerprint();
}

test "graph format writes the canonical text of an additive graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditive(&b, 0.25);
    var asset = b.finish();
    defer asset.deinit();

    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(additive_text, bytes);
}

test "additive canonical text is read and written back byte for byte, with the fingerprint of the built graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var restored = try format.read(testing.allocator, &registry, additive_text, null);
    defer restored.deinit();
    const bytes = try format.write(testing.allocator, &registry, &restored);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(additive_text, bytes);

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditive(&b, 0.25);
    var built = b.finish();
    defer built.deinit();
    try testing.expectEqual(try fingerprintOf(&registry, &built), try fingerprintOf(&registry, &restored));
}

test "round trip keeps bytes and plan fingerprint for an additive graph with a weight edge" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditiveWeightGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    try testing.expectEqual(@as(u64, 4), asset.revision);
    try expectRoundTrip(&registry, &asset);
}

test "whole-skeleton canonical text is read and written back byte for byte, with the fingerprint of the built graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonGraph(&b);
    var built = b.finish();
    defer built.deinit();

    const bytes = try format.write(testing.allocator, &registry, &built);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(skeleton_text, bytes);

    var restored = try format.read(testing.allocator, &registry, skeleton_text, null);
    defer restored.deinit();
    const again = try format.write(testing.allocator, &registry, &restored);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(skeleton_text, again);
    try testing.expectEqual(try fingerprintOf(&registry, &built), try fingerprintOf(&registry, &restored));
}

test "round trip keeps bytes and plan fingerprint for a whole-skeleton graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    try expectRoundTrip(&registry, &asset);
}

test "blend space canonical text is read and written back byte for byte, with the fingerprint of the built graph" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendSpaceGraph(&b, 0.25, 0, 2);
    var built = b.finish();
    defer built.deinit();

    const bytes = try format.write(testing.allocator, &registry, &built);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(blend_space_text, bytes);

    var restored = try format.read(testing.allocator, &registry, blend_space_text, null);
    defer restored.deinit();
    const again = try format.write(testing.allocator, &registry, &restored);
    defer testing.allocator.free(again);
    try testing.expectEqualStrings(blend_space_text, again);
    try testing.expectEqual(try fingerprintOf(&registry, &built), try fingerprintOf(&registry, &restored));
}

test "blend space text with thresholds out of order is read as a compile error" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendSpaceGraph(&b, 0.25, 2, 0);
    var asset = b.finish();
    defer asset.deinit();
    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);
    try testing.expectError(error.UnsortedThresholds, format.read(testing.allocator, &registry, bytes, null));
}

test "plan fingerprint changes when a node type, a parameter or a pin type changes" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var fingerprints: [5]u64 = undefined;
    {
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildAdditive(&b, 0.25);
        var asset = b.finish();
        defer asset.deinit();
        fingerprints[0] = try fingerprintOf(&registry, &asset);
    }
    {
        // Same wiring, only the parameter changes.
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildAdditive(&b, 0.5);
        var asset = b.finish();
        defer asset.deinit();
        fingerprints[1] = try fingerprintOf(&registry, &asset);
    }
    {
        // Same wiring, the node type changes to a blend (its pins are `a` and `b`).
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("base", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(1) } }});
        try b.addNode("delta", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(-2) } }});
        try b.addNode("add", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.25 } }});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("base", "out", "add", "a");
        try b.connect("delta", "out", "add", "b");
        try b.connect("add", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        fingerprints[2] = try fingerprintOf(&registry, &asset);
    }
    {
        // A bone pose output: the output pin is `pose`.
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("src", builtins.ANIMATOR_POSE_ID, &.{.{ .name = "target", .value = .{ .target = animation.targetIdFromName("Spine") } }});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        fingerprints[3] = try fingerprintOf(&registry, &asset);
    }
    {
        // A skeleton output: the output pin is `skeleton_pose`.
        var b = GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildSkeletonGraph(&b);
        var asset = b.finish();
        defer asset.deinit();
        fingerprints[4] = try fingerprintOf(&registry, &asset);
    }

    for (fingerprints, 0..) |fp, i| {
        for (fingerprints[i + 1 ..]) |other| try testing.expect(fp != other);
    }
}

test "write returns OutOfMemory at every allocation and returns no partial output" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b);
    var asset = b.finish();
    defer asset.deinit();

    const expected = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(expected);

    var fail_index: usize = 0;
    while (fail_index < 1000) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (format.write(failing.allocator(), &registry, &asset)) |bytes| {
            defer failing.allocator().free(bytes);
            try testing.expectEqualStrings(expected, bytes);
            return;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    return error.TestSweepIncomplete;
}

test "read returns OutOfMemory at every allocation and leaks nothing" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b);
    var asset = b.finish();
    defer asset.deinit();
    const bytes = try format.write(testing.allocator, &registry, &asset);
    defer testing.allocator.free(bytes);

    var fail_index: usize = 0;
    while (fail_index < 1000) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (format.read(failing.allocator(), &registry, bytes, null)) |value| {
            var owned = value;
            owned.deinit();
            return;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    return error.TestSweepIncomplete;
}
