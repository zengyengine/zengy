//! Animation layers for override and additive masked state-machine blending.

const std = @import("std");
const player = @import("player.zig");
const pose = @import("pose.zig");
const state_machine = @import("state_machine.zig");

/// How an `AnimationLayer` combines its output with lower layers.
pub const LayerBlendMode = enum {
    override,
    additive,
};

/// Composes one bone of a layer onto the bone below it. This is the per-bone rule the Animator applies for every
/// layer above the first one, and the graph layer nodes (`graph/builtins.zig`) call it too, so both paths agree.
///
/// `weight` is sanitized first: a non-finite weight is `0`, and any value is clamped to `[0, 1]`. A weight of `0`
/// returns `base` bit for bit. `.override` blends `base` towards `layer_pose` by the weight (`pose.blendPose`).
/// `.additive` adds the difference between `layer_pose` and `reference` onto `base` (`pose.addPose`); `reference` is
/// read only for this mode. Pure and allocation-free.
pub fn composeBone(
    mode: LayerBlendMode,
    base: pose.BonePose,
    layer_pose: pose.BonePose,
    reference: pose.BonePose,
    weight: f32,
) pose.BonePose {
    const w: f32 = if (std.math.isFinite(weight)) std.math.clamp(weight, 0.0, 1.0) else 0.0;
    if (w <= 0.0) return base;
    return switch (mode) {
        .override => pose.blendPose(base, layer_pose, w),
        .additive => pose.addPose(base, layer_pose, reference, w),
    };
}

/// Single animation layer driving an independent `StateMachineRuntime` with optional bone masking.
pub const AnimationLayer = struct {
    id: u32 = 0,
    name: []const u8 = "",
    weight: f32 = 1.0,
    blend_mode: LayerBlendMode = .override,
    mask: ?player.AnimationMask = null,
    state_machine: state_machine.StateMachineRuntime = .{},
};
