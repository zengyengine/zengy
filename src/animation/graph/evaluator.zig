//! Runs a `CompiledPlan` over reusable value slots (A08.2).
//!
//! `prepare` sizes the slot buffer. `reserveSkeleton` sizes the skeleton-pose storage, and is the only
//! other allocation: it runs for the first evaluation of a skeleton-producing plan and again only when the
//! Animator's bone count grows. `evaluate` gathers inputs into a fixed array owned by the evaluator, calls
//! each node's callback, and writes the result into a slot. In steady state it performs no heap allocation,
//! so repeated frames never grow memory.
//!
//! Root motion (`evaluateWithRootMotion`): next to each value slot the evaluator keeps the root-motion delta that
//! value carries. Before each callback it gathers the deltas of the node's inputs and resets the node's output delta
//! to zero; after the callback it stores the (sanitized) reported delta in the node's output slot. The delta of the
//! plan's output slot is the graph's root motion for the frame. Without a root target nothing is tracked and the
//! node context carries no root-motion storage, so evaluation is identical to `evaluateWithPoseAndMasks`.

const std = @import("std");
const graph = @import("graph.zig");
const node_registry = @import("node_registry.zig");
const compiler = @import("compiler.zig");
const pose_mod = @import("../pose.zig");

/// Root-motion delta carried by each value slot (see `node_registry.RootMotionDelta`).
pub const RootMotionDelta = node_registry.RootMotionDelta;

/// Result of `Evaluator.evaluateWithRootMotion`.
pub const RootMotionResult = struct {
    /// Graph result, as `evaluateWithPoseAndMasks` returns it. Valid until the next evaluation.
    value: graph.PinValue,
    /// Root-motion delta carried by the graph result for this frame. Zero when no root target was given.
    root_motion: RootMotionDelta = RootMotionDelta.zero,
};

/// Errors reported by `Evaluator.evaluate`, including every node callback error.
pub const EvalError = node_registry.NodeError || error{
    /// `prepare` has not been called for this plan, or it was prepared for a plan with fewer slots or less node state.
    PlanNotPrepared,
    /// The clip table is neither empty nor exactly one entry per plan step.
    ClipTableMismatch,
    /// A node with an output returned no value, or the plan has no output slot.
    MissingNodeOutput,
    /// The plan produces a skeleton pose, so the evaluation needs an Animator pose to size it, and none was given.
    /// Also reported by the skeleton source node when no pose is passed.
    MissingPoseSource,
    /// Growing the skeleton-pose storage failed. Nothing was evaluated; earlier evaluations are unaffected.
    OutOfMemory,
};

fn stateWordsFor(state_bytes: u32) usize {
    const bytes: usize = state_bytes;
    return (bytes / 16) + @intFromBool((bytes % 16) != 0);
}

