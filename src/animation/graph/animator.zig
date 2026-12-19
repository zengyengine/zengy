//! Integration of compiled animation graphs with the `Animator` component (A08.3).
//!
//! The graph is an extra pose producer, not a second Animator. An Animator keeps owning its
//! whole-skeleton pose (`AnimationService.getAnimatorPose`). This module lets a graph read one bone of
//! that pose (`builtin.animator_pose`) or the whole pose (`builtin.animator_skeleton`), and lets a graph
//! result overwrite the caller's pose buffer. Bone pins carry one bone and address it by `TargetId`
//! (`evaluateForAnimator`). A skeleton pin carries every bone, and `evaluateSkeletonForAnimator` writes all
//! of them, so a graph whose output is a skeleton pose replaces the whole buffer.
//!
//! Ownership and lifetime:
//! - `animatorPoseSource` returns a pointer borrowed from the animation service. It stays valid until the
//!   next Animator advance or until the Animator runtime is removed. Do not keep it across frames, and do
//!   not free or write through it.
//! - The output pose is caller-owned. Create it once with `initOutputPose` and reuse it every frame.
//!   Both evaluate functions copy into it without resizing. The first skeleton evaluation of a graph may
//!   allocate the evaluator's skeleton storage (warm-up); later ones do not, unless the bone count grows.
//! - `evaluateForAnimator` and `evaluateSkeletonForAnimator` write into caller-owned output. The optional
//!   `Animator.graph_handle` path instead runs a registered skeleton graph inside the normal advance system,
//!   replacing the runtime pose that `animatorApplySystem` later writes to `LocalTransform3D`.
//!
//! Schedule: manual evaluate functions run after Animator advance and before consumers read the output. Registered
//! graph handles are evaluated once by `animatorAdvanceSystem`; use either the automatic handle or a manual helper
//! for a given Animator in a frame.
//!
//! Root motion. If an automatic graph Animator has `root_bone_target` set (and that bone is bound), the advance system
//! sets `GraphInstance.root_motion_target` to it before evaluating the graph. Every node that samples a clip for that
//! bone then reports its own loop-aware delta for the frame (`builtin.clip_sample`: `prev -> end` plus `start -> curr`
//! per forward wrap, the mirror image in reverse, `curr - prev` for a clamped clip), and the graph combines the deltas
//! with the same weights it uses for poses (see `graph_builtins` and the contract in `node_registry`). The combined
//! delta of the graph result (`GraphInstance.root_motion`) is accumulated once into `Animator.root_motion`, after the
//! controller delta (translations add; the rotation is applied as `graph * controller`), and the sampled root
//! displacement is cleared from the final pose before `animatorApplySystem` writes transforms. The final root pose is
//! never differenced, so a looping clip inside the graph never makes the root jump back at a wrap. Nodes that sample
//! no clip contribute zero; Animator sources carry zero because the controller's own root motion is already extracted
//! from layer 0 and cleared from the pose they read. A custom node contributes only what it reports through
//! `NodeContext.reportRootMotion`; one that reports nothing contributes zero and also stops its inputs' deltas.
//! Manual graph helpers never write `Animator.root_motion`; a caller that wants the graph delta sets
//! `GraphInstance.root_motion_target` and reads `GraphInstance.root_motion` after evaluating.
//!
//! Thread safety: not thread-safe. Every function here reads or writes the animation service and the
//! world, so call them from the thread that runs the Animator systems.

const std = @import("std");
const engine = @import("engine");
const assets_mod = @import("../assets.zig");
const systems = @import("../systems.zig");
const pose_mod = @import("../pose.zig");
const graph = @import("graph.zig");
const graph_instance = @import("instance.zig");

/// Errors returned by `animatorPoseSource`. Each one leaves the Animator and its runtime unchanged.
pub const PoseSourceError = error{
    /// The entity has no `Animator` component.
    NoAnimator,
    /// The Animator is disabled, so its pose is no longer updated and must not feed a graph.
    AnimatorDisabled,
    /// The Animator's `controller_id` does not name a registered controller.
    AnimatorWithoutController,
    /// The Animator has not been advanced yet, so no pose exists.
    AnimatorNotEvaluated,
    /// The controller has no state machine, so no clip drives the Animator and its pose is the rest pose.
    AnimatorWithoutClip,
};

/// Errors returned by `writeBonePose`.
pub const OutputError = error{
    /// The graph result is not a pose, for example a scalar output pin.
    OutputTypeMismatch,
    /// The destination pose has no bone for the requested target.
    UnknownPoseTarget,
};

