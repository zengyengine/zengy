//! Runtime state for one compiled animation graph (A08.2 core slice, A08.3 Animator source).
//!
//! A `GraphInstance` owns a `CompiledPlan`, an `Evaluator`, and one `AssetLease` per clip parameter
//! (A05). The leases keep referenced clips loaded for as long as the instance lives. An Animator pose
//! can be passed per evaluation (`evaluateWithPose`) and is borrowed, never stored. Animator state changes
//! observed by graph adapters are retained in a bounded, allocation-free event queue.

const std = @import("std");
const assets = @import("assets");
const graph = @import("graph.zig");
const compiler = @import("compiler.zig");
const evaluator = @import("evaluator.zig");
const pose_mod = @import("../pose.zig");
const player_mod = @import("../player.zig");

/// Errors reported by `GraphInstance.evaluate`.
pub const InstanceError = error{
    /// `delta_s` is negative or not finite.
    InvalidDelta,
    /// A leased clip was force-unloaded from the asset service after the instance acquired it.
    ReleasedAsset,
    /// A node or parameter name passed to `setParam` is not present in this compiled graph.
    UnknownParam,
    /// A runtime value does not match the parameter's compiled kind.
    ParamKindMismatch,
    /// Clip parameters are leased when the instance is created and cannot be replaced at runtime.
    ClipParamImmutable,
} || evaluator.EvalError;

