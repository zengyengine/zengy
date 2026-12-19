//! Built-in node types used by the graph framework tests and as reference for custom nodes (A08.2).
//!
//! The set is deliberately small: constant sources, a clip sampler, a weighted pose blend, an additive pose
//! composition, a one-dimensional blend space, a four-sample two-dimensional blend space that wraps
//! `blend_space.BlendSpace2D`, an Animator bone source (A08.3), a whole-skeleton Animator source and sink,
//! and the graph output, plus the override, additive, state-selection and skeleton-edit nodes. The Animator state
//! adapter feeds the existing deterministic controller state machine's selected state to the graph's per-instance
//! crossfade node; controller transitions remain the source of conditions and priorities. The two-bone IK modifier
//! adapts the pure solver to a local skeleton pose; custom modifiers can register skeleton-pose descriptors. Skeleton layer nodes consume runtime Animator
//! masks; authored mask data and retargeting are not part of this slice. `event_signal` emits an identified
//! signal when its scalar trigger crosses from low to high.
//!
//! Root motion (see `node_registry` for the contract). Only `clip_sample` produces root motion: it reports the
//! frame's loop-aware delta of its clip when its `target` is the tracked root bone. Every other built-in combines
//! the deltas of its inputs with the weights it uses for poses, and sources (constants, Animator pose and skeleton
//! sources) carry zero:
//! - `blend`, `blend_space_1d`, `layer_override`: `RootMotionDelta.blend(a, b, w)` with the node's pose weight.
//! - `blend_space_2d`: the same sequential blend as its poses (`BlendResult2D.blendPoses`), over input deltas.
//! - `additive`: base delta followed by the additive delta weighted by `w`, its translation rotated and scaled by
//!   the current base pose as the pose formula does.
//! - `layer_additive`: base delta followed by `(layer delta with the reference delta removed)` weighted by `w`.
//! - `state_machine`: the selected input's delta; during a crossfade, the outgoing input's live delta blended with
//!   the incoming one by the crossfade alpha (the pose fades from a frozen outgoing pose, but its source keeps moving).
//! - `skeleton_set_bone`, `skeleton_mask_override`: the `pose`/`layer` delta flows only when the node's target is
//!   the root bone; otherwise the `base` delta passes through.
//! - `skeleton_layer_override`, `skeleton_layer_additive`: as their pose nodes when the runtime mask allows the root
//!   bone; otherwise the `base` delta passes through.
//! - `two_bone_ik`: passes the `base` delta through (IK changes the visual pose, not the root's travel).

const std = @import("std");
const graph = @import("graph.zig");
const node_registry = @import("node_registry.zig");
const blend_space = @import("../blend_space.zig");
const layers = @import("../layers.zig");
const pose_math = @import("../pose.zig");
const ik_solver = @import("../ik_solver.zig");

const NodeContext = node_registry.NodeContext;
const NodeDescriptor = node_registry.NodeDescriptor;
const NodeError = node_registry.NodeError;
const PinDesc = node_registry.PinDesc;
const ParamDesc = node_registry.ParamDesc;
const PinValue = graph.PinValue;
const BonePose = graph.BonePose;
const RootMotionDelta = node_registry.RootMotionDelta;

