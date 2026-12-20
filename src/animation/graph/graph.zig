//! Shared value, parameter and limit types for the animation graph framework (A08).
//!
//! Edges carry `PinValue`s and node parameters are `ParamValue`s. A parameter that refers to
//! another asset holds an `AssetRef(AnimationClip)` (an A05 URI reference), never a raw pointer.

const std = @import("std");
const assets = @import("assets");
const clip_mod = @import("../clip.zig");
const pose_mod = @import("../pose.zig");

/// Local TRS pose carried by pose pins.
pub const BonePose = pose_mod.BonePose;
/// Clip type that clip-sample nodes read through an `AssetLease`.
pub const AnimationClip = clip_mod.AnimationClip;
/// Stable identity of one bone or target inside a clip.
pub const TargetId = clip_mod.TargetId;
/// Typed asset reference (A05.1) used by clip parameters.
pub const AssetRef = assets.AssetRef;

/// Schema version written by `AnimationGraphAsset` and required by the compiler.
pub const SCHEMA_VERSION: u32 = 1;
/// Maximum nodes the compiler accepts in one graph.
pub const MAX_NODES: usize = 1024;
/// Maximum edges the compiler accepts in one graph.
pub const MAX_EDGES: usize = 4096;
/// Maximum input pins declared by one node descriptor.
pub const MAX_PINS_PER_NODE: usize = 8;
/// Maximum parameters declared by one node descriptor.
pub const MAX_PARAMS_PER_NODE: usize = 8;
/// Maximum length of node, pin, parameter and type identifiers.
pub const MAX_NAME_LEN: usize = 64;
/// Sentinel slot index meaning "no slot": an unconnected input or a node without an output.
pub const NO_SLOT: u32 = std.math.maxInt(u32);

/// Data type carried by a pin. The set is closed: a new pin type also needs a `PinValue` case.
pub const PinType = enum { scalar, pose, skeleton_pose };

/// Runtime value carried along an edge. The active tag always matches the pin's `PinType`.
pub const PinValue = union(PinType) {
    /// Plain floating-point value.
    scalar: f32,
    /// Local-space pose of one bone.
    pose: BonePose,
    /// Local-space pose of every bone of the skeleton, one `BonePose` per bone in Animator order.
    /// The slice borrows storage owned by the evaluator and is valid until the next evaluation of the
    /// same plan. Its length is the bone count of the Animator pose passed to that evaluation.
    skeleton_pose: []const BonePose,

    /// Returns the zero value of `pin_type`: scalar `0`, the identity bone pose, or an empty skeleton.
    pub fn zero(pin_type: PinType) PinValue {
        return switch (pin_type) {
            .scalar => .{ .scalar = 0 },
            .pose => .{ .pose = .{} },
            .skeleton_pose => .{ .skeleton_pose = &.{} },
        };
    }
};

/// Kind of a node parameter.
pub const ParamKind = enum { scalar, pose, target, clip };

/// Value of a node parameter. The active tag always matches the declared `ParamKind`.
pub const ParamValue = union(ParamKind) {
    /// Scalar parameter.
    scalar: f32,
    /// Pose parameter.
    pose: BonePose,
    /// Target identity parameter.
    target: TargetId,
    /// URI reference to an `AnimationClip`. Resolved to a lease by `GraphInstance`, never stored as a pointer.
    clip: AssetRef(AnimationClip),
};

/// Returns `true` when `name` is 1 to `MAX_NAME_LEN` bytes of ASCII letters, digits, `_` or `.`.
/// Does not allocate.
pub fn isValidIdentifier(name: []const u8) bool {
    if (name.len == 0 or name.len > MAX_NAME_LEN) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '.' => {},
        else => return false,
    };
    return true;
}

/// Deep-copies `value` into `allocator`. Only clip values own memory (their URI string).
/// The copy is valid until `allocator` frees it. Errors: `error.OutOfMemory`.
pub fn cloneParamValue(allocator: std.mem.Allocator, value: ParamValue) std.mem.Allocator.Error!ParamValue {
    return switch (value) {
        .clip => |ref| .{ .clip = AssetRef(AnimationClip).init(try allocator.dupe(u8, ref.uri)) },
        else => value,
    };
}

/// Optional out-parameter that names the element a failed `compileGraph` or instance call rejected.
/// Slices borrow from the asset (or descriptor) under check and stay valid while it is alive.
/// Written only on failure; left untouched on success.
pub const Diagnostics = struct {
    /// Node name, or empty when the error is not about a node.
    node: []const u8 = "",
    /// Pin name on `node` (or the edge endpoint), or empty.
    pin: []const u8 = "",
    /// Parameter name on `node`, or empty.
    param: []const u8 = "",
};
