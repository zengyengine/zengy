//! Node descriptors and the registry that maps stable type IDs to evaluation callbacks (A08.2).
//!
//! A descriptor declares input pins, at most one output pin, parameters and one evaluate callback.
//! The registry copies every string and slice it keeps, so callers may pass temporary data.
//!
//! Root motion. When the caller asks for root motion (`GraphInstance.root_motion_target`, set automatically for an
//! Animator with `root_bone_target`), every value an edge carries also carries a `RootMotionDelta`: how far the
//! root bone moved in this frame through that value. A node reads the deltas of its inputs with
//! `NodeContext.inputRootMotion` and reports the delta of its output with `NodeContext.reportRootMotion`. Both are
//! opt-in and backward compatible: a node that reports nothing, including every custom node written before this
//! contract, keeps its pose behavior and contributes a zero delta (no translation, identity rotation), so it also
//! stops the deltas of its inputs. A pass-through modifier forwards them with
//! `ctx.reportRootMotion(ctx.inputRootMotion(i))`. The built-in nodes document how they combine deltas
//! (`graph_builtins`). The graph's delta is the one carried by the value that reaches the output node.

const std = @import("std");
const engine = @import("engine");
const graph = @import("graph.zig");
const pose_mod = @import("../pose.zig");
const player_mod = @import("../player.zig");
const root_motion_mod = @import("../root_motion.zig");

/// Root-motion delta carried by graph values: translation added and rotation composed per frame.
pub const RootMotionDelta = root_motion_mod.RootMotionDelta;

/// Errors a node evaluate callback may return.
pub const NodeError = error{
    /// A node's callback owner was revoked before evaluation.
    NodeOwnerRevoked,
    /// A required input had no value. Well-formed compiled plans never produce this.
    MissingInput,
    /// The node has a clip parameter but no clip payload was supplied.
    MissingClipPayload,
    /// An input value has a different pin type from the one the descriptor declares.
    ValueTypeMismatch,
    /// A parameter has a different kind from the one the descriptor declares.
    ParamKindMismatch,
    /// The node reads an Animator pose, but the evaluation was started without one.
    MissingPoseSource,
    /// The Animator pose supplied to the evaluation has no bone for the node's target.
    UnknownPoseTarget,
    /// A hierarchy-dependent modifier was evaluated without a direct parent chain in its pose source.
    InvalidPoseHierarchy,
    /// A stateful node did not receive the per-instance storage declared by its descriptor.
    MissingNodeState,
    /// A stateful node received a runtime parameter value outside its supported range.
    InvalidParamValue,
};

/// Callback used by event-producing nodes. Event IDs are authored values; node hashes are stable for
/// the lifetime of a graph source, and time is the graph time of the current evaluation.
pub const EventSink = struct {
    userdata: *anyopaque,
    emit: *const fn (userdata: *anyopaque, event_id: u32, time_s: f64, node_hash: u64) void,
};