/// Errors returned by `evaluateForAnimator` and `evaluateSkeletonForAnimator`. A failed call leaves graph time
/// unchanged, with one exception: a node result whose pin type does not match the plan output (a node that breaks
/// its declared pin type) is rejected after evaluation, so graph time has already advanced.
pub const EvaluateError = graph_instance.InstanceError || OutputError || error{
    /// `out` does not have the same bone count as the source pose. Create `out` with `initOutputPose`.
    PoseSizeMismatch,
};

/// Errors from applying a whole-skeleton graph result to the existing Animator runtime pose.
pub const ApplyToAnimatorError = EvaluateError || PoseSourceError || error{
    /// The Animator has no runtime yet, or its working buffers do not match its evaluated pose.
    AnimatorRuntimeUnavailable,
};

/// Returns the pose of `entity`'s Animator for use as a graph input.
///
/// The pointer is borrowed from `svc` and is valid until the next Animator advance or until the Animator
/// runtime is removed. The Animator is only read. Does not allocate.
/// Errors: `PoseSourceError`, checked in the order listed there.
pub fn animatorPoseSource(
    svc: *const systems.AnimationService,
    world: *const engine.World,
    entity: engine.EntityHandle,
) PoseSourceError!*const pose_mod.PoseBuffer {
    const anim = world.getConst(entity, assets_mod.Animator) orelse return error.NoAnimator;
    if (!anim.enabled) return error.AnimatorDisabled;
    if (svc.getController(anim.controller_id) == null) return error.AnimatorWithoutController;
    const pose = svc.getAnimatorPose(entity) orelse return error.AnimatorNotEvaluated;
    if (anim.layer_count == 0) return error.AnimatorWithoutClip;
    return pose;
}

/// Creates a caller-owned output pose with the same bones and values as `source`.
///
/// The caller frees the result with `PoseBuffer.deinit`. Errors: `error.OutOfMemory` (and
/// `error.MissingAllocator`, which `PoseBuffer.init` can report but this call never triggers).
pub fn initOutputPose(allocator: std.mem.Allocator, source: *const pose_mod.PoseBuffer) !pose_mod.PoseBuffer {
    var out = try pose_mod.PoseBuffer.init(allocator, source.bone_count);
    errdefer out.deinit();
    copyPoseInto(&out, source);
    return out;
}

/// Writes the graph result `value` into bone `target` of `dst` and marks that bone as written.
/// Other bones are unchanged. Does not allocate.
/// Errors: `OutputTypeMismatch` when `value` is not a bone pose, `UnknownPoseTarget` when `dst` has no such bone.
pub fn writeBonePose(dst: *pose_mod.PoseBuffer, target: graph.TargetId, value: graph.PinValue) OutputError!void {
    const pose = switch (value) {
        .pose => |p| p,
        .scalar, .skeleton_pose => return error.OutputTypeMismatch,
    };
    const bone = dst.findBoneByTargetId(target) orelse return error.UnknownPoseTarget;
    dst.setPose(bone, pose);
}

/// Evaluates `instance` once for an Animator, then writes the result into bone `output_target` of `out`.
///
/// `out` first receives a full copy of `source`, so every other bone keeps the Animator's value. The graph
/// is evaluated only after all checks pass, so a rejected call does not advance graph time. `source` is
/// borrowed for this call (see `animatorPoseSource`). Does not allocate when `out` was created by
/// `initOutputPose` from a pose with the same bones, after the instance has warmed up.
/// Errors: `OutputTypeMismatch` when the plan's output is not a bone pose (a skeleton plan needs
/// `evaluateSkeletonForAnimator`), `UnknownPoseTarget` when `source` has no bone `output_target`,
/// `PoseSizeMismatch` when `out` has a different bone count, plus `GraphInstance.evaluateWithPose` errors
/// (`InvalidDelta`, `ReleasedAsset`, `OutOfMemory` and evaluator node errors).
pub fn evaluateForAnimator(
    instance: *graph_instance.GraphInstance,
    source: *const pose_mod.PoseBuffer,
    output_target: graph.TargetId,
    out: *pose_mod.PoseBuffer,
    delta_s: f32,
) EvaluateError!void {
    if (instance.plan.output_type != .pose) return error.OutputTypeMismatch;
    if (source.findBoneByTargetId(output_target) == null) return error.UnknownPoseTarget;
    if (out.bone_count != source.bone_count) return error.PoseSizeMismatch;
    const value = try instance.evaluateWithPose(delta_s, source);
    copyPoseInto(out, source);
    try writeBonePose(out, output_target, value);
}