/// Type ID of the constant scalar source (`out: scalar`, parameter `value`).
pub const CONSTANT_SCALAR_ID = "builtin.constant_scalar";
/// Type ID of the constant pose source (`out: pose`, parameter `value`).
pub const CONSTANT_POSE_ID = "builtin.constant_pose";
/// Type ID of the clip sampler (`out: pose`, parameters `clip`, `target`, `loop` and `speed`).
///
/// Clip time is `graph time * speed`. With `loop == 0` (the default) it is clamped to `[0, duration]`; with
/// `loop == 1` it wraps into `[0, duration)` (a negative `speed` plays backwards and wraps from start to end). With
/// the defaults (`loop = 0`, `speed = 1`) the node samples at graph time exactly as before these parameters existed.
/// The compiler rejects a `loop` other than `0` or `1` and a non-finite `speed` (`InvalidParamValue`); a runtime
/// override outside that range fails evaluation with `InvalidParamValue`.
///
/// Root motion: when `target` is the tracked root bone, the node reports the root's delta between the previous
/// graph time (`time_s - delta_s`) and this one. A looping clip adds `prev -> end` and `start -> curr` for each
/// forward wrap (`prev -> start` and `end -> curr` in reverse), so a wrap never jumps back by a cycle; a clamped
/// clip reports `curr - prev`, which is zero once both times are past an end. `speed` is assumed constant over
/// the frame.
pub const CLIP_SAMPLE_ID = "builtin.clip_sample";
/// Type ID of a no-output node that queues events crossed on its leased clip timeline.
pub const CLIP_EVENTS_ID = "builtin.clip_events";
/// Type ID of the weighted blend (`a`, `b`: pose required, `weight`: scalar optional, out: pose). Parameter `default_weight` is used when `weight` is unconnected.
pub const BLEND_ID = "builtin.blend";
/// Type ID of the additive composition (`base`, `additive`: pose required, `weight`: scalar optional, out: pose).
/// Parameter `default_weight` (default `1`) is used when `weight` is unconnected. `additive` is a delta in its
/// own right; no reference pose is read.
///
/// Formula. Let `w` be `weight` clamped to `[0, 1]`, with a non-finite weight treated as `0`. Let `normalize`
/// be `pose.normalizeQuat` and `*` the Hamilton product `pose.quatMul`.
/// - If `w == 0`, the output is `base`, bit for bit.
/// - Otherwise: `out.translation = base.translation + rotate(normalize(base.rotation), base.scale * (w * additive.translation))`,
///   `out.rotation = normalize(normalize(base.rotation) * slerpShortestPath(identity, normalize(additive.rotation), w))`,
///   `out.scale = base.scale * ((1 - w) + w * additive.scale)`, where `*` on scales is per component.
/// At `w == 1` the output is the TRS composition `base` then `additive`: translation rotated and scaled by the
/// base, rotations multiplied, scales multiplied. This differs from `pose.addPose`, which takes a reference
/// pose and adds the scale delta.
pub const ADDITIVE_ID = "builtin.additive";
/// Type ID of the one-dimensional blend space (`a`, `b`: pose required, `p`: scalar required, out: pose;
/// parameters `t0` default `0` and `t1` default `1`).
///
/// Formula. Let `span = t1 - t0`. The weight of `b` is `w = clamp((p - t0) / span, 0, 1)`, and the output is
/// `a` blended towards `b` by `w` (`pose.blendPose`). Thresholds are compile-time constants: the compiler
/// rejects `t0 > t1` with `UnsortedThresholds` and a NaN or non-finite threshold or span with `InvalidParamValue`.
/// A degenerate interval (`t1 == t0`) gives `w = 0`, so the output is `a`. A NaN `p` also gives `w = 0`.
/// At `w == 0` the output is `a` bit for bit; at `w == 1` it is `b` bit for bit. Otherwise the result is
/// `blendPose(a, b, w)`. Pure and allocation-free: the same inputs always give the same bits.
pub const BLEND_SPACE_1D_ID = "builtin.blend_space_1d";
/// Number of sample positions of `BLEND_SPACE_2D_ID`. The descriptor limit is 8 parameters and 8 pins, so four
/// `(x, y)` pairs (eight parameters) and four sample pins plus the two query pins (six pins) is the largest
/// fixed layout the current node model expresses.
pub const BLEND_SPACE_2D_SAMPLES: usize = 4;
/// Type ID of the two-dimensional blend space (`sample0`..`sample3`: pose, optional; `x`, `y`: scalar required;
/// out: pose). Parameters `s<k>_x` and `s<k>_y` (scalar, default NaN) hold the position of sample `k`.
///
/// A sample is absent when both coordinates are NaN; it is then ignored and its pin may stay unconnected. A
/// present sample must have a connected pin, or evaluation fails with `MissingInput`. A sample with exactly one
/// NaN coordinate, an infinite coordinate, or no present sample at all is rejected at compile time with
/// `InvalidParamValue`. Present samples keep their declaration order.
///
/// Formula. The weights are those of the existing `blend_space.BlendSpace2D.evaluate(x, y)` over the present
/// samples, which are at most four, so every present sample is a candidate. An exact hit (squared distance at most
/// `1e-8`) gives weight 1 to that sample. Otherwise, with `d_k^2 = (x - s_k.x)^2 + (y - s_k.y)^2` and
/// `inv_k = 1 / max(d_k^2, 1e-8)`, the weight is `w_k = inv_k / sum(inv)`. The output is the sequential blend of
/// the contributing poses (`blend_space.BlendResult2D.blendPoses`). The query is not clamped to the layout: a point
/// outside it keeps the inverse-distance weights. A non-finite query coordinate gives the first present sample,
/// bit for bit. A query whose squared distances overflow to infinity has no contributor and gives the identity
/// pose. Pure and allocation-free.
pub const BLEND_SPACE_2D_ID = "builtin.blend_space_2d";
/// Type ID of the Animator pose source (`out: pose`, parameter `target`). Returns the bone `target` of the
/// Animator pose passed to the evaluation (`GraphInstance.evaluateWithPose`). Fails with `MissingPoseSource`
/// when no pose is passed and with `UnknownPoseTarget` when the pose has no such bone.
pub const ANIMATOR_POSE_ID = "builtin.animator_pose";
/// Type ID of the whole-skeleton Animator source (`out: skeleton_pose`, no parameters). Copies every bone of
/// the Animator pose passed to the evaluation, in bone order, as the rest-aware `PoseBuffer.getPose` returns it.
/// Fails with `MissingPoseSource` when no pose is passed.
pub const ANIMATOR_SKELETON_ID = "builtin.animator_skeleton";
/// Type ID of the whole-skeleton graph output (`in: skeleton_pose`, no output pin). The evaluation result is
/// written to every bone of a caller-owned `PoseBuffer` by `animation.graph_animator.evaluateSkeletonForAnimator`.
pub const SKELETON_OUTPUT_ID = "builtin.skeleton_output";
/// Type ID of the graph output sink (`in: pose`, no output pin).
pub const OUTPUT_ID = "builtin.output";
/// Type ID of the override layer (`base`, `layer`: pose required, `weight`: scalar optional, out: pose). Parameter
/// `default_weight` (default `1`) is used when `weight` is unconnected. Wraps `layers.composeBone` with `.override`:
/// the output is `pose.blendPose(base, layer, w)`, where `w` is the weight sanitized as in `composeBone`, and a
/// weight of `0` gives `base` bit for bit. The reference pose is not read.
pub const LAYER_OVERRIDE_ID = "builtin.layer_override";
/// Type ID of the additive layer (`base`, `layer`, `reference`: pose required, `weight`: scalar optional, out: pose).
/// Parameter `default_weight` (default `1`) is used when `weight` is unconnected. Wraps `layers.composeBone` with
/// `.additive`: the output is `pose.addPose(base, layer, reference, w)`. `reference` is the pose the layer is measured
/// against, usually the rest pose; the Animator layer path reads it from the bone's rest pose. A weight of `0` gives
/// `base` bit for bit.
pub const LAYER_ADDITIVE_ID = "builtin.layer_additive";
/// Type ID of a full-skeleton override layer that consumes the selected Animator runtime layer mask. No runtime mask
/// means full body. The graph stores only `layer_index`; mask contents come from the owning Animator at evaluation.
pub const SKELETON_LAYER_OVERRIDE_ID = "builtin.skeleton_layer_override";
/// Type ID of a full-skeleton additive layer that consumes the selected Animator runtime layer mask.
pub const SKELETON_LAYER_ADDITIVE_ID = "builtin.skeleton_layer_additive";
/// Type ID of an authored full-skeleton override mask. Chain one node per target to form an allow-list.
pub const SKELETON_MASK_OVERRIDE_ID = "builtin.skeleton_mask_override";
/// Type ID of the per-instance state machine node. It selects one of seven pose inputs and crossfades on change.
pub const STATE_MACHINE_ID = "builtin.state_machine";
/// Type ID of a declarative scalar-threshold state selector. Connect its output to `builtin.state_machine.selection`.
pub const STATE_CONDITION_ID = "builtin.state_condition";
/// Type ID of the Animator state index source, updated by the Animator graph integration each frame.
pub const ANIMATOR_STATE_ID = "builtin.animator_state";
/// Type ID of the skeleton node that copies a base skeleton and replaces one target with a pose input.
pub const SKELETON_SET_BONE_ID = "builtin.skeleton_set_bone";
/// Type ID of a scalar-triggered rising-edge graph signal node.
pub const EVENT_SIGNAL_ID = "builtin.event_signal";
/// Type ID of the built-in skeleton pose modifier that solves a direct root-mid-end two-bone chain.
/// Evaluation requires parent metadata for the mid and end bones and returns `InvalidPoseHierarchy` otherwise.
/// Plugins can add other pose modifiers by registering `NodeDescriptor`s with skeleton pose input/output pins.
pub const TWO_BONE_IK_ID = "builtin.two_bone_ik";