/// Read-only data for one node evaluation. The evaluator builds it on the stack for each call;
/// the slices and pointers are valid only during that call.
pub const NodeContext = struct {
    /// Input values aligned with `NodeDescriptor.inputs`. `null` marks an unconnected optional pin.
    inputs: []const ?graph.PinValue,
    /// Resolved parameters aligned with `NodeDescriptor.params`.
    params: []const graph.ParamValue,
    /// Clip payload leased for this node's clip parameter, or `null` when the node has none.
    clip: ?*const graph.AnimationClip,
    /// Frame delta in seconds passed to `GraphInstance.evaluate`.
    delta_s: f32,
    /// Graph time in seconds: the sum of all deltas evaluated so far, including this frame.
    time_s: f64,
    /// Animator pose borrowed for this evaluation, or `null` when none was supplied. Owned by the
    /// caller (the animation service); a node must read it and must not keep the pointer.
    pose_source: ?*const pose_mod.PoseBuffer = null,
    /// Target-specific Animator masks for the four runtime animation layers.
    runtime_masks: [4]?player_mod.AnimationMask = @splat(null),
    /// Exclusive output storage, present only when the node's output pin is `skeleton_pose`: one entry
    /// per bone of `pose_source`. Owned by the evaluator. A skeleton node writes every entry and returns
    /// `.{ .skeleton_pose = skeleton_out }`; it must not keep the slice after the call.
    skeleton_out: ?[]pose_mod.BonePose = null,
    /// Zero-initialized, per-instance mutable bytes for stateful nodes. Its size is declared by
    /// `NodeDescriptor.state_size`, it stays aligned to 16 bytes, and it is valid only during evaluation.
    /// Nodes must store only bounded value state here; the evaluator frees it with the graph instance.
    node_state: []u8 = &.{},
    /// Optional bounded event sink for nodes that produce graph signals.
    event_sink: ?EventSink = null,
    /// Stable hash of the currently evaluated node name.
    node_hash: u64 = 0,
    /// Target of the root bone whose motion the caller extracts this evaluation, or `null` when root motion is
    /// not tracked. A clip sampler reports a delta only for this target.
    root_motion_target: ?graph.TargetId = null,
    /// Root-motion deltas carried by the inputs, aligned with `inputs` (zero for an unconnected pin), or empty
    /// when root motion is not tracked. Owned by the evaluator and valid only during the call. Read it through
    /// `inputRootMotion`.
    input_root_motion: []const RootMotionDelta = &.{},
    /// Destination of this node's root-motion delta, or `null` when root motion is not tracked. The evaluator
    /// sets it to a zero delta before the call, so a node that never writes it reports zero. Write it through
    /// `reportRootMotion`; never keep the pointer after the call.
    root_motion_out: ?*RootMotionDelta = null,

    /// Whether this evaluation tracks root motion. A node may skip computing a delta when it returns `false`.
    pub fn tracksRootMotion(self: *const NodeContext) bool {
        return self.root_motion_out != null;
    }

    /// Root-motion delta carried by input `index`, or `RootMotionDelta.zero` when root motion is not tracked,
    /// the pin is unconnected or `index` is out of range. Does not allocate.
    pub fn inputRootMotion(self: *const NodeContext, index: usize) RootMotionDelta {
        if (index >= self.input_root_motion.len) return RootMotionDelta.zero;
        return self.input_root_motion[index];
    }

    /// Reports `delta` as this node's root motion for the frame. Ignored when root motion is not tracked. The
    /// evaluator sanitizes the value after the call (a non-finite translation becomes zero, the rotation is
    /// normalized). Only meaningful for a node with an output pin. Does not allocate.
    pub fn reportRootMotion(self: *const NodeContext, delta: RootMotionDelta) void {
        if (self.root_motion_out) |out| out.* = delta;
    }
};

/// Evaluate callback. Returns the output value, or `null` for a node without an output pin.
/// Callbacks must not allocate or mutate shared state; stateful nodes may mutate only their own `ctx.node_state`.
pub const NodeEvaluateFn = *const fn (ctx: *const NodeContext) NodeError!?graph.PinValue;

/// Errors a parameter validator may return. `compileGraph` reports each name unchanged as a `CompileError`
/// and names the node in `Diagnostics`; the validator itself never sees the graph.
pub const ValidateError = error{
    /// The parameters are each well typed but out of order, for example thresholds with `t0 > t1`.
    UnsortedThresholds,
    /// A parameter value is not usable, for example a NaN or non-finite threshold or span.
    InvalidParamValue,
};

/// Compile-time check of one node's resolved parameters, in descriptor order. Called once per node by
/// `compileGraph`, after overrides and defaults are applied and before any edge is checked. It must be pure:
/// no allocation, no state, and the same bits for the same input. Returning an error rejects the graph.
pub const NodeValidateFn = *const fn (params: []const graph.ParamValue) ValidateError!void;

