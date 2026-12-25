//! Animation controller asset schema, validation, and `Animator` ECS component.

const std = @import("std");
const engine = @import("engine");
const clip = @import("clip.zig");
const parameters = @import("parameters.zig");
const state_machine = @import("state_machine.zig");
const blend_space = @import("blend_space.zig");
const layers = @import("layers.zig");
const root_motion = @import("root_motion.zig");

/// Validation errors returned by `AnimationControllerAsset.validate`.
pub const ControllerValidationError = error{
    EmptyControllerName,
    EmptyParameterName,
    ParameterNameTooLong,
    DuplicateParameterId,
    DuplicateParameterName,
    InvalidParameterReference,
    IncompatibleParameterType,
    ParameterCapacityExceeded,
    LayerCapacityExceeded,
    InvalidBlendSpaceReference,
    DuplicateBlendSpaceId,
    EmptyBlendSpace,
    UnsortedBlendSpaceSamples,
    InvalidClipReference,
} || state_machine.ValidationError;

/// Authorable animation controller asset bundling parameters, state machines, and blend spaces.
pub const AnimationControllerAsset = struct {
    name: []const u8 = "",
    version: u32 = 1,
    parameters: []const parameters.ParameterDef = &.{},
    state_machines: []const state_machine.AnimationStateMachine = &.{},
    blend_spaces_1d: []const blend_space.BlendSpace1D = &.{},
    blend_spaces_2d: []const blend_space.BlendSpace2D = &.{},

    fn findParameter(self: *const AnimationControllerAsset, id: u32) ?parameters.ParameterDef {
        for (self.parameters) |p| {
            if (p.id == id) return p;
        }
        return null;
    }

    fn hasBlendSpace1D(self: *const AnimationControllerAsset, id: u32) bool {
        for (self.blend_spaces_1d) |bs| {
            if (bs.id == id) return true;
        }
        return false;
    }

    fn hasBlendSpace2D(self: *const AnimationControllerAsset, id: u32) bool {
        for (self.blend_spaces_2d) |bs| {
            if (bs.id == id) return true;
        }
        return false;
    }

    fn isClipValid(clip_id: u64, valid_clip_ids: ?[]const u64) bool {
        if (clip_id == 0) return false;
        const list = valid_clip_ids orelse return true;
        for (list) |cid| {
            if (cid == clip_id) return true;
        }
        return false;
    }

    fn validateCondition(self: *const AnimationControllerAsset, cond: state_machine.TransitionCondition) ControllerValidationError!void {
        const param = self.findParameter(cond.param_id) orelse return error.InvalidParameterReference;
        const ptype = param.default_value.paramType();
        const ttype = cond.threshold.paramType();

        switch (cond.op) {
            .is_true, .is_false => {
                if (ptype != .bool_) return error.IncompatibleParameterType;
            },
            .triggered => {
                if (ptype != .trigger) return error.IncompatibleParameterType;
            },
            .eq, .neq => {
                if (ptype != ttype) return error.IncompatibleParameterType;
                if (ttype == .float and !std.math.isFinite(cond.threshold.float)) return error.NonFiniteValue;
            },
            .gt, .gte, .lt, .lte => {
                if (ptype != .float and ptype != .int) return error.IncompatibleParameterType;
                if (ptype != ttype) return error.IncompatibleParameterType;
                if (ttype == .float and !std.math.isFinite(cond.threshold.float)) return error.NonFiniteValue;
            },
        }
    }

    /// Validates the controller schema without an external clip ID whitelist (requires non-zero clip IDs).
    pub fn validate(self: *const AnimationControllerAsset) ControllerValidationError!void {
        return self.validateWithClips(null);
    }

    /// Validates the controller name, parameter definitions/bounds, blend spaces, clip references,
    /// condition parameter types, and state machines.
    pub fn validateWithClips(
        self: *const AnimationControllerAsset,
        valid_clip_ids: ?[]const u64,
    ) ControllerValidationError!void {
        if (self.name.len == 0) return error.EmptyControllerName;
        if (self.parameters.len > parameters.ParameterSet.MAX_PARAMS) return error.ParameterCapacityExceeded;
        if (self.state_machines.len > Animator.MAX_LAYERS) return error.LayerCapacityExceeded;

        for (self.parameters, 0..) |p, i| {
            if (p.name.len == 0) return error.EmptyParameterName;
            if (p.name.len > parameters.ParameterSet.MAX_NAME_LEN) return error.ParameterNameTooLong;
            if (p.default_value == .float and !std.math.isFinite(p.default_value.float)) {
                return error.NonFiniteValue;
            }
            for (self.parameters[i + 1 ..]) |other| {
                if (other.id == p.id) return error.DuplicateParameterId;
                if (std.mem.eql(u8, other.name, p.name)) return error.DuplicateParameterName;
            }
        }

        for (self.blend_spaces_1d, 0..) |bs, i| {
            for (self.blend_spaces_1d[i + 1 ..]) |other| {
                if (other.id == bs.id) return error.DuplicateBlendSpaceId;
            }
            if (bs.samples.len == 0) return error.EmptyBlendSpace;
            if (bs.param_x_id != 0) {
                const p = self.findParameter(bs.param_x_id) orelse return error.InvalidParameterReference;
                if (p.default_value.paramType() != .float) return error.IncompatibleParameterType;
            }
            for (bs.samples, 0..) |s, si| {
                if (!std.math.isFinite(s.position)) return error.NonFiniteValue;
                if (!isClipValid(s.clip_id, valid_clip_ids)) return error.InvalidClipReference;
                if (si > 0 and s.position < bs.samples[si - 1].position) {
                    return error.UnsortedBlendSpaceSamples;
                }
            }
        }

        for (self.blend_spaces_2d, 0..) |bs, i| {
            for (self.blend_spaces_2d[i + 1 ..]) |other| {
                if (other.id == bs.id) return error.DuplicateBlendSpaceId;
            }
            if (bs.samples.len == 0) return error.EmptyBlendSpace;
            if (bs.param_x_id != 0) {
                const px = self.findParameter(bs.param_x_id) orelse return error.InvalidParameterReference;
                if (px.default_value.paramType() != .float) return error.IncompatibleParameterType;
            }
            if (bs.param_y_id != 0) {
                const py = self.findParameter(bs.param_y_id) orelse return error.InvalidParameterReference;
                if (py.default_value.paramType() != .float) return error.IncompatibleParameterType;
            }
            for (bs.samples) |s| {
                if (!std.math.isFinite(s.x) or !std.math.isFinite(s.y)) return error.NonFiniteValue;
                if (!isClipValid(s.clip_id, valid_clip_ids)) return error.InvalidClipReference;
            }
        }

        for (self.state_machines) |*sm| {
            try sm.validate();
            for (sm.states) |st| {
                switch (st.kind) {
                    .clip => |cid| {
                        if (!isClipValid(cid, valid_clip_ids)) return error.InvalidClipReference;
                    },
                    .blend_space_1d => |bs_id| {
                        if (!self.hasBlendSpace1D(bs_id)) return error.InvalidBlendSpaceReference;
                    },
                    .blend_space_2d => |bs_id| {
                        if (!self.hasBlendSpace2D(bs_id)) return error.InvalidBlendSpaceReference;
                    },
                }
            }
            for (sm.transitions) |tr| {
                for (tr.conditions) |cond| {
                    try self.validateCondition(cond);
                }
            }
        }
    }
};

