//! Headless animation graph example (A08.4).
//!
//! A consumer of the graph framework through the `animation` and `assets` modules only. The graph has a clip
//! sampler, a constant rest pose, a constant scalar weight, a blend and the output. The example:
//! 1. compiles the graph against the built-in node registry and runs it as a `GraphInstance` for four frames
//!    of 0.25 s, with the clip loaded through the asset service;
//! 2. writes the asset to the canonical text format and reads it back;
//! 3. compiles the decoded asset, runs it the same way, and checks that the plan fingerprint, the graph time
//!    and every frame value are identical to the first run;
//! 4. checks that the text written from the decoded asset is byte-identical to the first text.
//!
//! The file is a test root: `zig build test` runs its assertions with the animation suite.
//! It needs no window or GPU.

const std = @import("std");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;
const format = animation.graph_format;
const Clip = animation.AnimationClip;

/// Owner id of the clip leases taken by each instance.
const owner: u64 = 4242;
/// Fixed graph time step in seconds. It is exact in binary floating point, so the expected frames are exact too.
const frame_dt: f32 = 0.25;
/// Number of frames each run evaluates.
const frame_count = 4;
/// URI of the clip that the sampler reads. The asset service serves it from memory in this example.
const clip_uri = "project://anim/graph_example.bin";

/// Bone the sampler reads and the output writes.
fn spineId() animation.TargetId {
    return animation.targetIdFromName("Spine");
}

/// Result of one run: the plan fingerprint, the graph time after the last frame, and the bone x value per frame.
const Run = struct {
    fingerprint: u64,
    graph_time: f64,
    frames: [frame_count]f32,
};

/// Decodes the clip: Spine moves from x = 0 to x = 8 over one second, linearly.
fn decodeClip(allocator: std.mem.Allocator, _: []const u8) anyerror!Clip {
    var clip = try Clip.init(allocator, 1.0, "graph_example");
    errdefer clip.deinit();
    try clip.addVec3Track(spineId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 8, 0, 0 } }, .linear);
    return clip;
}

fn destroyClip(_: std.mem.Allocator, clip: *Clip) void {
    clip.deinit();
}

/// Importer for the raw clip bytes: the artifact keeps the bytes unchanged.
fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "example/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

/// Builds the example graph: clip sample (a) and rest pose (b) blended by a constant weight of 0.5.
/// The revision is set to 3 so that the round trip also checks the revision field.
fn buildGraph(b: *animation.GraphBuilder) !void {
    b.revision = 3;
    try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(clip_uri) } },
        .{ .name = "target", .value = .{ .target = spineId() } },
    });
    try b.addNode("rest", builtins.CONSTANT_POSE_ID, &.{
        .{ .name = "value", .value = .{ .pose = .{ .translation = .{ 0, 0, 0 } } } },
    });
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{
        .{ .name = "value", .value = .{ .scalar = 0.5 } },
    });
    try b.addNode("blend", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("clip", "out", "blend", "a");
    try b.connect("rest", "out", "blend", "b");
    try b.connect("weight", "out", "blend", "weight");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Returns the bone x value of a pose result. A scalar or skeleton result is not a bone pose, so it is an error here.
fn poseX(value: animation.graph.PinValue) !f32 {
    return switch (value) {
        .pose => |pose| pose.translation[0],
        .scalar => error.UnexpectedScalarOutput,
        .skeleton_pose => error.UnexpectedSkeletonOutput,
    };
}

/// Evaluates `out.len` frames of `frame_dt` and stores the bone x value of each one.
fn evaluateFrames(instance: *animation.GraphInstance, out: []f32) !void {
    for (out) |*frame| frame.* = try poseX(try instance.evaluate(frame_dt));
}

/// Compiles `asset`, runs it for `frame_count` frames of `frame_dt`, and releases the instance.
/// The instance must release every clip lease it took, so `deinit` must report zero leaks.
fn runAsset(
    allocator: std.mem.Allocator,
    registry: *const animation.NodeRegistry,
    service: *assets.AssetService,
    asset: *const animation.AnimationGraphAsset,
) !Run {
    const plan = try animation.compileGraph(allocator, registry, asset, null);
    var instance = try animation.GraphInstance.init(allocator, service, owner, plan);
    var run: Run = .{ .fingerprint = instance.plan.fingerprint(), .graph_time = 0, .frames = undefined };
    // `deinit` runs exactly once, even when evaluation fails, and its leak count is checked afterwards.
    const evaluated = evaluateFrames(&instance, &run.frames);
    run.graph_time = instance.time_s;
    const leaked = instance.deinit();
    try evaluated;
    try testing.expectEqual(@as(usize, 0), leaked);
    return run;
}

test "a clip-driven blend graph runs through the canonical text round trip with identical plan and frames" {
    const allocator = testing.allocator;

    var registry = animation.NodeRegistry.init(allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);

    var service = assets.AssetService.init(allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "example-raw", .extension = ".bin", .import_fn = rawImport });
    _ = try service.loadTypedFromBytes(Clip, clip_uri, "clip-bytes", decodeClip, destroyClip);

    var builder = animation.GraphBuilder.init(allocator);
    defer builder.deinit();
    try buildGraph(&builder);
    var authored = builder.finish();
    defer authored.deinit();

    const first = try runAsset(allocator, &registry, &service, &authored);

    const text = try format.write(allocator, &registry, &authored);
    defer allocator.free(text);
    var decoded = try format.read(allocator, &registry, text, null);
    defer decoded.deinit();
    try testing.expectEqual(authored.revision, decoded.revision);

    const second = try runAsset(allocator, &registry, &service, &decoded);

    // The canonical text is stable: writing the decoded asset gives the same bytes.
    const rewritten = try format.write(allocator, &registry, &decoded);
    defer allocator.free(rewritten);
    try testing.expectEqualStrings(text, rewritten);

    try testing.expectEqual(first.fingerprint, second.fingerprint);
    try testing.expectEqual(first.graph_time, second.graph_time);
    for (first.frames, second.frames) |a, b| {
        try testing.expectEqual(@as(u32, @bitCast(a)), @as(u32, @bitCast(b)));
    }

    // Clip x = 8 * t at graph time t = 0.25, 0.5, 0.75, 1.0, blended 0.5 with the rest pose at x = 0.
    try testing.expectApproxEqAbs(@as(f64, 1.0), first.graph_time, 1e-9);
    const expected = [frame_count]f32{ 1, 2, 3, 4 };
    for (expected, first.frames) |want, got| {
        try testing.expectApproxEqAbs(want, got, 1e-5);
    }
}