/// Shared lifetime of callbacks belonging to one unloadable package. Create one token per
/// loaded owner generation; descriptors and compiled plans retain it independently. Before
/// unloading code, stop compilation/evaluation, join all in-flight calls, then call `revoke`
/// manually or bind automatic revocation to an `App` plugin owner via `bindToPlugin`,
/// `createForPlugin`, or `AnimationService.registerPluginGraphNode`.
/// Revocation is permanent and prevents future callbacks, including parameter validators.
/// Reference management and revocation are owner-thread operations; they must not race with
/// evaluation. This token does not quiesce background tasks.
pub const NodeLifetime = struct {
    allocator: std.mem.Allocator,
    references: usize = 1,
    revoked: bool = false,

    /// Allocates a token with one caller-owned reference. Release it after revoking on unload.
    pub fn create(allocator: std.mem.Allocator) std.mem.Allocator.Error!*NodeLifetime {
        const self = try allocator.create(NodeLifetime);
        self.* = .{ .allocator = allocator };
        return self;
    }

    /// Allocates a token and binds its automatic revocation to the plugin currently building or
    /// starting in `app`. Returns one caller-owned reference; the plugin cleanup hook holds its
    /// own independent reference until the plugin rolls back or stops. On bind failure the
    /// allocated token is freed so nothing leaks.
    pub fn createForPlugin(allocator: std.mem.Allocator, app: *engine.App) !*NodeLifetime {
        const self = try create(allocator);
        errdefer self.release();
        try self.bindToPlugin(app);
        return self;
    }

    /// Binds automatic revocation of this generation to the plugin currently building or starting
    /// in `app`. When that plugin rolls back or stops, `app` permanently revokes this token and
    /// releases the hook's retained reference without invoking any provider callbacks.
    /// Manual `revoke()` calls remain supported and idempotent.
    ///
    /// Errors: `NodeOwnerRevoked` when already revoked, `NotBuildingPlugin` or
    /// `PluginRegistrationClosed` outside plugin `build`/`start` hooks, or `OutOfMemory`.
    /// On error this token's reference count is unchanged.
    pub fn bindToPlugin(self: *NodeLifetime, app: *engine.App) !void {
        if (!self.isActive()) return error.NodeOwnerRevoked;
        try app.registerPluginCleanup(self, revokePluginLifetime);
        self.retain();
    }

    /// Adds one reference. Must be paired with `release` on the owner thread.
    pub fn retain(self: *NodeLifetime) void {
        self.references += 1;
    }

    /// Releases a reference, freeing the token once no registry, plan or caller retains it.
    /// This never invokes owner callbacks, including after revocation.
    pub fn release(self: *NodeLifetime) void {
        self.references -= 1;
        if (self.references == 0) self.allocator.destroy(self);
    }

    /// Permanently disables this generation after the caller has quiesced all callback users.
    pub fn revoke(self: *NodeLifetime) void {
        self.revoked = true;
    }

    /// Whether this generation can still be compiled or evaluated.
    pub fn isActive(self: *const NodeLifetime) bool {
        return !self.revoked;
    }

    fn revokePluginLifetime(raw_lifetime: *anyopaque, _: u64) void {
        const self: *NodeLifetime = @ptrCast(@alignCast(raw_lifetime));
        self.revoke();
        self.release();
    }
};

/// Input or output pin declaration.
pub const PinDesc = struct {
    /// Pin name. Unique among the node's inputs; edges address pins by this name.
    name: []const u8,
    /// Type a connected value must have.
    pin_type: graph.PinType,
    /// When `true`, leaving the pin unconnected fails compilation. When `false`, the callback receives `null`.
    required: bool = true,
};

/// Parameter declaration.
pub const ParamDesc = struct {
    /// Parameter name, unique among the node's parameters.
    name: []const u8,
    /// Kind of value the parameter accepts.
    kind: graph.ParamKind,
    /// Value used when the graph does not override the parameter. `null` makes the parameter required.
    default: ?graph.ParamValue = null,
};

/// Declares one node type: stable identity, pins, parameters and evaluate callback.
pub const NodeDescriptor = struct {
    /// Optional shared revocation token. Required for unloadable callbacks; `null` means
    /// all callbacks live at least as long as every compiled plan (for example SDK builtins).
    /// The registry retains this reference on successful registration.
    lifetime: ?*NodeLifetime = null,
    /// Stable type identifier, for example `builtin.blend`. Unique within a registry.
    id: []const u8,
    /// Descriptor version. Must be at least 1. Validated and stored, but no migration decision uses it yet.
    version: u32 = 1,
    /// Input pins in declaration order. At most `graph.MAX_PINS_PER_NODE`.
    inputs: []const PinDesc = &.{},
    /// Optional output pin; `null` makes the node a sink (for example the graph output).
    output: ?PinDesc = null,
    /// Parameters in declaration order. At most `graph.MAX_PARAMS_PER_NODE`, with at most one clip parameter.
    params: []const ParamDesc = &.{},
    /// Per-instance mutable state bytes, zero-initialized at instance creation. Maximum 256 bytes;
    /// state has 16-byte alignment and no destructor, so it must not own external allocations.
    state_size: usize = 0,
    /// Evaluate callback invoked once per frame for each node of this type.
    evaluate: NodeEvaluateFn,
    /// Optional compile-time check of the resolved parameters (see `NodeValidateFn`). `null` accepts every value.
    /// The registry stores only the function pointer; it does not own the validator's state.
    validate: ?NodeValidateFn = null,
};