/// A compiled graph bound to an asset service, with its own time and evaluation storage.
///
/// Not thread-safe: use it from the thread that owns the asset service. The asset service must
/// outlive the instance, and `deinit` must run before the service is torn down.
pub const GraphInstance = struct {
    const event_capacity = 16;
    pub const Event = union(enum) {
        state_transition: struct { layer: u8, from_state: u32, to_state: u32 },
    };
    /// Allocator for the instance's arrays and evaluator storage.
    allocator: std.mem.Allocator,
    /// Asset service that resolves the clip leases. Must outlive the instance.
    service: *assets.AssetService,
    /// Retention ledger for the clip leases. Owned by the instance.
    table: assets.LeaseTable,
    /// Lease owner id used for every acquisition by this instance.
    owner: u64,
    /// Plan being evaluated. Owned by the instance and never mutated after `init`.
    plan: compiler.CompiledPlan,
    /// Evaluator with slot storage sized for `plan`.
    eval: evaluator.Evaluator,
    /// One lease per plan step. `.none` for steps without a clip parameter.
    clip_leases: []assets.AssetLease(graph.AnimationClip),
    /// Clip payload per plan step, refreshed by each `evaluate` call.
    clip_payloads: []?*const graph.AnimationClip,
    /// Accumulated graph time in seconds.
    time_s: f64 = 0,
    runtime_masks: [4]?player_mod.AnimationMask = @splat(null),
    events: [event_capacity]Event = undefined,
    event_head: usize = 0,
    event_len: usize = 0,
    /// Number of transition events dropped because the fixed queue was full.
    dropped_events: u64 = 0,
    observed_states: [4]?u32 = @splat(null),

    /// Takes ownership of `plan` and acquires one lease per clip parameter, owned by `owner`.
    /// On error, `plan` is freed and every lease already acquired is released, so nothing leaks.
    /// Errors: `UnknownAsset` (URI not found), `AssetTypeMismatch`, loader errors, `error.OutOfMemory`.
    pub fn init(
        allocator: std.mem.Allocator,
        service: *assets.AssetService,
        owner: u64,
        plan: compiler.CompiledPlan,
    ) !GraphInstance {
        var owned_plan = plan;
        errdefer owned_plan.deinit();

        var eval = evaluator.Evaluator.init(allocator);
        errdefer eval.deinit();
        try eval.prepare(&owned_plan);

        const clip_leases = try allocator.alloc(assets.AssetLease(graph.AnimationClip), owned_plan.steps.len);
        errdefer allocator.free(clip_leases);
        @memset(clip_leases, assets.AssetLease(graph.AnimationClip).none);

        const clip_payloads = try allocator.alloc(?*const graph.AnimationClip, owned_plan.steps.len);
        errdefer allocator.free(clip_payloads);
        @memset(clip_payloads, null);

        var table = assets.LeaseTable.init(allocator);
        errdefer _ = table.deinit(service);
        for (owned_plan.steps, clip_leases) |step, *lease| {
            for (step.params) |param| {
                switch (param) {
                    .clip => |ref| lease.* = try table.acquire(service, owner, ref),
                    else => {},
                }
            }
        }

        return .{
            .allocator = allocator,
            .service = service,
            .table = table,
            .owner = owner,
            .plan = owned_plan,
            .eval = eval,
            .clip_leases = clip_leases,
            .clip_payloads = clip_payloads,
        };
    }

    /// Releases every clip lease, then frees the plan and all storage. Returns the number of leases
    /// still live after the explicit releases; `0` means nothing leaked. Invalidates the instance.
    pub fn deinit(self: *GraphInstance) usize {
        for (self.clip_leases) |lease| {
            // A lease whose asset was force-unloaded still has its record removed; the error only reports that.
            if (lease.isBound()) self.table.releaseToken(self.service, lease.token) catch {};
        }
        const leaked = self.table.deinit(self.service);
        self.allocator.free(self.clip_leases);
        self.allocator.free(self.clip_payloads);
        self.eval.deinit();
        self.plan.deinit();
        self.* = undefined;
        return leaked;
    }

    /// Records a state change once per Animator layer. The bounded queue drops newest events when full.
    /// Does not allocate. Returns whether a transition event was queued.
    pub fn observeAnimatorState(self: *GraphInstance, layer: u8, state_id: u32) bool {
        if (layer >= self.observed_states.len) return false;
        const previous = self.observed_states[layer];
        self.observed_states[layer] = state_id;
        if (previous) |from| {
            if (from == state_id) return false;
            if (self.event_len == event_capacity) {
                self.dropped_events += 1;
                return false;
            }
            const tail = (self.event_head + self.event_len) % event_capacity;
            self.events[tail] = .{ .state_transition = .{ .layer = layer, .from_state = from, .to_state = state_id } };
            self.event_len += 1;
            return true;
        }
        return false;
    }

    /// Removes and returns the oldest pending event, preserving transition order.
    pub fn popEvent(self: *GraphInstance) ?Event {
        if (self.event_len == 0) return null;
        const event = self.events[self.event_head];
        self.event_head = (self.event_head + 1) % event_capacity;
        self.event_len -= 1;
        return event;
    }

    /// Sets a runtime Animator layer mask consumed by skeleton layer nodes. Null means full body.
    /// Does not allocate; intended to be refreshed from the owning Animator before evaluation.
    pub fn setRuntimeMask(self: *GraphInstance, layer: usize, mask: ?player_mod.AnimationMask) bool {
        if (layer >= self.runtime_masks.len) return false;
        self.runtime_masks[layer] = mask;
        return true;
    }

    /// Refreshes clip payloads from their leases and evaluates the plan once at graph time plus `delta_s`.
    /// Equivalent to `evaluateWithPose` with no Animator pose. Returns the graph result, valid until
    /// the next call. The plan and asset are not mutated. Without skeleton pins no heap allocation happens after
    /// `init`; a skeleton plan allocates only when its skeleton storage grows (see `evaluateWithPose`).
    /// Errors: `InvalidDelta`, `ReleasedAsset` (a leased clip was force-unloaded), and evaluator errors. A failed
    /// call leaves graph time unchanged.
    pub fn evaluate(self: *GraphInstance, delta_s: f32) InstanceError!graph.PinValue {
        return self.evaluateWithPose(delta_s, null);
    }

    /// Updates a scalar, pose, or target parameter on this instance without changing the shared graph asset.
    /// The new value is visible on the next successful evaluation. Clip parameters are fixed at initialization
    /// because changing one also changes asset leases; rebuild the instance to use a different clip. Does not
    /// allocate. Errors: `UnknownParam`, `ParamKindMismatch`, or `ClipParamImmutable`.
    pub fn setParam(self: *GraphInstance, node_name: []const u8, param_name: []const u8, value: graph.ParamValue) error{
        UnknownParam,
        ParamKindMismatch,
        ClipParamImmutable,
    }!void {
        for (self.plan.steps) |*step| {
            if (!std.mem.eql(u8, step.node_name, node_name)) continue;
            for (step.param_names, step.params) |name, *current| {
                if (!std.mem.eql(u8, name, param_name)) continue;
                if (std.meta.activeTag(value) != std.meta.activeTag(current.*)) return error.ParamKindMismatch;
                switch (value) {
                    .clip => return error.ClipParamImmutable,
                    else => current.* = value,
                }
                return;
            }
        }
        return error.UnknownParam;
    }

    /// Like `evaluate`, and passes `pose_source` (an Animator pose, see `animation.graph_animator`) to the
    /// nodes of this evaluation. `pose_source` is borrowed for this call only and is never stored, so the
    /// caller keeps ownership and may free or reuse it afterwards. Pass `null` when no node reads a pose.
    /// A plan that produces a skeleton pose requires `pose_source`; its bone count sizes the skeleton storage,
    /// which grows only on the first evaluation or when the bone count increases. Storage is sized before graph
    /// time advances, so a failed growth leaves the instance unchanged.
    /// Graph time advances by `delta_s` only after the evaluation succeeds, so every failed call leaves `time_s`
    /// unchanged. Every check, including the lease check, runs before that commit.
    /// Errors: as `evaluate`, plus `MissingPoseSource`, `UnknownPoseTarget` and `OutOfMemory` from the evaluator.
    pub fn evaluateWithPose(
        self: *GraphInstance,
        delta_s: f32,
        pose_source: ?*const pose_mod.PoseBuffer,
    ) InstanceError!graph.PinValue {
        if (!std.math.isFinite(delta_s) or delta_s < 0) return error.InvalidDelta;
        if (self.plan.uses_skeleton) {
            const source = pose_source orelse return error.MissingPoseSource;
            try self.eval.reserveSkeleton(&self.plan, source.bone_count);
        }
        // The next time is computed here but stored only after the evaluation succeeds.
        const next_time_s = self.time_s + delta_s;
        for (self.clip_leases, self.clip_payloads) |lease, *payload| {
            payload.* = if (lease.isBound())
                (lease.get(self.service) orelse return error.ReleasedAsset)
            else
                null;
        }
        const value = try self.eval.evaluateWithPoseAndMasks(
            &self.plan,
            self.clip_payloads,
            pose_source,
            self.runtime_masks,
            delta_s,
            next_time_s,
        );
        self.time_s = next_time_s;
        return value;
    }
};
