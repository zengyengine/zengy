//! Animation graph workloads (`benchmarks/animation_graph.zig`), run by `zig build run-bench`.
//!
//! One frame of skeleton graph evaluation for 100 or 1,000 characters, each with 30, 60 or 120 joints. Every character
//! owns a `GraphInstance` compiled from the same graph, and the frame evaluates each instance once through the public
//! Animator bridge, `animation.evaluateGraphSkeletonForAnimator`:
//!
//!   builtin.animator_skeleton -> bench.skeleton_offset -> builtin.skeleton_output
//!
//! `bench.skeleton_offset` is a custom node that shifts every joint along x by `10 * (joint + 1)`, so each joint gets a
//! distinct result and a skipped or misplaced joint changes the checksum.
//!
//! The source pose is a caller-owned `PoseBuffer` per character, filled with exact values, not the pose of an Animator
//! advanced by `AnimationService`. An Animator advance is not in this workload: it is not timed, and building it for
//! 1,000 rigs would make setup dominate, since each advance scans the bone targets of every rig. The timed region covers
//! the graph bridge only: the instance evaluation, the copy of the source pose and the write of the output pose.
//!
//! Each sample first evaluates every instance once, untimed, because the first skeleton evaluation grows the
//! evaluator's skeleton storage. The timed frame follows. ns per operation is one character; the items are joints.
//! The checksum sums, over every output joint, the hash of its translation, rotation and scale plus its written flag.
//! The expected value comes from the source values and the offset written here, not from the graph output.

const std = @import("std");
const assets = @import("assets");
const animation = @import("animation");
const workload = @import("workload.zig");

const builtins = animation.graph_builtins;
const BonePose = animation.BonePose;

const offset_id = "bench.skeleton_offset";
const owner: u64 = 7001;
const dt: f32 = 1.0 / 60.0;
const character_counts = [_]usize{ 100, 1_000 };
const joint_counts = [_]usize{ 30, 60, 120 };

/// Nanoseconds per character and the checksum of one sample.
const Sample = struct { ns_per_op: f64, checksum: u64 };

/// Joint offset that the custom node applies along x. Written out here so the expected value does not reuse the node.
fn offsetFor(joint: usize) f32 {
    return @as(f32, @floatFromInt(joint + 1)) * 10.0;
}

fn evalSkeletonOffset(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const in = ctx.inputs[0] orelse return error.MissingInput;
    const poses = switch (in) {
        .skeleton_pose => |p| p,
        else => return error.ValueTypeMismatch,
    };
    const out = ctx.skeleton_out orelse return error.MissingPoseSource;
    for (poses, out, 0..) |pose, *dst, joint| {
        dst.* = pose;
        dst.translation[0] += offsetFor(joint);
    }
    return animation.graph.PinValue{ .skeleton_pose = out };
}

const offset_inputs = [_]animation.node_registry.PinDesc{
    .{ .name = "in", .pin_type = .skeleton_pose },
};
const offset_desc: animation.node_registry.NodeDescriptor = .{
    .id = offset_id,
    .inputs = &offset_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .evaluate = evalSkeletonOffset,
};

/// Source pose of `joint` on `character`. Every value is an exact f32, so the expected results are exact too.
fn sourcePose(character: usize, joint: usize) BonePose {
    return .{
        .translation = .{ @floatFromInt(character * 1000 + joint), 0.5 * @as(f32, @floatFromInt(joint)), 0 },
        .scale = .{ 1 + 0.25 * @as(f32, @floatFromInt(joint % 4)), 1, 1 },
    };
}

/// Hash of one pose, bit for bit over translation, rotation and scale.
fn poseWord(pose: BonePose) u64 {
    var h: u64 = 0;
    inline for (.{
        pose.translation[0], pose.translation[1], pose.translation[2],
        pose.rotation[0],    pose.rotation[1],    pose.rotation[2],
        pose.rotation[3],    pose.scale[0],       pose.scale[1],
        pose.scale[2],
    }) |field| {
        h = (h ^ @as(u64, @as(u32, @bitCast(field)))) *% 0x100000001b3;
    }
    return h;
}

/// Builds the characters, evaluates one frame over all of them, and checks the output of every joint.
fn frameSample(allocator: std.mem.Allocator, io: std.Io, characters: usize, joints: usize) !Sample {
    var registry = animation.NodeRegistry.init(allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    _ = try registry.register(offset_desc);

    var b = animation.GraphBuilder.init(allocator);
    defer b.deinit();
    try b.addNode("src", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("shift", offset_id, &.{});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("src", "out", "shift", "in");
    try b.connect("shift", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    // Declared before `built`, so it outlives every instance; instances are released before it.
    var svc = assets.AssetService.init(allocator);
    defer svc.deinit();

    const instances = try allocator.alloc(animation.GraphInstance, characters);
    defer allocator.free(instances);
    const sources = try allocator.alloc(animation.PoseBuffer, characters);
    defer allocator.free(sources);
    const outs = try allocator.alloc(animation.PoseBuffer, characters);
    defer allocator.free(outs);

    var built: usize = 0;
    defer for (0..built) |c| {
        _ = instances[c].deinit();
        outs[c].deinit();
        sources[c].deinit();
    };
    for (0..characters) |c| {
        sources[c] = try animation.PoseBuffer.init(allocator, joints);
        for (0..joints) |joint| sources[c].setPose(joint, sourcePose(c, joint));
        outs[c] = try animation.initGraphOutputPose(allocator, &sources[c]);
        instances[c] = try animation.GraphInstance.init(allocator, &svc, owner, try animation.compileGraph(allocator, &registry, &asset, null));
        built = c + 1;
    }

    // Untimed frame: grows each evaluator's skeleton storage, so the timed frame does not allocate for it.
    for (0..characters) |c| try animation.evaluateGraphSkeletonForAnimator(&instances[c], &sources[c], &outs[c], dt);

    const t0 = std.Io.Clock.now(.awake, io);
    for (0..characters) |c| try animation.evaluateGraphSkeletonForAnimator(&instances[c], &sources[c], &outs[c], dt);
    const ns = workload.nsToF64(workload.elapsedNs(io, t0));

    var checksum: u64 = 0;
    var expected: u64 = 0;
    for (0..characters) |c| {
        for (0..joints) |joint| {
            checksum +%= poseWord(outs[c].getPose(joint)) +% @intFromBool(outs[c].written[joint]);
            var shifted = sourcePose(c, joint);
            shifted.translation[0] += offsetFor(joint);
            expected +%= poseWord(shifted) +% 1;
        }
    }
    try workload.expectChecksum("animation graph frame", checksum, expected);
    return .{ .ns_per_op = ns / @as(f64, @floatFromInt(characters)), .checksum = checksum };
}

/// Prints the animation graph rows.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    workload.printSection("20. Animation graph: skeleton bridge, one frame (evaluateGraphSkeletonForAnimator)");
    inline for (character_counts) |characters| {
        inline for (joint_counts) |joints| {
            var ns: [workload.samples]f64 = undefined;
            var checksum: u64 = 0;
            for (0..workload.samples + 1) |sample| {
                const result = try frameSample(allocator, io, characters, joints);
                if (sample > 0) ns[sample - 1] = result.ns_per_op;
                checksum = result.checksum;
            }
            const name = comptime std.fmt.comptimePrint("eval {d} chars x {d} joints", .{ characters, joints });
            workload.printRow(workload.summarize(name, characters, joints, &ns, checksum));
        }
    }
}
