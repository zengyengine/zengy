//! Runs a `CompiledPlan` over reusable value slots (A08.2).
//!
//! `prepare` sizes the slot buffer, and is the only allocation. `evaluate` gathers inputs into a
//! fixed array owned by the evaluator, calls each node's callback, and writes the result into a
//! slot. It performs no heap allocation, so repeated frames never grow memory.

const std = @import("std");
const graph = @import("graph.zig");
const node_registry = @import("node_registry.zig");
const compiler = @import("compiler.zig");
const pose_mod = @import("../pose.zig");

/// Errors reported by `Evaluator.evaluate`, including every node callback error.
pub const EvalError = node_registry.NodeError || error{
    /// `prepare` has not been called for this plan, or it was prepared for a smaller plan.
    PlanNotPrepared,
    /// The clip table is neither empty nor exactly one entry per plan step.
    ClipTableMismatch,
    /// A node with an output returned no value, or the plan has no output slot.
    MissingNodeOutput,
};

/// Evaluates compiled plans. Owns its slot storage; one evaluator should serve one plan at a time.
/// Not thread-safe.
pub const Evaluator = struct {
    /// Allocator used only by `prepare` and `deinit`.
    allocator: std.mem.Allocator,
    /// Value slots, owned by the evaluator and sized by `prepare`.
    slots: []graph.PinValue = &.{},
    /// Scratch input array reused by every step. Entries are written before each callback reads them.
    input_buf: [graph.MAX_PINS_PER_NODE]?graph.PinValue = undefined,

    /// Creates an evaluator with no storage. Allocates nothing until `prepare`.
    pub fn init(allocator: std.mem.Allocator) Evaluator {
        return .{ .allocator = allocator };
    }

    /// Frees slot storage.
    pub fn deinit(self: *Evaluator) void {
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.* = undefined;
    }

    /// Ensures slot storage covers `plan.slot_count`. Allocates only when the current storage is too
    /// small, so calling it again for the same plan is free. Call during setup or prewarm, not per frame.
    /// Errors: `error.OutOfMemory`; the previous storage is kept on failure.
    pub fn prepare(self: *Evaluator, plan: *const compiler.CompiledPlan) std.mem.Allocator.Error!void {
        if (self.slots.len >= plan.slot_count) return;
        const fresh = try self.allocator.alloc(graph.PinValue, plan.slot_count);
        @memset(fresh, graph.PinValue.zero(.scalar));
        if (self.slots.len > 0) self.allocator.free(self.slots);
        self.slots = fresh;
    }

    /// Runs every step of `plan` once and returns the graph result. Equivalent to `evaluateWithPose`
    /// with no Animator pose. The value is valid until the next call. `clips` holds one optional
    /// payload per plan step, in step order. Pass an empty slice when no step has a clip parameter.
    /// `delta_s` and `time_s` reach each node through `NodeContext`. Does not allocate and does not
    /// mutate `plan`. Errors: `EvalError`. Evaluation stops at the first failing node.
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
    /// node reads an Animator pose. Errors: `EvalError`, including `MissingPoseSource` and `UnknownPoseTarget`.
    pub fn evaluateWithPose(
        self: *Evaluator,
        plan: *const compiler.CompiledPlan,
        clips: []const ?*const graph.AnimationClip,
        pose_source: ?*const pose_mod.PoseBuffer,
        delta_s: f32,
        time_s: f64,
    ) EvalError!graph.PinValue {
        if (self.slots.len < plan.slot_count) return error.PlanNotPrepared;
        if (clips.len != 0 and clips.len != plan.steps.len) return error.ClipTableMismatch;
        if (plan.output_slot == graph.NO_SLOT) return error.MissingNodeOutput;

        for (plan.steps, 0..) |step, k| {
            const inputs = self.input_buf[0..step.input_slots.len];
            for (step.input_slots, inputs) |slot, *dst| {
                dst.* = if (slot == graph.NO_SLOT) null else self.slots[slot];
            }
            const ctx = node_registry.NodeContext{
                .inputs = inputs,
                .params = step.params,
                .clip = if (clips.len == 0) null else clips[k],
                .delta_s = delta_s,
                .time_s = time_s,
                .pose_source = pose_source,
            };
            const produced = try step.evaluate(&ctx);
            if (step.output_slot != graph.NO_SLOT) {
                self.slots[step.output_slot] = produced orelse return error.MissingNodeOutput;
            }
        }
        return self.slots[plan.output_slot];
    }
};
