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
const clip_mod = @import("../clip.zig");
const state_machine_mod = @import("../state_machine.zig");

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
    /// Maximum authored marker records inspected per evaluation, regardless of frame delta or clip length.
    const marker_scan_budget = 256;
    const max_event_name_bytes = 64;
    const max_event_payload_bytes = 128;
    pub const ClipMarkerEvent = struct {
        name: [max_event_name_bytes]u8 = undefined,
        name_len: u8 = 0,
        payload: [max_event_payload_bytes]u8 = undefined,
        payload_len: u8 = 0,
        time_s: f32 = 0,
        node_hash: u64 = 0,
        clip_hash: u64 = 0,
    };
    /// Controller transition context copied into the fixed event queue without allocation.
    pub const TransitionContext = struct {
        index: u32,
        duration_s: f32,
        mode: state_machine_mod.TransitionMode,
    };
    pub const Event = union(enum) {
        state_transition: struct {
            layer: u8,
            from_state: u32,
            to_state: u32,
            transition: ?TransitionContext = null,
        },
        clip_marker: ClipMarkerEvent,
        graph_signal: struct { event_id: u32, time_s: f64, node_hash: u64 },
    };
    /// Explicit mapping for preserving a runtime override across an edited graph plan.
    /// The mapping never migrates node state or graph time; those remain guarded by the
    /// immutable source fingerprint in `migrateCompatibleFrom`.
    pub const ParamMigration = struct {
        from_node: []const u8,
        from_param: []const u8,
        to_node: []const u8,
        to_param: []const u8,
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
    /// Runtime parameter override flags, flattened in plan-step/parameter order.
    runtime_param_overrides: []bool,
    /// Accumulated graph time in seconds.
    time_s: f64 = 0,
    /// Immutable fingerprint captured before runtime parameters are changed.
    source_fingerprint: u64 = 0,
    runtime_masks: [4]?player_mod.AnimationMask = @splat(null),
    events: [event_capacity]Event = undefined,
    event_head: usize = 0,
    event_len: usize = 0,
    /// Number of events dropped because the queue or payload bounds were exceeded, plus one for a scan-budget truncation.
    dropped_events: u64 = 0,
    staged_events: [event_capacity]?Event = @splat(null),
    staged_event_len: usize = 0,
    staged_event_drops: u64 = 0,
    observed_states: [4]?u32 = @splat(null),
    has_evaluated: bool = false,
    /// Root bone whose motion the graph tracks, or `null` (the default) to track none. The Animator integration sets
    /// it to `Animator.root_bone_target` before each automatic evaluation; a manual caller sets it before calling
    /// `evaluate` or `evaluateWithPose`. Changing it never changes the poses a graph produces.
    root_motion_target: ?graph.TargetId = null,
    /// Root-motion delta of the last successful evaluation: the delta carried by the graph result, combined from
    /// the clip-sampling nodes by the graph's own weights (see `node_registry` and `graph_builtins`). Zero when
    /// `root_motion_target` was `null`. A failed evaluation leaves it unchanged.
    root_motion: evaluator.RootMotionDelta = evaluator.RootMotionDelta.zero,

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

        var param_count: usize = 0;
        for (owned_plan.steps) |step| param_count += step.params.len;
        const runtime_param_overrides = try allocator.alloc(bool, param_count);
        errdefer allocator.free(runtime_param_overrides);
        @memset(runtime_param_overrides, false);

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
        const source_fingerprint = owned_plan.fingerprint();

        return .{
            .allocator = allocator,
            .service = service,
            .table = table,
            .owner = owner,
            .plan = owned_plan,
            .eval = eval,
            .clip_leases = clip_leases,
            .clip_payloads = clip_payloads,
            .runtime_param_overrides = runtime_param_overrides,
            .source_fingerprint = source_fingerprint,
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
        self.allocator.free(self.runtime_param_overrides);
        self.eval.deinit();
        self.plan.deinit();
        self.* = undefined;
        return leaked;
    }

    /// Records a state change once per Animator layer. The bounded queue drops newest events when full.
    /// Does not allocate. Returns whether a transition event was queued.
    pub fn observeAnimatorState(
        self: *GraphInstance,
        layer: u8,
        state_id: u32,
    ) bool {
        return self.observeAnimatorStateWithContext(layer, state_id, null);
    }

    /// Records a state change and includes the exact selected controller transition when available.
    /// The bounded queue drops newest events when full. Does not allocate.
    pub fn observeAnimatorStateWithContext(
        self: *GraphInstance,
        layer: u8,
        state_id: u32,
        transition: ?TransitionContext,
    ) bool {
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
            self.events[tail] = .{
                .state_transition = .{
                    .layer = layer,
                    .from_state = from,
                    .to_state = state_id,
                    .transition = transition,
                },
            };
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

    /// Copies compatible per-instance state and runtime parameter overrides from `old`.
    /// Stateful node bytes migrate only when the whole immutable source fingerprint matches, and then only when
    /// node name, type ID, and declared state size match. This avoids retaining state across changed dependencies.
    /// Graph time migrates only when the complete plan fingerprint matches; otherwise it starts at zero.
    /// Authored parameter defaults in the new plan win unless the matching old value was set at runtime.
    pub fn migrateCompatibleFrom(self: *GraphInstance, old: *const GraphInstance) void {
        const same_source = self.source_fingerprint == old.source_fingerprint;
        var new_param_offset: usize = 0;
        for (self.plan.steps) |*new_step| {
            if (findStep(&old.plan, new_step.node_name, new_step.type_id)) |old_step| {
                if (same_source and new_step.state_size > 0 and new_step.state_size == old_step.state_size) {
                    self.eval.copyStepStateFrom(&self.plan, new_step.*, &old.eval, &old.plan, old_step.*);
                }
                var old_param_offset: usize = 0;
                for (old.plan.steps) |*step| {
                    if (step == old_step) break;
                    old_param_offset += step.params.len;
                }
                for (new_step.params, new_step.param_names, 0..) |*new_value, new_name, param_index| {
                    for (old_step.params, old_step.param_names, 0..) |old_value, old_name, old_index| {
                        if (!std.mem.eql(u8, new_name, old_name)) continue;
                        if (std.meta.activeTag(new_value.*) != std.meta.activeTag(old_value)) break;
                        if (std.meta.activeTag(old_value) == .clip) break;
                        const old_dirty_index = old_param_offset + old_index;
                        if (old_dirty_index < old.runtime_param_overrides.len and old.runtime_param_overrides[old_dirty_index]) {
                            new_value.* = old_value;
                            self.runtime_param_overrides[new_param_offset + param_index] = true;
                        }
                        break;
                    }
                }
            }
            new_param_offset += new_step.params.len;
        }
        if (same_source) {
            self.time_s = old.time_s;
            self.has_evaluated = old.has_evaluated;
            self.observed_states = old.observed_states;
            self.events = old.events;
            self.event_head = old.event_head;
            self.event_len = old.event_len;
            self.dropped_events = old.dropped_events;
        }
        self.runtime_masks = old.runtime_masks;
        self.root_motion_target = old.root_motion_target;
    }

    /// Migrates compatible state, plus explicitly mapped runtime parameter overrides.
    /// Every mapping is validated before any state is changed. Source and destination
    /// parameters must exist, have the same non-clip kind, and destinations must be unique.
    /// Only values explicitly changed at runtime are copied; authored defaults in the new
    /// plan otherwise remain authoritative. Incompatible graph time and node state stay fresh.
    pub fn migrateEditedFrom(self: *GraphInstance, old: *const GraphInstance, mappings: []const ParamMigration) error{
        UnknownSourceParam,
        UnknownDestinationParam,
        ParamKindMismatch,
        ClipParamImmutable,
        DuplicateDestination,
    }!void {
        for (mappings, 0..) |mapping, i| {
            const source = findParam(&old.plan, mapping.from_node, mapping.from_param) orelse return error.UnknownSourceParam;
            const destination = findParam(&self.plan, mapping.to_node, mapping.to_param) orelse return error.UnknownDestinationParam;
            if (std.meta.activeTag(source.value) == .clip) return error.ClipParamImmutable;
            if (std.meta.activeTag(source.value) != std.meta.activeTag(destination.value)) return error.ParamKindMismatch;
            for (mappings[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier.to_node, mapping.to_node) and std.mem.eql(u8, earlier.to_param, mapping.to_param))
                    return error.DuplicateDestination;
            }
        }

        self.migrateCompatibleFrom(old);
        for (mappings) |mapping| {
            const source = findParam(&old.plan, mapping.from_node, mapping.from_param).?;
            const destination = findParam(&self.plan, mapping.to_node, mapping.to_param).?;
            if (source.override_index < old.runtime_param_overrides.len and old.runtime_param_overrides[source.override_index]) {
                self.plan.steps[destination.step_index].params[destination.param_index] = source.value;
                self.runtime_param_overrides[destination.override_index] = true;
            }
        }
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
        var param_offset: usize = 0;
        for (self.plan.steps) |*step| {
            if (!std.mem.eql(u8, step.node_name, node_name)) {
                param_offset += step.params.len;
                continue;
            }
            for (step.param_names, step.params, 0..) |name, *current, param_index| {
                if (!std.mem.eql(u8, name, param_name)) continue;
                if (std.meta.activeTag(value) != std.meta.activeTag(current.*)) return error.ParamKindMismatch;
                switch (value) {
                    .clip => return error.ClipParamImmutable,
                    else => {
                        current.* = value;
                        self.runtime_param_overrides[param_offset + param_index] = true;
                    },
                }
                return;
            }
            return error.UnknownParam;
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
    /// unchanged. Every check, including the lease check, runs before that commit. On success `root_motion` holds
    /// the frame's root delta for `root_motion_target` (zero when it is `null`).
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
        const previous_time_s = self.time_s;
        self.staged_event_len = 0;
        self.staged_event_drops = 0;
        const result = try self.eval.evaluateWithRootMotion(
            &self.plan,
            self.clip_payloads,
            pose_source,
            self.runtime_masks,
            delta_s,
            next_time_s,
            .{ .userdata = self, .emit = stageGraphSignal },
            self.root_motion_target,
        );
        const value = result.value;
        for (self.staged_events[0..self.staged_event_len]) |maybe_event| {
            if (maybe_event) |event| self.queueEvent(event);
        }
        self.dropped_events += self.staged_event_drops;
        self.staged_event_len = 0;
        self.collectClipMarkers(previous_time_s, next_time_s, delta_s, !self.has_evaluated);
        self.time_s = next_time_s;
        self.has_evaluated = true;
        self.root_motion = result.root_motion;
        return value;
    }

    fn stageGraphSignal(userdata: *anyopaque, event_id: u32, time_s: f64, node_hash: u64) void {
        const self: *GraphInstance = @ptrCast(@alignCast(userdata));
        if (self.staged_event_len == event_capacity) {
            self.staged_event_drops += 1;
            return;
        }
        self.staged_events[self.staged_event_len] = .{ .graph_signal = .{
            .event_id = event_id,
            .time_s = time_s,
            .node_hash = node_hash,
        } };
        self.staged_event_len += 1;
    }

    fn queueEvent(self: *GraphInstance, event: Event) void {
        if (self.event_len == event_capacity) {
            self.dropped_events += 1;
            return;
        }
        const tail = (self.event_head + self.event_len) % event_capacity;
        self.events[tail] = event;
        self.event_len += 1;
    }

    fn collectClipMarkers(self: *GraphInstance, previous_time_s: f64, next_time_s: f64, delta_s: f32, first_evaluation: bool) void {
        var marker_visits: usize = 0;
        var cycle_visits: usize = 0;
        const max_exact_cycle: u64 = @as(u64, 1) << 53;
        const max_exact_cycle_f: f64 = @floatFromInt(max_exact_cycle);
        for (self.plan.steps, 0..) |step, step_index| {
            if (!std.mem.eql(u8, step.type_id, @import("builtins.zig").CLIP_EVENTS_ID)) continue;
            const clip_ref: graph.AssetRef(graph.AnimationClip) = switch (step.params[0]) {
                .clip => |ref| ref,
                else => continue,
            };
            const looping = switch (step.params[1]) {
                .scalar => |value| value == 1,
                else => false,
            };
            const clip = self.clip_payloads[step_index] orelse continue;
            if (clip.events.items.len == 0) continue;
            const clip_hash = std.hash.Wyhash.hash(0, clip_ref.uri);
            const node_hash = std.hash.Wyhash.hash(0, step.node_name);
            if (looping and clip.duration_s > 0) {
                const duration: f64 = @as(f64, clip.duration_s);
                const first_cycle_f = @floor(previous_time_s / duration);
                const last_cycle_f = @floor(next_time_s / duration);
                if (!std.math.isFinite(first_cycle_f) or first_cycle_f < 0 or first_cycle_f >= max_exact_cycle_f) {
                    if (first_evaluation or delta_s > 0 or next_time_s > previous_time_s) self.dropped_events += 1;
                    return;
                }
                const first_cycle: u64 = @intFromFloat(first_cycle_f);
                const truncated_range = !std.math.isFinite(last_cycle_f) or last_cycle_f > max_exact_cycle_f;
                const last_cycle: u64 = if (truncated_range)
                    max_exact_cycle
                else if (last_cycle_f < 0)
                    0
                else
                    @intFromFloat(last_cycle_f);
                var cycle: u64 = first_cycle;
                while (cycle <= last_cycle) {
                    cycle_visits += 1;
                    if (cycle_visits > marker_scan_budget) {
                        self.dropped_events += 1;
                        return;
                    }
                    const cycle_start = @as(f64, @floatFromInt(cycle)) * duration;
                    for (clip.events.items) |marker| {
                        marker_visits += 1;
                        if (marker_visits > marker_scan_budget) {
                            self.dropped_events += 1;
                            return;
                        }
                        const absolute_time = cycle_start + @as(f64, marker.time_s);
                        const crossed = (first_evaluation and absolute_time == 0) or
                            (absolute_time > previous_time_s and absolute_time <= next_time_s);
                        if (crossed) self.queueClipMarker(marker, node_hash, clip_hash);
                    }
                    if (cycle == last_cycle) break;
                    cycle += 1;
                }
                if (truncated_range) {
                    self.dropped_events += 1;
                    return;
                }
            } else {
                for (clip.events.items) |marker| {
                    marker_visits += 1;
                    if (marker_visits > marker_scan_budget) {
                        self.dropped_events += 1;
                        return;
                    }
                    const absolute_time = @as(f64, marker.time_s);
                    const crossed = (first_evaluation and absolute_time == 0) or
                        (absolute_time > previous_time_s and absolute_time <= next_time_s);
                    if (crossed) self.queueClipMarker(marker, node_hash, clip_hash);
                }
            }
        }
    }

    /// Copies marker data into the fixed queue so it stays valid independently of clip leases.
    fn queueClipMarker(self: *GraphInstance, marker: clip_mod.ClipEvent, node_hash: u64, clip_hash: u64) void {
        if (self.event_len == event_capacity) {
            self.dropped_events += 1;
            return;
        }
        if (marker.name.len > max_event_name_bytes or marker.payload.len > max_event_payload_bytes) {
            self.dropped_events += 1;
            return;
        }
        var event = ClipMarkerEvent{
            .name_len = @intCast(marker.name.len),
            .payload_len = @intCast(marker.payload.len),
            .time_s = marker.time_s,
            .node_hash = node_hash,
            .clip_hash = clip_hash,
        };
        @memcpy(event.name[0..marker.name.len], marker.name);
        @memcpy(event.payload[0..marker.payload.len], marker.payload);
        const tail = (self.event_head + self.event_len) % event_capacity;
        self.events[tail] = .{ .clip_marker = event };
        self.event_len += 1;
    }
};

const ParamLocation = struct {
    value: graph.ParamValue,
    step_index: usize,
    param_index: usize,
    override_index: usize,
};

fn findParam(plan: *const compiler.CompiledPlan, node_name: []const u8, param_name: []const u8) ?ParamLocation {
    var override_index: usize = 0;
    for (plan.steps, 0..) |step, step_index| {
        for (step.param_names, step.params, 0..) |name, value, param_index| {
            if (std.mem.eql(u8, step.node_name, node_name) and std.mem.eql(u8, name, param_name))
                return .{ .value = value, .step_index = step_index, .param_index = param_index, .override_index = override_index };
            override_index += 1;
        }
    }
    return null;
}

fn findStep(plan: *const compiler.CompiledPlan, node_name: []const u8, type_id: []const u8) ?*const compiler.Step {
    for (plan.steps) |*step| {
        if (std.mem.eql(u8, step.node_name, node_name) and std.mem.eql(u8, step.type_id, type_id)) return step;
    }
    return null;
}