/// ECS component driving a multi-layer animation state machine controller on an entity.
pub const Animator = struct {
    /// Maximum number of concurrent animation layers supported by `Animator`.
    pub const MAX_LAYERS: usize = 4;

    controller_id: u64 = 0,
    /// Optional handle of a per-Animator `GraphInstance` registered in `AnimationService`.
    /// The instance is evaluated once after the controller pose is composed and before Animator apply. When it cannot
    /// run, the Animator keeps the controller pose and `AnimationService.graphFailure` returns the reason.
    /// A graph assigned with `AnimationService.assignGraphInstance` or `loadAndAssignGraph` is released with this
    /// component; a handle from `registerGraphInstance` stays owned by its caller.
    graph_handle: ?u64 = null,
    params: parameters.ParameterSet = .{},
    layers: [MAX_LAYERS]layers.AnimationLayer = @splat(.{}),
    layer_count: usize = 0,
    /// Per-update controller delta plus the optional graph's delta. The selected root bone is reset visually to rest;
    /// consumers should apply this displacement once to the owning transform to avoid double motion.
    root_motion: root_motion.RootMotionDelta = .{},
    /// Optional `TargetId` of the root bone for root-motion extraction and visual root zeroing.
    root_bone_target: clip.TargetId = 0,
    enabled: bool = true,
    paused: bool = false,
};