/// Evaluates compiled plans. Owns its slot and skeleton storage; one evaluator should serve one plan at a time.
/// Not thread-safe.
pub const Evaluator = struct {
    /// Allocator used only by `prepare`, `reserveSkeleton` and `deinit`.
    allocator: std.mem.Allocator,
    /// Value slots, owned by the evaluator and sized by `prepare`.
    slots: []graph.PinValue = &.{},
    /// Skeleton-pose storage, owned by the evaluator. It holds `plan.slot_count` regions of `bone_count` poses,
    /// one region per slot, sized by `reserveSkeleton`. A region is valid for the output of its slot only.
    skeleton_storage: []graph.BonePose = &.{},
    /// Zero-initialized storage for persistent node-local value state, aligned in 16-byte words.
    node_state_storage: []u128 = &.{},
    /// Copy of `node_state_storage` taken before the steps run, restored when one of them fails.
    node_state_backup: []u128 = &.{},
    /// Scratch input array reused by every step. Entries are written before each callback reads them.
    input_buf: [graph.MAX_PINS_PER_NODE]?graph.PinValue = undefined,
    /// Root-motion delta carried by each value slot, owned by the evaluator and sized by `prepare`. Written only
    /// by `evaluateWithRootMotion` with a root target; an entry is valid for the output of its slot only.
    slot_root_motion: []RootMotionDelta = &.{},
    /// Scratch input deltas reused by every step when root motion is tracked.
    root_motion_input_buf: [graph.MAX_PINS_PER_NODE]RootMotionDelta = undefined,

    /// Creates an evaluator with no storage. Allocates nothing until `prepare`.
    pub fn init(allocator: std.mem.Allocator) Evaluator {
        return .{ .allocator = allocator };
    }

    /// Frees slot and skeleton storage.
    pub fn deinit(self: *Evaluator) void {
        if (self.slots.len > 0) self.allocator.free(self.slots);
        if (self.skeleton_storage.len > 0) self.allocator.free(self.skeleton_storage);
        if (self.node_state_storage.len > 0) self.allocator.free(self.node_state_storage);
        if (self.node_state_backup.len > 0) self.allocator.free(self.node_state_backup);
        if (self.slot_root_motion.len > 0) self.allocator.free(self.slot_root_motion);
        self.* = undefined;
    }

    /// Ensures skeleton storage covers `plan.slot_count` regions of `bone_count` poses. Allocates only when the
    /// current storage is too small, so repeating the call for the same size is free. Call during setup or
    /// prewarm; `evaluateWithPose` also calls it, so the first skeleton evaluation is the warm-up.
    /// Errors: `error.OutOfMemory`; the previous storage is kept on failure.
    pub fn reserveSkeleton(self: *Evaluator, plan: *const compiler.CompiledPlan, bone_count: usize) std.mem.Allocator.Error!void {
        if (!plan.uses_skeleton) return;
        const need = std.math.mul(usize, @as(usize, plan.slot_count), bone_count) catch return error.OutOfMemory;
        if (self.skeleton_storage.len >= need) return;
        const fresh = try self.allocator.alloc(graph.BonePose, need);
        if (self.skeleton_storage.len > 0) self.allocator.free(self.skeleton_storage);
        self.skeleton_storage = fresh;
    }

    /// Ensures slot, root-motion and node-state storage covers `plan`. Allocates only when the current storage is too
    /// small, so calling it again for the same plan is free. Transactional: all required allocations complete before
    /// replacing existing storage, so on `error.OutOfMemory` previously prepared storage and state remain intact.
    /// Call during setup or prewarm, not per frame.
    pub fn prepare(self: *Evaluator, plan: *const compiler.CompiledPlan) std.mem.Allocator.Error!void {
        var new_slots: ?[]graph.PinValue = null;
        errdefer if (new_slots) |s| self.allocator.free(s);
        if (self.slots.len < plan.slot_count) {
            const fresh = try self.allocator.alloc(graph.PinValue, plan.slot_count);
            @memset(fresh, graph.PinValue.zero(.scalar));
            new_slots = fresh;
        }

        var new_root_motion: ?[]RootMotionDelta = null;
        errdefer if (new_root_motion) |r| self.allocator.free(r);
        if (self.slot_root_motion.len < plan.slot_count) {
            const fresh = try self.allocator.alloc(RootMotionDelta, plan.slot_count);
            @memset(fresh, RootMotionDelta.zero);
            new_root_motion = fresh;
        }

        const state_words = stateWordsFor(plan.state_bytes);
        var new_backup: ?[]u128 = null;
        errdefer if (new_backup) |b| self.allocator.free(b);
        var new_state: ?[]u128 = null;
        errdefer if (new_state) |s| self.allocator.free(s);
        if (self.node_state_storage.len < state_words or self.node_state_backup.len < state_words) {
            const backup = try self.allocator.alloc(u128, state_words);
            new_backup = backup;
            const fresh = try self.allocator.alloc(u128, state_words);
            @memset(fresh, 0);
            new_state = fresh;
        }

        if (new_slots) |fresh| {
            if (self.slots.len > 0) self.allocator.free(self.slots);
            self.slots = fresh;
        }
        if (new_root_motion) |fresh| {
            if (self.slot_root_motion.len > 0) self.allocator.free(self.slot_root_motion);
            self.slot_root_motion = fresh;
        }
        if (new_state) |fresh| {
            if (self.node_state_storage.len > 0) self.allocator.free(self.node_state_storage);
            self.node_state_storage = fresh;
        }
        if (new_backup) |backup| {
            if (self.node_state_backup.len > 0) self.allocator.free(self.node_state_backup);
            self.node_state_backup = backup;
        }
    }

    /// Runs every step of `plan` once and returns the graph result. Equivalent to `evaluateWithPose`
    /// with no Animator pose. The value is valid until the next call. `clips` holds one optional
    /// payload per plan step, in step order. Pass an empty slice when no step has a clip parameter.
    /// `delta_s` and `time_s` reach each node through `NodeContext`. Does not allocate and does not
    /// mutate `plan`. Errors: `EvalError`. Evaluation stops at the first failing node,
    /// and node state is restored to what it was before the call.
    pub fn evaluate(
        self: *Evaluator,
        plan: *const compiler.CompiledPlan,
        clips: []const ?*const graph.AnimationClip,
        delta_s: f32,
        time_s: f64,
    ) EvalError!graph.PinValue {
        return self.evaluateWithPose(plan, clips, null, delta_s, time_s);
    }

    /// Like `evaluate`, and also makes `pose_source` available to nodes through `NodeContext.pose_source`.
    /// `pose_source` is borrowed for this call only; the evaluator never stores it. Pass `null` when no
    /// node reads an Animator pose. A plan with `uses_skeleton` needs `pose_source`: its bone count sizes the
    /// skeleton storage (`reserveSkeleton`). Errors: `EvalError`, including `MissingPoseSource`,
    /// `UnknownPoseTarget` and `OutOfMemory`.
    pub fn evaluateWithPose(
        self: *Evaluator,
        plan: *const compiler.CompiledPlan,
        clips: []const ?*const graph.AnimationClip,
        pose_source: ?*const pose_mod.PoseBuffer,
        delta_s: f32,
        time_s: f64,
    ) EvalError!graph.PinValue {
        return self.evaluateWithPoseAndMasks(plan, clips, pose_source, @splat(null), delta_s, time_s, null);
    }

    /// Like `evaluateWithPose`, and supplies per-layer runtime masks to skeleton layer nodes.
    pub fn evaluateWithPoseAndMasks(
        self: *Evaluator,
        plan: *const compiler.CompiledPlan,
        clips: []const ?*const graph.AnimationClip,
        pose_source: ?*const pose_mod.PoseBuffer,
        runtime_masks: [4]?@import("../player.zig").AnimationMask,
        delta_s: f32,
        time_s: f64,
        event_sink: ?node_registry.EventSink,
    ) EvalError!graph.PinValue {
        const result = try self.evaluateWithRootMotion(plan, clips, pose_source, runtime_masks, delta_s, time_s, event_sink, null);
        return result.value;
    }

    /// Like `evaluateWithPoseAndMasks`, and also tracks root motion for the bone `root_motion_target`: each node
    /// receives its inputs' deltas and may report its own (`NodeContext.reportRootMotion`), and the result carries
    /// the delta of the plan's output value. Pass `null` to track nothing; the result's delta is then zero and the
    /// evaluation is identical to `evaluateWithPoseAndMasks`. Poses never depend on root-motion tracking.
    /// Does not allocate except for the skeleton warm-up documented on `evaluateWithPose`.
    /// Errors: `EvalError`, as `evaluateWithPoseAndMasks`; node state is restored on failure.
    pub fn evaluateWithRootMotion(
        self: *Evaluator,
        plan: *const compiler.CompiledPlan,
        clips: []const ?*const graph.AnimationClip,
        pose_source: ?*const pose_mod.PoseBuffer,
        runtime_masks: [4]?@import("../player.zig").AnimationMask,
        delta_s: f32,
        time_s: f64,
        event_sink: ?node_registry.EventSink,
        root_motion_target: ?graph.TargetId,
    ) EvalError!RootMotionResult {
        // Validate the whole plan before executing any step, so revoked owners
        // cannot leave preceding nodes partially evaluated.
        for (plan.steps) |step| {
            if (step.lifetime) |lifetime| {
                if (!lifetime.isActive()) return error.NodeOwnerRevoked;
            }
        }
        const required_state_words = stateWordsFor(plan.state_bytes);
        if (self.slots.len < plan.slot_count or
            self.slot_root_motion.len < plan.slot_count or
            self.node_state_storage.len < required_state_words or
            self.node_state_backup.len < required_state_words or
            self.node_state_backup.len < self.node_state_storage.len or
            (plan.output_slot != graph.NO_SLOT and plan.output_slot >= self.slots.len))
        {
            return error.PlanNotPrepared;
        }
        const state_bytes_len = std.mem.sliceAsBytes(self.node_state_storage).len;
        for (plan.steps) |step| {
            if (step.state_size != 0) {
                const end = std.math.add(usize, step.state_offset, step.state_size) catch return error.PlanNotPrepared;
                if (end > state_bytes_len) return error.PlanNotPrepared;
            }
        }
        if (clips.len != 0 and clips.len != plan.steps.len) return error.ClipTableMismatch;
        if (plan.output_slot == graph.NO_SLOT) return error.MissingNodeOutput;
        const bone_count: usize = if (plan.uses_skeleton) blk: {
            const source = pose_source orelse return error.MissingPoseSource;
            try self.reserveSkeleton(plan, source.bone_count);
            break :blk source.bone_count;
        } else 0;

        // Stateful nodes write in place, so a later failure has to undo what earlier steps stored.
        const state = self.node_state_storage;
        const backup = self.node_state_backup[0..state.len];
        @memcpy(backup, state);
        errdefer @memcpy(state, backup);

        for (plan.steps, 0..) |step, k| {
            const inputs = self.input_buf[0..step.input_slots.len];
            for (step.input_slots, inputs) |slot, *dst| {
                dst.* = if (slot == graph.NO_SLOT) null else self.slots[slot];
            }
            const skeleton_out: ?[]graph.BonePose = if (step.output_type == graph.PinType.skeleton_pose)
                self.skeletonRegion(step.output_slot, bone_count)
            else
                null;
            var step_root_motion = RootMotionDelta.zero;
            const tracking = root_motion_target != null;
            const input_root_motion = self.root_motion_input_buf[0..if (tracking) step.input_slots.len else 0];
            for (step.input_slots[0..input_root_motion.len], input_root_motion) |slot, *dst| {
                dst.* = if (slot == graph.NO_SLOT) RootMotionDelta.zero else self.slot_root_motion[slot];
            }
            const ctx = node_registry.NodeContext{
                .inputs = inputs,
                .params = step.params,
                .clip = if (clips.len == 0) null else clips[k],
                .delta_s = delta_s,
                .time_s = time_s,
                .pose_source = pose_source,
                .runtime_masks = runtime_masks,
                .skeleton_out = skeleton_out,
                .node_state = if (step.state_size == 0) &.{} else self.nodeState(step),
                .event_sink = event_sink,
                .node_hash = std.hash.Wyhash.hash(0, step.node_name),
                .root_motion_target = root_motion_target,
                .input_root_motion = input_root_motion,
                .root_motion_out = if (tracking) &step_root_motion else null,
            };
            const produced = try step.evaluate(&ctx);
            if (step.output_slot == graph.NO_SLOT) continue;
            if (tracking) self.slot_root_motion[step.output_slot] = step_root_motion.sanitized();
            const value = produced orelse return error.MissingNodeOutput;
            if (skeleton_out) |region| {
                // The slot always points at the region the evaluator provided, whatever slice the callback
                // returned, so a skeleton value can never alias storage that a later step will overwrite.
                if (std.meta.activeTag(value) != .skeleton_pose) return error.ValueTypeMismatch;
                self.slots[step.output_slot] = .{ .skeleton_pose = region };
            } else {
                self.slots[step.output_slot] = value;
            }
        }
        return .{
            .value = self.slots[plan.output_slot],
            .root_motion = if (root_motion_target != null) self.slot_root_motion[plan.output_slot] else RootMotionDelta.zero,
        };
    }

    /// Returns the skeleton region of `slot` for `bone_count` bones. The caller guarantees `reserveSkeleton`
    /// covered `slot` with this bone count. Does not allocate.
    fn skeletonRegion(self: *Evaluator, slot: u32, bone_count: usize) []graph.BonePose {
        const start = @as(usize, slot) * bone_count;
        return self.skeleton_storage[start..][0..bone_count];
    }

    /// Returns the aligned persistent state slice for one plan step. The plan offsets and storage size were
    /// validated during compilation and allocated by `prepare`.
    fn nodeState(self: *Evaluator, step: compiler.Step) []u8 {
        const bytes = std.mem.sliceAsBytes(self.node_state_storage);
        return bytes[step.state_offset..][0..step.state_size];
    }

    fn nodeStateConst(self: *const Evaluator, step: compiler.Step) []const u8 {
        const bytes = std.mem.sliceAsBytes(self.node_state_storage);
        return bytes[step.state_offset..][0..step.state_size];
    }

    /// Copies persistent bytes between matching steps. Caller validates node identity and declared state size.
    pub fn copyStepStateFrom(
        self: *Evaluator,
        _: *const compiler.CompiledPlan,
        destination: compiler.Step,
        source_eval: *const Evaluator,
        _: *const compiler.CompiledPlan,
        source: compiler.Step,
    ) void {
        @memcpy(self.nodeState(destination), source_eval.nodeStateConst(source));
    }
};