/// Evaluates `instance` once for an Animator whose output is a skeleton pose, then overwrites every bone of `out`
/// with the result. Each bone of `out` is marked as written. `out` first receives a full copy of `source`, which
/// keeps its rest poses and target IDs.
///
/// Checks run before evaluation, so a rejected call leaves `out` and graph time unchanged. `out` must have the
/// same bone count as `source`; a different count is `PoseSizeMismatch`, and no bone is written. `source` is
/// borrowed for this call (see `animatorPoseSource`). Does not allocate after warm-up when `out` was created by
/// `initOutputPose` from a pose with the same bones.
/// Errors: `OutputTypeMismatch` when the plan's output is not a skeleton pose, `PoseSizeMismatch` as above, plus
/// `GraphInstance.evaluateWithPose` errors (`InvalidDelta`, `ReleasedAsset`, `MissingPoseSource`, `OutOfMemory`
/// and evaluator node errors).
pub fn evaluateSkeletonForAnimator(
    instance: *graph_instance.GraphInstance,
    source: *const pose_mod.PoseBuffer,
    out: *pose_mod.PoseBuffer,
    delta_s: f32,
) EvaluateError!void {
    if (instance.plan.output_type != .skeleton_pose) return error.OutputTypeMismatch;
    if (out.bone_count != source.bone_count) return error.PoseSizeMismatch;
    const value = try instance.evaluateWithPose(delta_s, source);
    const poses = switch (value) {
        .skeleton_pose => |p| p,
        .scalar, .pose => return error.OutputTypeMismatch,
    };
    // Re-check the size of the value before any write, so a mismatch can never leave `out` half overwritten.
    if (poses.len != out.bone_count) return error.PoseSizeMismatch;
    copyPoseInto(out, source);
    for (poses, 0..) |pose, bone| out.setPose(bone, pose);
}

/// Evaluates a skeleton-output graph against `entity`'s current Animator pose and replaces that Animator runtime pose
/// with the graph result. This feeds the existing `animatorApplySystem`, so schedule this call after
/// `animatorAdvanceSystem` and before `animatorApplySystem` to write the graph pose to `LocalTransform3D` that frame.
/// The Animator must already have an enabled controller with an evaluated state-machine pose. The graph is evaluated
/// exactly once and `Animator.root_motion` is left unchanged; this function does not apply root motion (the graph's own
/// delta is still available in `GraphInstance.root_motion` when the caller set `root_motion_target`).
/// The instance remains caller-owned. The Animator output buffer is reused without allocation; a skeleton graph may
/// still grow its own evaluator storage on the first call, as documented by `GraphInstance.evaluateWithPose`.
/// Use this manual path only when `Animator.graph_handle` is null; a registered handle is already evaluated by the
/// normal Animator advance system.
/// Errors: `PoseSourceError`, `AnimatorRuntimeUnavailable`, `OutputTypeMismatch`, pose-size errors and graph evaluator
/// errors (`InvalidDelta`, `ReleasedAsset`, `MissingPoseSource`, `OutOfMemory`, or node callback errors).
pub fn evaluateGraphIntoAnimator(
    instance: *graph_instance.GraphInstance,
    svc: *systems.AnimationService,
    world: *const engine.World,
    entity: engine.EntityHandle,
    delta_s: f32,
) ApplyToAnimatorError!void {
    const source = try animatorPoseSource(svc, world, entity);
    const runtime = svc.getAnimatorRuntimeMut(entity) orelse return error.AnimatorRuntimeUnavailable;
    if (runtime.pose_buffer.bone_count != source.bone_count or
        runtime.blend_pose_a.bone_count != source.bone_count)
    {
        return error.AnimatorRuntimeUnavailable;
    }
    try evaluateSkeletonForAnimator(instance, source, &runtime.blend_pose_a, delta_s);
    // Buffer sizes were checked above, so this copy cannot allocate or fail.
    runtime.pose_buffer.copyFrom(&runtime.blend_pose_a) catch unreachable;
}

/// Copies every bone of `src` into `dst`, including rest poses, target ids, hierarchy and written flags.
/// The caller guarantees equal bone counts. Does not allocate.
fn copyPoseInto(dst: *pose_mod.PoseBuffer, src: *const pose_mod.PoseBuffer) void {
    const n = src.bone_count;
    @memcpy(dst.poses[0..n], src.poses[0..n]);
    @memcpy(dst.rest_poses[0..n], src.rest_poses[0..n]);
    @memcpy(dst.target_ids[0..n], src.target_ids[0..n]);
    @memcpy(dst.parent_indices[0..n], src.parent_indices[0..n]);
    @memcpy(dst.written[0..n], src.written[0..n]);
    @memcpy(dst.parent_info_known[0..n], src.parent_info_known[0..n]);
}