const constant_scalar_params = [_]ParamDesc{
    .{ .name = "value", .kind = .scalar, .default = .{ .scalar = 0 } },
};
const constant_pose_params = [_]ParamDesc{
    .{ .name = "value", .kind = .pose, .default = .{ .pose = .{} } },
};
const clip_sample_params = [_]ParamDesc{
    .{ .name = "clip", .kind = .clip },
    .{ .name = "target", .kind = .target },
    .{ .name = "loop", .kind = .scalar, .default = .{ .scalar = 0 } },
    .{ .name = "speed", .kind = .scalar, .default = .{ .scalar = 1 } },
};
const clip_events_params = [_]ParamDesc{
    .{ .name = "clip", .kind = .clip },
    .{ .name = "loop", .kind = .scalar, .default = .{ .scalar = 1 } },
};
const blend_inputs = [_]PinDesc{
    .{ .name = "a", .pin_type = .pose },
    .{ .name = "b", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const blend_params = [_]ParamDesc{
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 0.5 } },
};
const additive_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .pose },
    .{ .name = "additive", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const additive_params = [_]ParamDesc{
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 1.0 } },
};
const output_inputs = [_]PinDesc{
    .{ .name = "in", .pin_type = .pose },
};
const animator_pose_params = [_]ParamDesc{
    .{ .name = "target", .kind = .target },
};
const skeleton_output_inputs = [_]PinDesc{
    .{ .name = "in", .pin_type = .skeleton_pose },
};
const blend_space_1d_inputs = [_]PinDesc{
    .{ .name = "a", .pin_type = .pose },
    .{ .name = "b", .pin_type = .pose },
    .{ .name = "p", .pin_type = .scalar },
};
const blend_space_1d_params = [_]ParamDesc{
    .{ .name = "t0", .kind = .scalar, .default = .{ .scalar = 0 } },
    .{ .name = "t1", .kind = .scalar, .default = .{ .scalar = 1 } },
};
const blend_space_2d_inputs = [_]PinDesc{
    .{ .name = "sample0", .pin_type = .pose, .required = false },
    .{ .name = "sample1", .pin_type = .pose, .required = false },
    .{ .name = "sample2", .pin_type = .pose, .required = false },
    .{ .name = "sample3", .pin_type = .pose, .required = false },
    .{ .name = "x", .pin_type = .scalar },
    .{ .name = "y", .pin_type = .scalar },
};
/// Default of every sample coordinate: NaN, which marks the sample absent (see `BLEND_SPACE_2D_ID`).
const absent_coordinate: ?graph.ParamValue = .{ .scalar = std.math.nan(f32) };
const blend_space_2d_params = [_]ParamDesc{
    .{ .name = "s0_x", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s0_y", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s1_x", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s1_y", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s2_x", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s2_y", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s3_x", .kind = .scalar, .default = absent_coordinate },
    .{ .name = "s3_y", .kind = .scalar, .default = absent_coordinate },
};
const layer_override_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .pose },
    .{ .name = "layer", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const layer_additive_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .pose },
    .{ .name = "layer", .pin_type = .pose },
    .{ .name = "reference", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const skeleton_layer_override_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .skeleton_pose },
    .{ .name = "layer", .pin_type = .skeleton_pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const skeleton_layer_additive_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .skeleton_pose },
    .{ .name = "layer", .pin_type = .skeleton_pose },
    .{ .name = "reference", .pin_type = .skeleton_pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const state_machine_inputs = [_]PinDesc{
    .{ .name = "state0", .pin_type = .pose, .required = false },
    .{ .name = "state1", .pin_type = .pose, .required = false },
    .{ .name = "state2", .pin_type = .pose, .required = false },
    .{ .name = "state3", .pin_type = .pose, .required = false },
    .{ .name = "state4", .pin_type = .pose, .required = false },
    .{ .name = "state5", .pin_type = .pose, .required = false },
    .{ .name = "state6", .pin_type = .pose, .required = false },
    .{ .name = "selection", .pin_type = .scalar },
};
const state_machine_params = [_]ParamDesc{
    .{ .name = "crossfade_duration", .kind = .scalar, .default = .{ .scalar = 0.2 } },
};
const state_condition_inputs = [_]PinDesc{
    .{ .name = "value", .pin_type = .scalar },
};
const state_condition_params = [_]ParamDesc{
    .{ .name = "threshold", .kind = .scalar, .default = .{ .scalar = 0.5 } },
    .{ .name = "below_state", .kind = .scalar, .default = .{ .scalar = 0 } },
    .{ .name = "at_or_above_state", .kind = .scalar, .default = .{ .scalar = 1 } },
};
const animator_state_params = [_]ParamDesc{
    .{ .name = "layer", .kind = .scalar, .default = .{ .scalar = 0 } },
    .{ .name = "state_index", .kind = .scalar, .default = .{ .scalar = 0 } },
};
const skeleton_set_bone_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .skeleton_pose },
    .{ .name = "pose", .pin_type = .pose },
};
const skeleton_set_bone_params = [_]ParamDesc{
    .{ .name = "target", .kind = .target },
};
const event_signal_inputs = [_]PinDesc{
    .{ .name = "trigger", .pin_type = .scalar },
};
const event_signal_params = [_]ParamDesc{
    .{ .name = "event_id", .kind = .scalar, .default = .{ .scalar = 0 } },
};
const two_bone_ik_inputs = [_]PinDesc{
    .{ .name = "base", .pin_type = .skeleton_pose },
    .{ .name = "target", .pin_type = .pose },
    .{ .name = "pole", .pin_type = .pose },
    .{ .name = "weight", .pin_type = .scalar, .required = false },
};
const two_bone_ik_params = [_]ParamDesc{
    .{ .name = "root", .kind = .target },
    .{ .name = "mid", .kind = .target },
    .{ .name = "end", .kind = .target },
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 1.0 } },
};
const layer_params = [_]ParamDesc{
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 1.0 } },
};
const skeleton_layer_params = [_]ParamDesc{
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 1.0 } },
    .{ .name = "layer_index", .kind = .scalar, .default = .{ .scalar = 0 } },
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
    .validate = validateClipSample,
};
const clip_events_desc: NodeDescriptor = .{
    .id = CLIP_EVENTS_ID,
    .params = &clip_events_params,
    .evaluate = evalClipEvents,
    .validate = validateClipEvents,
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
const additive_desc: NodeDescriptor = .{
    .id = ADDITIVE_ID,
    .inputs = &additive_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &additive_params,
    .evaluate = evalAdditive,
};
const animator_skeleton_desc: NodeDescriptor = .{
    .id = ANIMATOR_SKELETON_ID,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .evaluate = evalAnimatorSkeleton,
};
const skeleton_output_desc: NodeDescriptor = .{
    .id = SKELETON_OUTPUT_ID,
    .inputs = &skeleton_output_inputs,
    .evaluate = evalOutput,
};
const blend_space_1d_desc: NodeDescriptor = .{
    .id = BLEND_SPACE_1D_ID,
    .inputs = &blend_space_1d_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &blend_space_1d_params,
    .evaluate = evalBlendSpace1D,
    .validate = validateBlendSpace1D,
};
const blend_space_2d_desc: NodeDescriptor = .{
    .id = BLEND_SPACE_2D_ID,
    .inputs = &blend_space_2d_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &blend_space_2d_params,
    .evaluate = evalBlendSpace2D,
    .validate = validateBlendSpace2D,
};
const layer_override_desc: NodeDescriptor = .{
    .id = LAYER_OVERRIDE_ID,
    .inputs = &layer_override_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &layer_params,
    .evaluate = evalLayerOverride,
};
const layer_additive_desc: NodeDescriptor = .{
    .id = LAYER_ADDITIVE_ID,
    .inputs = &layer_additive_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &layer_params,
    .evaluate = evalLayerAdditive,
};
const skeleton_layer_override_desc: NodeDescriptor = .{
    .id = SKELETON_LAYER_OVERRIDE_ID,
    .inputs = &skeleton_layer_override_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .params = &skeleton_layer_params,
    .evaluate = evalSkeletonLayerOverride,
    .validate = validateSkeletonLayer,
};
const skeleton_layer_additive_desc: NodeDescriptor = .{
    .id = SKELETON_LAYER_ADDITIVE_ID,
    .inputs = &skeleton_layer_additive_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .params = &skeleton_layer_params,
    .evaluate = evalSkeletonLayerAdditive,
    .validate = validateSkeletonLayer,
};
const skeleton_mask_override_params = [_]ParamDesc{
    .{ .name = "target", .kind = .target },
    .{ .name = "default_weight", .kind = .scalar, .default = .{ .scalar = 1.0 } },
};
const skeleton_mask_override_desc: NodeDescriptor = .{
    .id = SKELETON_MASK_OVERRIDE_ID,
    .inputs = &skeleton_layer_override_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .params = &skeleton_mask_override_params,
    .evaluate = evalSkeletonMaskOverride,
    .validate = validateSkeletonMaskOverride,
};
const state_machine_desc: NodeDescriptor = .{
    .id = STATE_MACHINE_ID,
    .inputs = &state_machine_inputs,
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &state_machine_params,
    .state_size = @sizeOf(StateMachineNodeState),
    .evaluate = evalStateMachine,
    .validate = validateStateMachine,
};
const state_condition_desc: NodeDescriptor = .{
    .id = STATE_CONDITION_ID,
    .inputs = &state_condition_inputs,
    .output = .{ .name = "out", .pin_type = .scalar },
    .params = &state_condition_params,
    .evaluate = evalStateCondition,
    .validate = validateStateCondition,
};
const animator_state_desc: NodeDescriptor = .{
    .id = ANIMATOR_STATE_ID,
    .output = .{ .name = "out", .pin_type = .scalar },
    .params = &animator_state_params,
    .evaluate = evalAnimatorState,
    .validate = validateAnimatorState,
};
const skeleton_set_bone_desc: NodeDescriptor = .{
    .id = SKELETON_SET_BONE_ID,
    .inputs = &skeleton_set_bone_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .params = &skeleton_set_bone_params,
    .evaluate = evalSkeletonSetBone,
};
const event_signal_desc: NodeDescriptor = .{
    .id = EVENT_SIGNAL_ID,
    .inputs = &event_signal_inputs,
    .params = &event_signal_params,
    .state_size = @sizeOf(EventSignalState),
    .evaluate = evalEventSignal,
    .validate = validateEventSignal,
};
const two_bone_ik_desc: NodeDescriptor = .{
    .id = TWO_BONE_IK_ID,
    .inputs = &two_bone_ik_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .params = &two_bone_ik_params,
    .evaluate = evalTwoBoneIK,
    .validate = validateTwoBoneIK,
};

/// Registers every built-in node type in `registry`, in the order listed in this file. The newest types come
/// last so the registry indices of older types do not change.
/// Errors: `node_registry.RegisterError`. Call once per registry; a second call fails with `DuplicateNodeType`.
pub fn registerBuiltins(registry: *node_registry.NodeRegistry) node_registry.RegisterError!void {
    _ = try registry.register(constant_scalar_desc);
    _ = try registry.register(constant_pose_desc);
    _ = try registry.register(clip_sample_desc);
    _ = try registry.register(clip_events_desc);
    _ = try registry.register(blend_desc);
    _ = try registry.register(output_desc);
    _ = try registry.register(animator_pose_desc);
    _ = try registry.register(additive_desc);
    _ = try registry.register(animator_skeleton_desc);
    _ = try registry.register(skeleton_output_desc);
    _ = try registry.register(blend_space_1d_desc);
    _ = try registry.register(blend_space_2d_desc);
    _ = try registry.register(layer_override_desc);
    _ = try registry.register(layer_additive_desc);
    _ = try registry.register(skeleton_layer_override_desc);
    _ = try registry.register(skeleton_layer_additive_desc);
    _ = try registry.register(skeleton_mask_override_desc);
    _ = try registry.register(state_machine_desc);
    _ = try registry.register(state_condition_desc);
    _ = try registry.register(animator_state_desc);
    _ = try registry.register(skeleton_set_bone_desc);
    _ = try registry.register(event_signal_desc);
    _ = try registry.register(two_bone_ik_desc);
}

fn validateTwoBoneIK(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 4) return error.InvalidParamValue;
    const root = switch (params[0]) {
        .target => |value| value,
        else => return error.InvalidParamValue,
    };
    const mid = switch (params[1]) {
        .target => |value| value,
        else => return error.InvalidParamValue,
    };
    const end = switch (params[2]) {
        .target => |value| value,
        else => return error.InvalidParamValue,
    };
    const weight = switch (params[3]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (root == mid or mid == end or root == end or !std.math.isFinite(weight)) return error.InvalidParamValue;
}

/// Applies the analytical two-bone solver to one direct chain in a local-space skeleton pose.
/// `target` and `pole` translations are expressed in the root bone's local frame. The graph keeps
/// this modifier allocation-free; custom package modifiers use the same extensible skeleton pins.
fn evalTwoBoneIK(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredSkeleton(ctx, 0);
    const target = try requiredPose(ctx, 1);
    const pole = try requiredPose(ctx, 2);
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (base.len != source.bone_count or output.len != base.len) return error.ValueTypeMismatch;

    const root_idx = source.findBoneByTargetId(try targetParam(ctx, 0)) orelse return error.UnknownPoseTarget;
    const mid_idx = source.findBoneByTargetId(try targetParam(ctx, 1)) orelse return error.UnknownPoseTarget;
    const end_idx = source.findBoneByTargetId(try targetParam(ctx, 2)) orelse return error.UnknownPoseTarget;
    if (root_idx == mid_idx or mid_idx == end_idx or root_idx == end_idx) return error.InvalidParamValue;
    if (!source.hasParentInfo(mid_idx) or !source.hasParentInfo(end_idx) or
        source.parentIndex(mid_idx) != root_idx or source.parentIndex(end_idx) != mid_idx)
    {
        return error.InvalidPoseHierarchy;
    }

    const raw_weight = if (ctx.inputs[3]) |value| try requiredScalar(value) else try scalarParam(ctx, 3);
    const weight = if (std.math.isFinite(raw_weight)) std.math.clamp(raw_weight, 0.0, 1.0) else 0.0;
    @memcpy(output, base);
    forwardRootMotion(ctx, 0);
    if (weight == 0) return PinValue{ .skeleton_pose = output };

    const root = base[root_idx];
    const mid = base[mid_idx];
    const end = base[end_idx];
    const root_pos: [3]f32 = .{ 0, 0, 0 };
    const mid_pos = .{
        root.scale[0] * mid.translation[0],
        root.scale[1] * mid.translation[1],
        root.scale[2] * mid.translation[2],
    };
    const end_delta = rotateVector(pose_math.normalizeQuat(mid.rotation), .{
        mid.scale[0] * end.translation[0],
        mid.scale[1] * end.translation[1],
        mid.scale[2] * end.translation[2],
    });
    const end_pos = .{
        mid_pos[0] + root.scale[0] * end_delta[0],
        mid_pos[1] + root.scale[1] * end_delta[1],
        mid_pos[2] + root.scale[2] * end_delta[2],
    };
    const result = ik_solver.TwoBoneIK.solveTwoBone(root_pos, mid_pos, end_pos, target.translation, pole.translation);
    const root_delta = pose_math.slerpShortestPath(.{ 0, 0, 0, 1 }, result.root_rotation, weight);
    const mid_delta = pose_math.slerpShortestPath(.{ 0, 0, 0, 1 }, result.mid_rotation, weight);
    // The solver works in the root's local frame, so its root delta is post-multiplied onto the root's
    // rotation. Its mid delta acts after the root delta in that frame; in the mid's parent (the root) frame
    // that is `inverse(root_delta) * mid_delta * root_delta`.
    output[root_idx].rotation = pose_math.normalizeQuat(pose_math.quatMul(pose_math.normalizeQuat(root.rotation), root_delta));
    const mid_local_delta = pose_math.quatMul(pose_math.quatMul(pose_math.quatInverse(root_delta), mid_delta), root_delta);
    output[mid_idx].rotation = pose_math.normalizeQuat(pose_math.quatMul(mid_local_delta, pose_math.normalizeQuat(mid.rotation)));
    return PinValue{ .skeleton_pose = output };
}

const StateMachineNodeState = struct {
    initialized: bool = false,
    transitioning: bool = false,
    current_state: u8 = 0,
    /// Input whose live root motion fades out during a crossfade (the state selected before it started).
    outgoing_input: u8 = 0,
    elapsed_s: f32 = 0,
    duration_s: f32 = 0,
    outgoing_pose: BonePose = .{},
    last_pose: BonePose = .{},
};

const EventSignalState = struct { was_high: bool = false };

fn validateEventSignal(params: []const graph.ParamValue) node_registry.ValidateError!void {
    const id = switch (params[0]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(id) or id < 0 or id >= 4_294_967_296.0 or @trunc(id) != id)
        return error.InvalidParamValue;
}

fn evalEventSignal(ctx: *const NodeContext) NodeError!?PinValue {
    if (ctx.node_state.len != @sizeOf(EventSignalState)) return error.MissingNodeState;
    const state: *EventSignalState = @ptrCast(@alignCast(ctx.node_state.ptr));
    const trigger = try requiredScalar(ctx.inputs[0] orelse return error.MissingInput);
    const high = std.math.isFinite(trigger) and trigger >= 0.5;
    if (high and !state.was_high) {
        const id_float = try scalarParam(ctx, 0);
        // `setParam` does not re-run `validateEventSignal`, so check the range before converting.
        if (!std.math.isFinite(id_float) or id_float < 0 or id_float >= 4_294_967_296.0 or @trunc(id_float) != id_float)
            return error.InvalidParamValue;
        const event_id: u32 = @intFromFloat(id_float);
        if (ctx.event_sink) |sink| sink.emit(sink.userdata, event_id, ctx.time_s, ctx.node_hash);
    }
    state.was_high = high;
    return null;
}

fn validateStateMachine(params: []const graph.ParamValue) node_registry.ValidateError!void {
    const duration = switch (params[0]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(duration) or duration < 0) return error.InvalidParamValue;
}

fn evalStateMachine(ctx: *const NodeContext) NodeError!?PinValue {
    if (ctx.node_state.len != @sizeOf(StateMachineNodeState)) return error.MissingNodeState;
    const state: *StateMachineNodeState = @ptrCast(@alignCast(ctx.node_state.ptr));
    const requested = try requiredScalar(ctx.inputs[7] orelse return error.MissingInput);
    const selected_float = if (std.math.isFinite(requested)) @round(requested) else 0;
    const selected: u8 = @intFromFloat(std.math.clamp(selected_float, 0, 6));
    const requested_pose = try requiredPose(ctx, selected);
    const duration = try scalarParam(ctx, 0);
    if (!std.math.isFinite(duration) or duration < 0) return error.InvalidParamValue;

    if (!state.initialized) {
        state.initialized = true;
        state.current_state = selected;
        state.last_pose = requested_pose;
        forwardRootMotion(ctx, selected);
        return PinValue{ .pose = requested_pose };
    }

    if (selected != state.current_state) {
        state.outgoing_pose = state.last_pose;
        state.outgoing_input = state.current_state;
        state.current_state = selected;
        state.elapsed_s = 0;
        state.duration_s = duration;
        state.transitioning = duration > 0;
        if (!state.transitioning) {
            state.last_pose = requested_pose;
            forwardRootMotion(ctx, selected);
            return PinValue{ .pose = requested_pose };
        }
    }

    if (!state.transitioning) {
        state.last_pose = requested_pose;
        forwardRootMotion(ctx, selected);
        return PinValue{ .pose = requested_pose };
    }

    state.elapsed_s = @min(state.duration_s, state.elapsed_s + ctx.delta_s);
    const alpha = state.elapsed_s / state.duration_s;
    const result = pose_math.blendPose(state.outgoing_pose, requested_pose, alpha);
    blendRootMotion(ctx, state.outgoing_input, selected, alpha);
    state.last_pose = result;
    if (alpha >= 1) state.transitioning = false;
    return PinValue{ .pose = result };
}

fn validateStateCondition(params: []const graph.ParamValue) node_registry.ValidateError!void {
    const threshold = switch (params[0]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(threshold)) return error.InvalidParamValue;

    for (params[1..]) |param| {
        const state = switch (param) {
            .scalar => |value| value,
            else => return error.InvalidParamValue,
        };
        if (!std.math.isFinite(state) or state < 0 or state > 6 or @trunc(state) != state)
            return error.InvalidParamValue;
    }
}

fn evalStateCondition(ctx: *const NodeContext) NodeError!?PinValue {
    const value = try requiredScalar(ctx.inputs[0] orelse return error.MissingInput);
    const threshold = try scalarParam(ctx, 0);
    const below_state = try scalarParam(ctx, 1);
    const at_or_above_state = try scalarParam(ctx, 2);
    if (!std.math.isFinite(threshold) or
        !std.math.isFinite(below_state) or below_state < 0 or below_state > 6 or @trunc(below_state) != below_state or
        !std.math.isFinite(at_or_above_state) or at_or_above_state < 0 or at_or_above_state > 6 or @trunc(at_or_above_state) != at_or_above_state)
    {
        return error.InvalidParamValue;
    }
    const selected = if (std.math.isFinite(value) and value >= threshold) at_or_above_state else below_state;
    return PinValue{ .scalar = selected };
}

fn validateAnimatorState(params: []const graph.ParamValue) node_registry.ValidateError!void {
    const layer = switch (params[0]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    const state_index = switch (params[1]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(layer) or layer < 0 or layer > 3 or @trunc(layer) != layer) return error.InvalidParamValue;
    if (!std.math.isFinite(state_index) or state_index < 0 or state_index > 6 or @trunc(state_index) != state_index) return error.InvalidParamValue;
}

fn evalAnimatorState(ctx: *const NodeContext) NodeError!?PinValue {
    return PinValue{ .scalar = try scalarParam(ctx, 1) };
}

fn evalSkeletonSetBone(ctx: *const NodeContext) NodeError!?PinValue {
    const base = switch (ctx.inputs[0] orelse return error.MissingInput) {
        .skeleton_pose => |poses| poses,
        else => return error.ValueTypeMismatch,
    };
    const pose = try requiredPose(ctx, 1);
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const target = try targetParam(ctx, 0);
    if (base.len != source.bone_count) return error.ValueTypeMismatch;
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (output.len != base.len) return error.ValueTypeMismatch;
    const bone = source.findBoneByTargetId(target) orelse return error.UnknownPoseTarget;
    @memcpy(output, base);
    output[bone] = pose;
    forwardRootMotion(ctx, if (isRootTarget(ctx, target)) 1 else 0);
    return PinValue{ .skeleton_pose = output };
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

fn validateClipSample(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 4) return error.InvalidParamValue;
    const loop = switch (params[2]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    const speed = switch (params[3]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if ((loop != 0 and loop != 1) or !std.math.isFinite(speed)) return error.InvalidParamValue;
}

/// Playback settings of one `clip_sample` evaluation.
const ClipPlayback = struct {
    looping: bool,
    speed: f32,

    /// Clip time for graph time `time_s`: clamped by `sampleTarget` when not looping, wrapped otherwise.
    /// With the default settings this is graph time unchanged, so the pose is bit-identical to the
    /// original sampler.
    fn localTime(self: ClipPlayback, clip: *const graph.AnimationClip, time_s: f64) f32 {
        if (!self.looping and self.speed == 1) return @floatCast(time_s);
        const t = time_s * @as(f64, self.speed);
        if (!self.looping) return @floatCast(t);
        return @floatCast(wrappedTime(clip.duration_s, t, loopIndex(clip.duration_s, t)));
    }
};

fn clipPlayback(ctx: *const NodeContext) NodeError!ClipPlayback {
    const loop = try scalarParam(ctx, 2);
    const speed = try scalarParam(ctx, 3);
    // `setParam` does not re-run `validateClipSample`, so check the range again.
    if ((loop != 0 and loop != 1) or !std.math.isFinite(speed)) return error.InvalidParamValue;
    return .{ .looping = loop == 1, .speed = speed };
}

/// Loop index `floor(t / duration)` of clip time `t`, clamped so the difference of two indices fits `i32`.
/// Zero for an unusable duration or time.
fn loopIndex(duration_s: f32, t: f64) i32 {
    if (!std.math.isFinite(duration_s) or duration_s <= 0 or !std.math.isFinite(t)) return 0;
    const limit: f64 = 1_073_741_824.0; // 2^30
    return @intFromFloat(std.math.clamp(@floor(t / @as(f64, duration_s)), -limit, limit));
}

/// Clip time `t` wrapped by the loop index `index` (from `loopIndex`), clamped to `[0, duration]` so rounding never
/// leaves the clip. Using the same index for the wrap and for the wrap count keeps the pose and the root delta in step.
fn wrappedTime(duration_s: f32, t: f64, index: i32) f64 {
    if (!std.math.isFinite(duration_s) or duration_s <= 0 or !std.math.isFinite(t)) return 0;
    const d: f64 = duration_s;
    return std.math.clamp(t - @as(f64, @floatFromInt(index)) * d, 0, d);
}

fn samplePose(clip: *const graph.AnimationClip, target: graph.TargetId, time_s: f32) BonePose {
    const sample = clip.sampleTarget(target, time_s);
    return .{ .translation = sample.translation, .rotation = sample.rotation, .scale = sample.scale };
}

/// Root delta of `target` in `clip` between graph times `prev_time_s` and `curr_time_s` (see `CLIP_SAMPLE_ID`).
fn clipRootMotion(
    clip: *const graph.AnimationClip,
    target: graph.TargetId,
    playback: ClipPlayback,
    prev_time_s: f64,
    curr_time_s: f64,
) RootMotionDelta {
    const curr = samplePose(clip, target, playback.localTime(clip, curr_time_s));
    const prev = samplePose(clip, target, playback.localTime(clip, prev_time_s));
    if (!playback.looping) return RootMotionDelta.between(prev, curr, 0, prev, prev);
    const speed: f64 = playback.speed;
    const loop_delta = loopIndex(clip.duration_s, curr_time_s * speed) - loopIndex(clip.duration_s, prev_time_s * speed);
    if (loop_delta == 0) return RootMotionDelta.between(prev, curr, 0, prev, prev);
    const start = samplePose(clip, target, 0);
    const end = samplePose(clip, target, clip.duration_s);
    return RootMotionDelta.between(prev, curr, loop_delta, start, end);
}

fn evalClipSample(ctx: *const NodeContext) NodeError!?PinValue {
    const clip = ctx.clip orelse return error.MissingClipPayload;
    const target = try targetParam(ctx, 1);
    const playback = try clipPlayback(ctx);
    if (ctx.tracksRootMotion() and isRootTarget(ctx, target)) {
        ctx.reportRootMotion(clipRootMotion(clip, target, playback, ctx.time_s - ctx.delta_s, ctx.time_s));
    }
    return PinValue{ .pose = samplePose(clip, target, playback.localTime(clip, ctx.time_s)) };
}

/// Whether `target` is the root bone tracked by this evaluation.
fn isRootTarget(ctx: *const NodeContext, target: graph.TargetId) bool {
    const root = ctx.root_motion_target orelse return false;
    return root == target;
}

/// Reports input `pin`'s root-motion delta unchanged.
fn forwardRootMotion(ctx: *const NodeContext, pin: usize) void {
    if (ctx.tracksRootMotion()) ctx.reportRootMotion(ctx.inputRootMotion(pin));
}

/// Reports the deltas of inputs `a` and `b` blended by `w`, as `pose.blendPose` blends the poses.
fn blendRootMotion(ctx: *const NodeContext, a: usize, b: usize, w: f32) void {
    if (ctx.tracksRootMotion()) ctx.reportRootMotion(RootMotionDelta.blend(ctx.inputRootMotion(a), ctx.inputRootMotion(b), w));
}

/// Reports the root delta of `layers.composeBone(.additive, ...)`: the base delta followed by the layer delta,
/// with the reference delta removed, weighted by `weight` (sanitized as in `composeBone`).
fn layerAdditiveRootMotion(ctx: *const NodeContext, base: usize, layer: usize, reference: usize, weight: f32) void {
    if (!ctx.tracksRootMotion()) return;
    const w: f32 = if (std.math.isFinite(weight)) std.math.clamp(weight, 0.0, 1.0) else 0.0;
    const base_delta = ctx.inputRootMotion(base);
    if (w <= 0) return ctx.reportRootMotion(base_delta);
    const layer_delta = ctx.inputRootMotion(layer);
    const reference_delta = ctx.inputRootMotion(reference);
    const relative: RootMotionDelta = .{
        .translation = .{
            layer_delta.translation[0] - reference_delta.translation[0],
            layer_delta.translation[1] - reference_delta.translation[1],
            layer_delta.translation[2] - reference_delta.translation[2],
        },
        .rotation = pose_math.normalizeQuat(pose_math.quatMul(
            pose_math.normalizeQuat(layer_delta.rotation),
            pose_math.quatInverse(reference_delta.rotation),
        )),
    };
    ctx.reportRootMotion(base_delta.then(relative.weighted(w)));
}

/// Whether the tracked root bone is in the skeleton and the runtime mask of `layer_index` allows it.
fn skeletonLayerAllowsRoot(ctx: *const NodeContext, layer_index: usize) bool {
    const root = ctx.root_motion_target orelse return false;
    const source = ctx.pose_source orelse return false;
    const bone = source.findBoneByTargetId(root) orelse return false;
    return skeletonLayerAllows(ctx, layer_index, bone);
}

fn evalClipEvents(_: *const NodeContext) NodeError!?PinValue {
    return null;
}

fn validateClipEvents(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 2 or std.meta.activeTag(params[0]) != .clip) return error.InvalidParamValue;
    const looping = switch (params[1]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (looping != 0 and looping != 1) return error.InvalidParamValue;
}

fn evalBlend(ctx: *const NodeContext) NodeError!?PinValue {
    const a = try requiredPose(ctx, 0);
    const b = try requiredPose(ctx, 1);
    const weight: f32 = if (ctx.inputs[2]) |value| try requiredScalar(value) else try scalarParam(ctx, 0);
    blendRootMotion(ctx, 0, 1, weight);
    return PinValue{ .pose = pose_math.blendPose(a, b, weight) };
}

fn evalAdditive(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredPose(ctx, 0);
    const additive = try requiredPose(ctx, 1);
    const weight: f32 = if (ctx.inputs[2]) |value| try requiredScalar(value) else try scalarParam(ctx, 0);
    if (ctx.tracksRootMotion()) ctx.reportRootMotion(additiveRootMotion(base, ctx.inputRootMotion(0), ctx.inputRootMotion(1), weight));
    return PinValue{ .pose = additivePose(base, additive, weight) };
}

/// Weight of a layer node: the `weight` pin at `pin` when connected, otherwise `default_weight`. Sanitizing happens in
/// `layers.composeBone`, so a NaN pin value is treated as 0 there.
fn layerWeight(ctx: *const NodeContext, pin: usize) NodeError!f32 {
    return if (ctx.inputs[pin]) |value| try requiredScalar(value) else try scalarParam(ctx, 0);
}

fn evalLayerOverride(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredPose(ctx, 0);
    const layer_pose = try requiredPose(ctx, 1);
    const weight = try layerWeight(ctx, 2);
    blendRootMotion(ctx, 0, 1, weight);
    // The reference pose is not read in override mode, so the base stands in for it.
    return PinValue{ .pose = layers.composeBone(.override, base, layer_pose, base, weight) };
}

fn evalLayerAdditive(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredPose(ctx, 0);
    const layer_pose = try requiredPose(ctx, 1);
    const reference = try requiredPose(ctx, 2);
    const weight = try layerWeight(ctx, 3);
    layerAdditiveRootMotion(ctx, 0, 1, 2, weight);
    return PinValue{ .pose = layers.composeBone(.additive, base, layer_pose, reference, weight) };
}

fn validateSkeletonLayer(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 2) return error.InvalidParamValue;
    const weight = switch (params[0]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    const layer_index = switch (params[1]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(weight)) return error.InvalidParamValue;
    if (!std.math.isFinite(layer_index) or layer_index < 0 or layer_index >= 4 or @trunc(layer_index) != layer_index) {
        return error.InvalidParamValue;
    }
}

fn requiredSkeleton(ctx: *const NodeContext, index: usize) NodeError![]const BonePose {
    return switch (ctx.inputs[index] orelse return error.MissingInput) {
        .skeleton_pose => |poses| poses,
        else => error.ValueTypeMismatch,
    };
}

fn skeletonLayerConfig(ctx: *const NodeContext, weight_pin: usize) NodeError!struct { weight: f32, layer_index: usize } {
    const weight = if (ctx.inputs[weight_pin]) |value| try requiredScalar(value) else try scalarParam(ctx, 0);
    const raw_layer = try scalarParam(ctx, 1);
    if (!std.math.isFinite(raw_layer) or raw_layer < 0 or raw_layer >= 4 or @trunc(raw_layer) != raw_layer) {
        return error.InvalidParamValue;
    }
    return .{ .weight = weight, .layer_index = @intFromFloat(raw_layer) };
}

fn skeletonLayerAllows(ctx: *const NodeContext, layer_index: usize, bone_index: usize) bool {
    const source = ctx.pose_source orelse return false;
    if (bone_index >= source.target_ids.len) return false;
    const mask = ctx.runtime_masks[layer_index] orelse return true;
    return mask.allows(source.target_ids[bone_index]);
}

fn evalSkeletonLayerOverride(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredSkeleton(ctx, 0);
    const layer_pose = try requiredSkeleton(ctx, 1);
    const config = try skeletonLayerConfig(ctx, 2);
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (base.len != source.bone_count or layer_pose.len != base.len or output.len != base.len) return error.ValueTypeMismatch;
    for (base, layer_pose, 0..) |base_bone, layer_bone, index| {
        output[index] = if (skeletonLayerAllows(ctx, config.layer_index, index))
            layers.composeBone(.override, base_bone, layer_bone, base_bone, config.weight)
        else
            base_bone;
    }
    if (skeletonLayerAllowsRoot(ctx, config.layer_index)) blendRootMotion(ctx, 0, 1, config.weight) else forwardRootMotion(ctx, 0);
    return PinValue{ .skeleton_pose = output };
}

fn evalSkeletonLayerAdditive(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredSkeleton(ctx, 0);
    const layer_pose = try requiredSkeleton(ctx, 1);
    const reference = try requiredSkeleton(ctx, 2);
    const config = try skeletonLayerConfig(ctx, 3);
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (base.len != source.bone_count or layer_pose.len != base.len or reference.len != base.len or output.len != base.len) {
        return error.ValueTypeMismatch;
    }
    for (base, layer_pose, reference, 0..) |base_bone, layer_bone, reference_bone, index| {
        output[index] = if (skeletonLayerAllows(ctx, config.layer_index, index))
            layers.composeBone(.additive, base_bone, layer_bone, reference_bone, config.weight)
        else
            base_bone;
    }
    if (skeletonLayerAllowsRoot(ctx, config.layer_index)) layerAdditiveRootMotion(ctx, 0, 1, 2, config.weight) else forwardRootMotion(ctx, 0);
    return PinValue{ .skeleton_pose = output };
}

fn validateSkeletonMaskOverride(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 2 or std.meta.activeTag(params[0]) != .target) return error.InvalidParamValue;
    const weight = switch (params[1]) {
        .scalar => |value| value,
        else => return error.InvalidParamValue,
    };
    if (!std.math.isFinite(weight)) return error.InvalidParamValue;
}

fn evalSkeletonMaskOverride(ctx: *const NodeContext) NodeError!?PinValue {
    const base = try requiredSkeleton(ctx, 0);
    const layer_pose = try requiredSkeleton(ctx, 1);
    const weight = if (ctx.inputs[2]) |value| try requiredScalar(value) else try scalarParam(ctx, 1);
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const target = try targetParam(ctx, 0);
    const bone = source.findBoneByTargetId(target) orelse return error.UnknownPoseTarget;
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (base.len != source.bone_count or layer_pose.len != base.len or output.len != base.len) return error.ValueTypeMismatch;
    const base_bone = base[bone];
    const layer_bone = layer_pose[bone];
    for (base, output) |base_value, *dst| dst.* = base_value;
    output[bone] = layers.composeBone(.override, base_bone, layer_bone, base_bone, weight);
    if (isRootTarget(ctx, target)) blendRootMotion(ctx, 0, 1, weight) else forwardRootMotion(ctx, 0);
    return PinValue{ .skeleton_pose = output };
}

fn evalBlendSpace1D(ctx: *const NodeContext) NodeError!?PinValue {
    const a = try requiredPose(ctx, 0);
    const b = try requiredPose(ctx, 1);
    const p = try requiredScalar(ctx.inputs[2] orelse return error.MissingInput);
    const t0 = try scalarParam(ctx, 0);
    const t1 = try scalarParam(ctx, 1);
    const w = blendSpaceWeight(p, t0, t1);
    blendRootMotion(ctx, 0, 1, w);
    return PinValue{ .pose = blendSpacePose(a, b, w) };
}

/// Compile-time check of the `BLEND_SPACE_1D_ID` thresholds. Ordering is checked first, so `t0 > t1` is reported
/// as unsorted; then the span `t1 - t0` must be finite, which also rejects NaN and infinite thresholds.
fn validateBlendSpace1D(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 2) return error.InvalidParamValue;
    const t0 = switch (params[0]) {
        .scalar => |v| v,
        else => return error.InvalidParamValue,
    };
    const t1 = switch (params[1]) {
        .scalar => |v| v,
        else => return error.InvalidParamValue,
    };
    if (t0 > t1) return error.UnsortedThresholds;
    if (!std.math.isFinite(t1 - t0)) return error.InvalidParamValue;
}

/// Weight of pose `b` for the scalar `p` between thresholds `t0` and `t1`: `clamp((p - t0) / (t1 - t0), 0, 1)`.
/// A degenerate interval (`t1 == t0`) gives 0, and a NaN `p` gives 0. Thresholds are finite and ordered (see
/// `validateBlendSpace1D`), so the quotient is never a NaN except through a NaN `p`.
fn blendSpaceWeight(p: f32, t0: f32, t1: f32) f32 {
    const span = t1 - t0;
    if (span == 0) return 0;
    const raw = (p - t0) / span;
    if (std.math.isNan(raw)) return 0;
    return std.math.clamp(raw, 0.0, 1.0);
}

/// Blends `a` towards `b` by `w`. The endpoints return the input poses unchanged, so `w == 0` is exactly `a`
/// and `w == 1` is exactly `b`; `blendPose` would only approximate them through quaternion normalization.
fn blendSpacePose(a: BonePose, b: BonePose, w: f32) BonePose {
    if (w == 0) return a;
    if (w == 1) return b;
    return pose_math.blendPose(a, b, w);
}

/// A sample is absent when both of its coordinates are NaN (see `BLEND_SPACE_2D_ID`).
fn isAbsentSample(x: f32, y: f32) bool {
    return std.math.isNan(x) and std.math.isNan(y);
}

/// Builds the present samples in declaration order, with `clip_id` set to the compact index so each contributor
/// maps back to its pin, then calls `blend_space.BlendSpace2D.evaluate` and blends the contributing poses.
/// Does not allocate: the sample list and the contributor poses live on the stack.
fn evalBlendSpace2D(ctx: *const NodeContext) NodeError!?PinValue {
    var samples: [BLEND_SPACE_2D_SAMPLES]blend_space.Sample2D = undefined;
    var pin_of: [BLEND_SPACE_2D_SAMPLES]usize = undefined;
    var present: usize = 0;
    for (0..BLEND_SPACE_2D_SAMPLES) |i| {
        const sx = try scalarParam(ctx, 2 * i);
        const sy = try scalarParam(ctx, 2 * i + 1);
        if (isAbsentSample(sx, sy)) continue;
        samples[present] = .{ .x = sx, .y = sy, .clip_id = @intCast(present) };
        pin_of[present] = i;
        present += 1;
    }
    // `validateBlendSpace2D` rejects a layout without samples, so this is unreachable for compiled plans.
    if (present == 0) return error.MissingInput;

    const x = try requiredScalar(ctx.inputs[4] orelse return error.MissingInput);
    const y = try requiredScalar(ctx.inputs[5] orelse return error.MissingInput);
    const space: blend_space.BlendSpace2D = .{ .samples = samples[0..present] };
    const result = space.evaluate(x, y);

    var poses: [blend_space.BlendResult2D.MAX_CONTRIBUTORS]BonePose = undefined;
    for (0..result.count) |k| {
        poses[k] = try requiredPose(ctx, pin_of[@intCast(result.clips[k].clip_id)]);
    }
    if (ctx.tracksRootMotion()) {
        // Mirrors `BlendResult2D.blendPoses` over the contributors' deltas.
        var delta = RootMotionDelta.zero;
        if (result.count > 0) {
            delta = ctx.inputRootMotion(pin_of[@intCast(result.clips[0].clip_id)]);
            var running: f32 = result.clips[0].weight;
            for (1..result.count) |k| {
                const w = result.clips[k].weight;
                if (w <= 0.0) continue;
                const next_total = running + w;
                if (next_total > 0.0) {
                    delta = RootMotionDelta.blend(delta, ctx.inputRootMotion(pin_of[@intCast(result.clips[k].clip_id)]), w / next_total);
                }
                running = next_total;
            }
        }
        ctx.reportRootMotion(delta);
    }
    return PinValue{ .pose = result.blendPoses(poses[0..result.count]) };
}

/// Compile-time check of the `BLEND_SPACE_2D_ID` layout: every sample is absent (both NaN) or present (both finite),
/// and at least one sample is present. Pure: it inspects the parameters only.
fn validateBlendSpace2D(params: []const graph.ParamValue) node_registry.ValidateError!void {
    if (params.len != 2 * BLEND_SPACE_2D_SAMPLES) return error.InvalidParamValue;
    var present: usize = 0;
    for (0..BLEND_SPACE_2D_SAMPLES) |i| {
        const sx = switch (params[2 * i]) {
            .scalar => |v| v,
            else => return error.InvalidParamValue,
        };
        const sy = switch (params[2 * i + 1]) {
            .scalar => |v| v,
            else => return error.InvalidParamValue,
        };
        if (isAbsentSample(sx, sy)) continue;
        if (!std.math.isFinite(sx) or !std.math.isFinite(sy)) return error.InvalidParamValue;
        present += 1;
    }
    if (present == 0) return error.InvalidParamValue;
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

fn evalAnimatorSkeleton(ctx: *const NodeContext) NodeError!?PinValue {
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    // The evaluator provides the region whenever a pose source is present, sized to its bone count.
    const out = ctx.skeleton_out orelse return error.MissingPoseSource;
    std.debug.assert(out.len == source.bone_count);
    for (out, 0..) |*dst, bone| dst.* = source.getPose(bone);
    return PinValue{ .skeleton_pose = out };
}

/// Composes `additive`, scaled by `weight`, onto `base`. The formula is documented on `ADDITIVE_ID`.
/// Does not allocate. Pure: the same inputs always give the same bits.
fn additivePose(base: BonePose, additive: BonePose, weight: f32) BonePose {
    const w: f32 = if (std.math.isFinite(weight)) std.math.clamp(weight, 0.0, 1.0) else 0.0;
    if (w == 0.0) return base;

    const base_r = pose_math.normalizeQuat(base.rotation);
    const delta_r = pose_math.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, pose_math.normalizeQuat(additive.rotation), w);
    const scaled_t = [3]f32{
        base.scale[0] * (w * additive.translation[0]),
        base.scale[1] * (w * additive.translation[1]),
        base.scale[2] * (w * additive.translation[2]),
    };
    const moved = rotateVector(base_r, scaled_t);
    return .{
        .translation = .{
            base.translation[0] + moved[0],
            base.translation[1] + moved[1],
            base.translation[2] + moved[2],
        },
        .rotation = pose_math.normalizeQuat(pose_math.quatMul(base_r, delta_r)),
        .scale = .{
            base.scale[0] * ((1.0 - w) + w * additive.scale[0]),
            base.scale[1] * ((1.0 - w) + w * additive.scale[1]),
            base.scale[2] * ((1.0 - w) + w * additive.scale[2]),
        },
    };
}

/// Root delta of `additivePose(base, additive, weight)`: `base_delta` followed by `additive_delta` weighted by
/// the sanitized weight, its translation rotated and scaled by the current `base` pose as the pose formula does.
fn additiveRootMotion(base: BonePose, base_delta: RootMotionDelta, additive_delta: RootMotionDelta, weight: f32) RootMotionDelta {
    const w: f32 = if (std.math.isFinite(weight)) std.math.clamp(weight, 0.0, 1.0) else 0.0;
    if (w == 0.0) return base_delta;
    const scaled_t = [3]f32{
        base.scale[0] * (w * additive_delta.translation[0]),
        base.scale[1] * (w * additive_delta.translation[1]),
        base.scale[2] * (w * additive_delta.translation[2]),
    };
    const weighted: RootMotionDelta = .{
        .translation = rotateVector(pose_math.normalizeQuat(base.rotation), scaled_t),
        .rotation = pose_math.slerpShortestPath(.{ 0.0, 0.0, 0.0, 1.0 }, pose_math.normalizeQuat(additive_delta.rotation), w),
    };
    return base_delta.then(weighted);
}

/// Rotates `v` by the unit quaternion `q` in `(x, y, z, w)` layout, as `v + 2w(u x v) + 2u x (u x v)` with `u = q.xyz`.
fn rotateVector(q: [4]f32, v: [3]f32) [3]f32 {
    const t = [3]f32{
        2.0 * (q[1] * v[2] - q[2] * v[1]),
        2.0 * (q[2] * v[0] - q[0] * v[2]),
        2.0 * (q[0] * v[1] - q[1] * v[0]),
    };
    return .{
        v[0] + q[3] * t[0] + (q[1] * t[2] - q[2] * t[1]),
        v[1] + q[3] * t[1] + (q[2] * t[0] - q[0] * t[2]),
        v[2] + q[3] * t[2] + (q[0] * t[1] - q[1] * t[0]),
    };
}
