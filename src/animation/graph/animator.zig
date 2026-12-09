//! Integration of compiled animation graphs with the `Animator` component (A08.3).
//!
//! The graph is an extra pose producer, not a second Animator. An Animator keeps owning its
//! whole-skeleton pose (`AnimationService.getAnimatorPose`). This module lets a graph read one bone of
//! that pose (`builtin.animator_pose`), and lets a graph result overwrite one bone of a pose the caller
//! owns. Graph pins carry one bone each, so both directions address a bone by `TargetId`.
//!
//! Ownership and lifetime:
//! - `animatorPoseSource` returns a pointer borrowed from the animation service. It stays valid until the
//!   next Animator advance or until the Animator runtime is removed. Do not keep it across frames, and do
//!   not free or write through it.
//! - The output pose is caller-owned. Create it once with `initOutputPose` and reuse it every frame.
//!   `evaluateForAnimator` copies into it without resizing, so it never allocates in steady state.
//! - The result is transient. It is not written back into the Animator's pose or into `LocalTransform3D`.
//!   The caller decides what consumes it.
//!
//! Schedule: call `evaluateForAnimator` after the Animator advance system of the frame and before any
//! code that reads the output pose. Evaluate each graph at most once per entity per frame.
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

/// Errors returned by `evaluateForAnimator`. Checks that fail before evaluation leave graph time unchanged.
pub const EvaluateError = graph_instance.InstanceError || OutputError || error{
    /// `out` does not have the same bone count as the source pose. Create `out` with `initOutputPose`.
    PoseSizeMismatch,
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
/// Errors: `OutputTypeMismatch` when `value` is not a pose, `UnknownPoseTarget` when `dst` has no such bone.
pub fn writeBonePose(dst: *pose_mod.PoseBuffer, target: graph.TargetId, value: graph.PinValue) OutputError!void {
    const pose = switch (value) {
        .pose => |p| p,
        .scalar => return error.OutputTypeMismatch,
    };
    const bone = dst.findBoneByTargetId(target) orelse return error.UnknownPoseTarget;
    dst.setPose(bone, pose);
}

/// Evaluates `instance` once for an Animator, then writes the result into bone `output_target` of `out`.
///
/// `out` first receives a full copy of `source`, so every other bone keeps the Animator's value. The graph
/// is evaluated only after all checks pass, so a rejected call does not advance graph time. `source` is
/// borrowed for this call (see `animatorPoseSource`). Does not allocate when `out` was created by
/// `initOutputPose` from a pose with the same bones.
/// Errors: `OutputTypeMismatch` when the plan's output is not a pose, `UnknownPoseTarget` when `source` has
/// no bone `output_target`, `PoseSizeMismatch` when `out` has a different bone count, plus
/// `GraphInstance.evaluateWithPose` errors (`InvalidDelta`, `ReleasedAsset` and evaluator node errors).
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

/// Copies every bone of `src` into `dst`, including rest poses, target ids and written flags.
/// The caller guarantees equal bone counts. Does not allocate.
fn copyPoseInto(dst: *pose_mod.PoseBuffer, src: *const pose_mod.PoseBuffer) void {
    const n = src.bone_count;
    @memcpy(dst.poses[0..n], src.poses[0..n]);
    @memcpy(dst.rest_poses[0..n], src.rest_poses[0..n]);
    @memcpy(dst.target_ids[0..n], src.target_ids[0..n]);
    @memcpy(dst.written[0..n], src.written[0..n]);
}
