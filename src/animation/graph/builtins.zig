//! Built-in node types used by the graph framework tests and as reference for custom nodes (A08.2).
//!
//! The set is deliberately small: constant sources, a clip sampler, a weighted pose blend, an Animator
//! pose source (A08.3) and the graph output. Built-ins go through `NodeRegistry.register` like any other
//! node type. Retargeting, IK, blend spaces and state machines are not part of this slice.

const std = @import("std");
const graph = @import("graph.zig");
const node_registry = @import("node_registry.zig");
const pose_math = @import("../pose.zig");

const NodeContext = node_registry.NodeContext;
const NodeDescriptor = node_registry.NodeDescriptor;
const NodeError = node_registry.NodeError;
const PinDesc = node_registry.PinDesc;
const ParamDesc = node_registry.ParamDesc;
const PinValue = graph.PinValue;
const BonePose = graph.BonePose;

/// Type ID of the constant scalar source (`out: scalar`, parameter `value`).
pub const CONSTANT_SCALAR_ID = "builtin.constant_scalar";
/// Type ID of the constant pose source (`out: pose`, parameter `value`).
pub const CONSTANT_POSE_ID = "builtin.constant_pose";
/// Type ID of the clip sampler (`out: pose`, parameters `clip` and `target`). Samples at graph time, clamped to the clip duration.
pub const CLIP_SAMPLE_ID = "builtin.clip_sample";
/// Type ID of the weighted blend (`a`, `b`: pose required, `weight`: scalar optional, out: pose). Parameter `default_weight` is used when `weight` is unconnected.
pub const BLEND_ID = "builtin.blend";
/// Type ID of the graph output sink (`in: pose`, no output pin).
pub const OUTPUT_ID = "builtin.output";
/// Type ID of the Animator pose source (`out: pose`, parameter `target`). Returns the bone `target` of the
/// Animator pose passed to the evaluation (`GraphInstance.evaluateWithPose`). Fails with `MissingPoseSource`
/// when no pose is passed and with `UnknownPoseTarget` when the pose has no such bone.
pub const ANIMATOR_POSE_ID = "builtin.animator_pose";

const constant_scalar_params = [_]ParamDesc{
    .{ .name = "value", .kind = .scalar, .default = .{ .scalar = 0 } },
};
const constant_pose_params = [_]ParamDesc{
    .{ .name = "value", .kind = .pose, .default = .{ .pose = .{} } },
};
const clip_sample_params = [_]ParamDesc{
    .{ .name = "clip", .kind = .clip },
    .{ .name = "target", .kind = .target },
};
const blend_inputs = [_]PinDesc{
    .{ .name = "a", .pin_type = .pose },
    .{ .name = "b", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const blend_params = [_]ParamDesc{
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 0.5 } },
};
const output_inputs = [_]PinDesc{
    .{ .name = "in", .pin_type = .pose },
};
const animator_pose_params = [_]ParamDesc{
    .{ .name = "target", .kind = .target },
};

const constant_scalar_desc: NodeDescriptor = .{
    .id = CONSTANT_SCALAR_ID,
    .output = .{ .name = "out", .pin_type = .scalar },
    .params = &constant_scalar_params,
    .evaluate = evalConstantScalar,
};
const constant_pose_desc: NodeDescriptor = .{
    .id = CONSTANT_POSE_ID,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &constant_pose_params,
    .evaluate = evalConstantPose,
};
const clip_sample_desc: NodeDescriptor = .{
    .id = CLIP_SAMPLE_ID,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &clip_sample_params,
    .evaluate = evalClipSample,
};
const blend_desc: NodeDescriptor = .{
    .id = BLEND_ID,
    .inputs = &blend_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &blend_params,
    .evaluate = evalBlend,
};
const output_desc: NodeDescriptor = .{
    .id = OUTPUT_ID,
    .inputs = &output_inputs,
    .evaluate = evalOutput,
};
const animator_pose_desc: NodeDescriptor = .{
    .id = ANIMATOR_POSE_ID,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &animator_pose_params,
    .evaluate = evalAnimatorPose,
};

/// Registers every built-in node type in `registry`, in the order listed in this file.
/// Errors: `node_registry.RegisterError`. Call once per registry; a second call fails with `DuplicateNodeType`.
pub fn registerBuiltins(registry: *node_registry.NodeRegistry) node_registry.RegisterError!void {
    _ = try registry.register(constant_scalar_desc);
    _ = try registry.register(constant_pose_desc);
    _ = try registry.register(clip_sample_desc);
    _ = try registry.register(blend_desc);
    _ = try registry.register(output_desc);
    _ = try registry.register(animator_pose_desc);
}

fn scalarParam(ctx: *const NodeContext, index: usize) NodeError!f32 {
    return switch (ctx.params[index]) {
        .scalar => |v| v,
        else => error.ParamKindMismatch,
    };
}

fn targetParam(ctx: *const NodeContext, index: usize) NodeError!u64 {
    return switch (ctx.params[index]) {
        .target => |v| v,
        else => error.ParamKindMismatch,
    };
}

fn poseParam(ctx: *const NodeContext, index: usize) NodeError!BonePose {
    return switch (ctx.params[index]) {
        .pose => |v| v,
        else => error.ParamKindMismatch,
    };
}

fn requiredPose(ctx: *const NodeContext, index: usize) NodeError!BonePose {
    const value = ctx.inputs[index] orelse return error.MissingInput;
    return switch (value) {
        .pose => |v| v,
        else => error.ValueTypeMismatch,
    };
}

fn requiredScalar(value: PinValue) NodeError!f32 {
    return switch (value) {
        .scalar => |v| v,
        else => error.ValueTypeMismatch,
    };
}

fn evalConstantScalar(ctx: *const NodeContext) NodeError!?PinValue {
    return PinValue{ .scalar = try scalarParam(ctx, 0) };
}

fn evalConstantPose(ctx: *const NodeContext) NodeError!?PinValue {
    return PinValue{ .pose = try poseParam(ctx, 0) };
}

fn evalClipSample(ctx: *const NodeContext) NodeError!?PinValue {
    const clip = ctx.clip orelse return error.MissingClipPayload;
    const target = try targetParam(ctx, 1);
    const sample = clip.sampleTarget(target, @floatCast(ctx.time_s));
    return PinValue{ .pose = .{
        .translation = sample.translation,
        .rotation = sample.rotation,
        .scale = sample.scale,
    } };
}

fn evalBlend(ctx: *const NodeContext) NodeError!?PinValue {
    const a = try requiredPose(ctx, 0);
    const b = try requiredPose(ctx, 1);
    const weight: f32 = if (ctx.inputs[2]) |value| try requiredScalar(value) else try scalarParam(ctx, 0);
    return PinValue{ .pose = pose_math.blendPose(a, b, weight) };
}

fn evalOutput(_: *const NodeContext) NodeError!?PinValue {
    return null;
}

fn evalAnimatorPose(ctx: *const NodeContext) NodeError!?PinValue {
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const target = try targetParam(ctx, 0);
    const bone = source.findBoneByTargetId(target) orelse return error.UnknownPoseTarget;
    return PinValue{ .pose = source.getPose(bone) };
}