/// Errors reported by `NodeRegistry.register`. A rejected descriptor leaves the registry unchanged.
pub const RegisterError = error{
    /// The supplied callback generation was already revoked.
    NodeOwnerRevoked,
    /// The registry could not allocate storage.
    OutOfMemory,
    /// `id` is not a valid identifier.
    InvalidNodeId,
    /// `version` is zero.
    InvalidNodeVersion,
    /// A descriptor with the same `id` is already registered and its lifetime is not revoked.
    DuplicateNodeType,
    /// More input pins than `graph.MAX_PINS_PER_NODE`.
    TooManyInputs,
    /// More parameters than `graph.MAX_PARAMS_PER_NODE`.
    TooManyParams,
    /// A pin name is not a valid identifier.
    InvalidPinName,
    /// Two input pins share a name.
    DuplicatePinName,
    /// A parameter name is not a valid identifier.
    InvalidParamName,
    /// Two parameters share a name.
    DuplicateParamName,
    /// A parameter default does not match the declared kind.
    ParamTypeMismatch,
    /// More than one clip parameter. The instance attaches a single clip payload per node.
    TooManyClipParams,
    /// The node requested more than the supported 256 bytes of per-instance state.
    NodeStateTooLarge,
};

/// Index-stable store of node descriptors keyed by `NodeDescriptor.id`.
///
/// Indices returned by `register` and `find` remain valid for the registry's lifetime; nothing is
/// ever removed. Registering the `id` of a revoked owner appends a new entry that `find` returns from
/// then on. Compiled plans store copies of the callbacks, not pointers into the registry, so
/// a plan does not need the registry after compilation. Optional callback lifetime tokens are
/// retained by both registry and plans; destroying a registry does not revoke an owner.
pub const NodeRegistry = struct {
    child: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    entries: std.ArrayList(NodeDescriptor) = .empty,
    by_id: std.StringHashMapUnmanaged(u32) = .empty,

    /// Creates an empty registry. Allocates nothing until the first registration.
    pub fn init(child: std.mem.Allocator) NodeRegistry {
        return .{ .child = child, .arena = std.heap.ArenaAllocator.init(child) };
    }

    /// Frees every stored descriptor and index.
    pub fn deinit(self: *NodeRegistry) void {
        for (self.entries.items) |entry| {
            if (entry.lifetime) |lifetime| lifetime.release();
        }
        self.entries.deinit(self.child);
        self.by_id.deinit(self.child);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Validates `desc` against this registry without mutating or allocating.
    /// Errors: every non-allocation `RegisterError`.
    pub fn validateDescriptor(self: *const NodeRegistry, desc: NodeDescriptor) RegisterError!void {
        if (desc.lifetime) |lifetime| {
            if (!lifetime.isActive()) return error.NodeOwnerRevoked;
        }
        if (!graph.isValidIdentifier(desc.id)) return error.InvalidNodeId;
        if (desc.version == 0) return error.InvalidNodeVersion;
        if (self.by_id.get(desc.id)) |index| {
            // A revoked generation can be replaced; plans compiled against it keep its token and stay refused.
            const previous = self.entries.items[index].lifetime orelse return error.DuplicateNodeType;
            if (previous.isActive()) return error.DuplicateNodeType;
        }
        if (desc.inputs.len > graph.MAX_PINS_PER_NODE) return error.TooManyInputs;
        if (desc.params.len > graph.MAX_PARAMS_PER_NODE) return error.TooManyParams;
        if (desc.state_size > 256) return error.NodeStateTooLarge;

        for (desc.inputs, 0..) |pin, i| {
            if (!graph.isValidIdentifier(pin.name)) return error.InvalidPinName;
            for (desc.inputs[0..i]) |other| {
                if (std.mem.eql(u8, other.name, pin.name)) return error.DuplicatePinName;
            }
        }
        if (desc.output) |out| {
            if (!graph.isValidIdentifier(out.name)) return error.InvalidPinName;
        }

        var clip_params: usize = 0;
        for (desc.params, 0..) |param, i| {
            if (!graph.isValidIdentifier(param.name)) return error.InvalidParamName;
            for (desc.params[0..i]) |other| {
                if (std.mem.eql(u8, other.name, param.name)) return error.DuplicateParamName;
            }
            if (param.default) |value| {
                if (std.meta.activeTag(value) != param.kind) return error.ParamTypeMismatch;
            }
            if (param.kind == .clip) clip_params += 1;
        }
        if (clip_params > 1) return error.TooManyClipParams;
    }

    /// Validates `desc` and stores a copy. Returns its stable index.
    /// Errors: every `RegisterError`. On error nothing is stored.
    pub fn register(self: *NodeRegistry, desc: NodeDescriptor) RegisterError!u32 {
        try self.validateDescriptor(desc);

        // Reserve every container slot before the first append, so failure cannot leave the
        // entry list and the id index out of step.
        try self.entries.ensureUnusedCapacity(self.child, 1);
        try self.by_id.ensureUnusedCapacity(self.child, 1);

        const a = self.arena.allocator();
        const owned: NodeDescriptor = .{
            .lifetime = desc.lifetime,
            .id = try a.dupe(u8, desc.id),
            .version = desc.version,
            .inputs = try dupeInputs(a, desc.inputs),
            .output = if (desc.output) |out| try dupePin(a, out) else null,
            .params = try dupeParams(a, desc.params),
            .state_size = desc.state_size,
            .evaluate = desc.evaluate,
            .validate = desc.validate,
        };
        const index: u32 = @intCast(self.entries.items.len);
        self.entries.appendAssumeCapacity(owned);
        self.by_id.putAssumeCapacity(owned.id, index);
        if (owned.lifetime) |lifetime| lifetime.retain();
        return index;
    }

    /// Returns the index registered for `id`, or `null` when no such type exists. Does not allocate.
    pub fn find(self: *const NodeRegistry, id: []const u8) ?u32 {
        return self.by_id.get(id);
    }

    /// Returns the descriptor at `index`. `index` must come from `register` or `find` on this registry.
    /// The pointer is invalidated by the next successful `register`.
    pub fn get(self: *const NodeRegistry, index: u32) *const NodeDescriptor {
        return &self.entries.items[index];
    }

    /// Number of registered descriptors.
    pub fn count(self: *const NodeRegistry) usize {
        return self.entries.items.len;
    }
};

/// Returns the index of the input pin named `name` in `desc`, or `null`. Does not allocate.
pub fn findInput(desc: *const NodeDescriptor, name: []const u8) ?usize {
    for (desc.inputs, 0..) |pin, i| {
        if (std.mem.eql(u8, pin.name, name)) return i;
    }
    return null;
}

/// Returns the index of the parameter named `name` in `desc`, or `null`. Does not allocate.
pub fn findParam(desc: *const NodeDescriptor, name: []const u8) ?usize {
    for (desc.params, 0..) |param, i| {
        if (std.mem.eql(u8, param.name, name)) return i;
    }
    return null;
}

fn dupePin(a: std.mem.Allocator, pin: PinDesc) std.mem.Allocator.Error!PinDesc {
    return .{ .name = try a.dupe(u8, pin.name), .pin_type = pin.pin_type, .required = pin.required };
}

fn dupeInputs(a: std.mem.Allocator, pins: []const PinDesc) std.mem.Allocator.Error![]const PinDesc {
    const out = try a.alloc(PinDesc, pins.len);
    for (pins, out) |src, *dst| dst.* = try dupePin(a, src);
    return out;
}

fn dupeParams(a: std.mem.Allocator, params: []const ParamDesc) std.mem.Allocator.Error![]const ParamDesc {
    const out = try a.alloc(ParamDesc, params.len);
    for (params, out) |src, *dst| {
        dst.* = .{
            .name = try a.dupe(u8, src.name),
            .kind = src.kind,
            .default = if (src.default) |d| try graph.cloneParamValue(a, d) else null,
        };
    }
    return out;
}
