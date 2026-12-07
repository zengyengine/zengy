//! Animation layers for override and additive masked state-machine blending.

const player = @import("player.zig");
const state_machine = @import("state_machine.zig");

/// How an `AnimationLayer` combines its output with lower layers.
pub const LayerBlendMode = enum {
    override,
    additive,
};

/// Single animation layer driving an independent `StateMachineRuntime` with optional bone masking.
pub const AnimationLayer = struct {
    id: u32 = 0,
    name: []const u8 = "",
    weight: f32 = 1.0,
    blend_mode: LayerBlendMode = .override,
    mask: ?player.AnimationMask = null,
    state_machine: state_machine.StateMachineRuntime = .{},
};
