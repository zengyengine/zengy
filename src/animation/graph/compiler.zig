//! Graph validation and compilation into a flat, deterministic evaluation plan (A08.1).

const std = @import("std");
const graph = @import("graph.zig");
const asset_mod = @import("asset.zig");
const node_registry = @import("node_registry.zig");

const AnimationGraphAsset = asset_mod.AnimationGraphAsset;
const NodeRegistry = node_registry.NodeRegistry;
const NodeEvaluateFn = node_registry.NodeEvaluateFn;

/// Errors reported by `compileGraph`. On failure the optional `Diagnostics` names the element involved.
pub const CompileError = error{
    /// A referenced node's callback owner was revoked; its validator is not invoked.
    NodeOwnerRevoked,
    /// Scratch or plan storage could not be allocated.
    OutOfMemory,
    /// `AnimationGraphAsset.schema_version` is not `graph.SCHEMA_VERSION`.
    UnsupportedSchemaVersion,
    /// More nodes or edges than `graph.MAX_NODES` / `graph.MAX_EDGES`.
    GraphTooLarge,
    /// A node name is not a valid identifier.
    InvalidNodeName,
    /// Two nodes share a name.
    DuplicateNodeName,
    /// A node names a type that is not in the registry.
    UnknownNodeType,
    /// A parameter override names a parameter the node type does not declare.
    UnknownParam,
    /// The same parameter is overridden twice on one node.
    DuplicateParam,
    /// A parameter override or default has a kind different from the declaration.
    ParamTypeMismatch,
    /// A parameter has no override and no default.
    MissingRequiredParam,
    /// A clip parameter holds a URI that fails the A05 syntax check (`AssetRef.validate`).
    InvalidAssetUri,
    /// A node's parameter validator found thresholds out of order, for example `t0 > t1` (`NodeValidateFn`).
    UnsortedThresholds,
    /// A node's parameter validator rejected a value, for example a NaN or non-finite threshold (`NodeValidateFn`).
    InvalidParamValue,
    /// An edge names a node that does not exist.
    UnknownNode,
    /// An edge names a pin that does not exist with that direction on that node.
    UnknownPin,
    /// The source pin type differs from the destination pin type.
    PinTypeMismatch,
    /// Two edges feed the same input pin.
    DuplicateInputEdge,
    /// A required input pin is not connected.
    MissingRequiredInput,
    /// The output name is empty or names no node.
    MissingOutput,
    /// The output node has an output pin, or no input pin to read the result from.
    InvalidOutputNode,
    /// The dataflow contains a cycle, including a self-loop. `Diagnostics.node` names the first
    /// unplaced node in declaration order, which may sit downstream of the cycle.
    CycleDetected,
};

/// One evaluation step of a compiled plan. Steps are stored in topological order.
pub const Step = struct {
    /// Retained callback generation, or `null` for callbacks with static lifetime.
    lifetime: ?*node_registry.NodeLifetime = null,
    /// Index of the node in `AnimationGraphAsset.nodes` (declaration order).
    node_index: u32,
    /// Stable graph-local name of this node, used to address its instance parameters.
    node_name: []const u8,
    /// Index of the node type in the registry the plan was compiled against. Informational.
    descriptor_index: u32,
    /// Stable type ID of the node (`NodeDescriptor.id`), copied into the plan. Hashed by the fingerprint.
    type_id: []const u8,
    /// Evaluate callback copied from the descriptor when the plan was compiled.
    evaluate: NodeEvaluateFn,
    /// Slot holding each input pin's value, in descriptor pin order. `graph.NO_SLOT` when unconnected.
    input_slots: []const u32,
    /// Slot that receives this node's output, or `graph.NO_SLOT` for a node without an output.
    output_slot: u32,
    /// Pin type of this node's output, or `null` for a node without an output. A `skeleton_pose` output
    /// makes the evaluator provide `NodeContext.skeleton_out`.
    output_type: ?graph.PinType,
    /// Resolved parameters in descriptor parameter order: overrides applied, defaults filled in.
    params: []graph.ParamValue,
    /// Parameter names aligned with `params` in descriptor order.
    param_names: []const []const u8,
    /// Byte offset into instance-owned aligned state storage, or `graph.NO_SLOT` for a stateless node.
    state_offset: u32,
    /// Number of zero-initialized state bytes declared by this node.
    state_size: u16,
};

/// Flat evaluation plan. Owns every slice/string and retains each callback lifetime it references.
pub const CompiledPlan = struct {
    /// Storage for `steps`, their slot lists and parameter copies.
    arena: std.heap.ArenaAllocator,
    /// Revision of the asset the plan was compiled from.
    source_revision: u64,
    /// Steps in evaluation order. Equal inputs always produce equal orders.
    steps: []const Step,
    /// Number of value slots the evaluator needs. Slots are reused once no later step reads them
    /// (the buffer lifetime plan), so this can be smaller than the number of produced values.
    slot_count: u32,
    /// Slot holding the graph result after every step has run.
    output_slot: u32,
    /// Pin type of the graph result, taken from the output node's input pin. Consumers that need a
    /// specific type check it before evaluating: the bone bridge needs `.pose`, the skeleton bridge `.skeleton_pose`.
    output_type: graph.PinType,
    /// `true` when any step produces a `skeleton_pose`. The evaluator then needs an Animator pose (for its
    /// bone count) and keeps skeleton storage; a plan with `false` needs neither.
    uses_skeleton: bool,
    /// Total bytes needed for node state. Evaluator storage rounds this up to its 16-byte alignment.
    state_bytes: u32,

    /// Frees the plan and releases callback lifetimes without invoking owner code.
    /// The plan holds no references into the asset or the registry.
    pub fn deinit(self: *CompiledPlan) void {
        for (self.steps) |step| {
            if (step.lifetime) |lifetime| lifetime.release();
        }
        self.arena.deinit();
        self.* = undefined;
    }

    /// Hash over the plan's observable content: source revision, step order, slots, node type IDs, pin
    /// types and resolved parameters. Equal plans give equal fingerprints, and a change of node type or of
    /// pin type changes the fingerprint. Does not allocate.
    pub fn fingerprint(self: *const CompiledPlan) u64 {
        var h = std.hash.Wyhash.init(0x7a656e67795f6138);
        hashInt(&h, u64, self.source_revision);
        hashInt(&h, u32, self.slot_count);
        hashInt(&h, u32, self.output_slot);
        hashInt(&h, u32, self.state_bytes);
        hashInt(&h, u32, @backingInt(self.output_type));
        hashInt(&h, u64, self.steps.len);
        for (self.steps) |step| {
            hashInt(&h, u32, step.node_index);
            hashInt(&h, u64, step.node_name.len);
            h.update(step.node_name);
            hashInt(&h, u32, step.descriptor_index);
            hashInt(&h, u64, step.type_id.len);
            h.update(step.type_id);
            hashInt(&h, u32, if (step.output_type) |t| @backingInt(t) else std.math.maxInt(u32));
            hashInt(&h, u32, step.output_slot);
            hashInt(&h, u64, step.input_slots.len);
            for (step.input_slots) |slot| hashInt(&h, u32, slot);
            hashInt(&h, u64, step.params.len);
            hashInt(&h, u32, step.state_offset);
            hashInt(&h, u16, step.state_size);
            for (step.params, step.param_names) |param, name| {
                hashInt(&h, u64, name.len);
                h.update(name);
                hashParam(&h, param);
            }
        }
        return h.final();
    }
};

/// Validates `asset` against `registry` and builds a `CompiledPlan`.
///
/// Checks run in this order: schema version, size limits, node names and types, parameters (including each
/// descriptor's `validate` hook, `NodeValidateFn`), edges (endpoints, pin names, pin types, duplicate
/// sources), required inputs, the output node, and cycles. Steps are ordered by a Kahn sort that always takes the lowest declaration index among
/// ready nodes. Slots are assigned by liveness: a slot is reused after its last reader.
///
/// Nodes that do not reach the output are still validated and still evaluated: there is no dead-node
/// pruning yet.
///
/// `child` provides the plan's memory, and the returned plan owns it. Scratch memory is freed before
/// returning. `diagnostics`, when given, is written only on failure. Errors: `CompileError`.
pub fn compileGraph(
    child: std.mem.Allocator,
    registry: *const NodeRegistry,
    asset: *const AnimationGraphAsset,
    diagnostics: ?*graph.Diagnostics,
) CompileError!CompiledPlan {
    if (asset.schema_version != graph.SCHEMA_VERSION) return fail(diagnostics, error.UnsupportedSchemaVersion, "", "", "");
    if (asset.nodes.len > graph.MAX_NODES or asset.edges.len > graph.MAX_EDGES) {
        return fail(diagnostics, error.GraphTooLarge, "", "", "");
    }

    var scratch = std.heap.ArenaAllocator.init(child);
    defer scratch.deinit();
    const tmp = scratch.allocator();

    var plan_arena = std.heap.ArenaAllocator.init(child);
    errdefer plan_arena.deinit();
    const out = plan_arena.allocator();

    const n = asset.nodes.len;

    // Names and types.
    const type_of = try tmp.alloc(u32, n);
    var names: std.StringHashMapUnmanaged(u32) = .empty;
    try names.ensureTotalCapacity(tmp, @intCast(n));
    for (asset.nodes, 0..) |node, i| {
        if (!graph.isValidIdentifier(node.name)) return fail(diagnostics, error.InvalidNodeName, node.name, "", "");
        const gop = names.getOrPutAssumeCapacity(node.name);
        if (gop.found_existing) return fail(diagnostics, error.DuplicateNodeName, node.name, "", "");
        gop.value_ptr.* = @intCast(i);
        type_of[i] = registry.find(node.type_id) orelse return fail(diagnostics, error.UnknownNodeType, node.name, "", "");
        if (registry.get(type_of[i]).lifetime) |lifetime| {
            if (!lifetime.isActive()) return fail(diagnostics, error.NodeOwnerRevoked, node.name, "", "");
        }
    }
    const out_type = try tmp.alloc(?graph.PinType, n);
    for (type_of, out_type) |t, *dst| {
        dst.* = if (registry.get(t).output) |pin| pin.pin_type else null;
    }

    // Parameters: overrides first, then defaults for everything not overridden.
    const resolved = try out.alloc([]graph.ParamValue, n);
    for (asset.nodes, 0..) |node, i| {
        const desc = registry.get(type_of[i]);
        const values = try out.alloc(graph.ParamValue, desc.params.len);
        const set = try tmp.alloc(bool, desc.params.len);
        @memset(set, false);
        for (node.params) |p| {
            const j = node_registry.findParam(desc, p.name) orelse return fail(diagnostics, error.UnknownParam, node.name, "", p.name);
            if (set[j]) return fail(diagnostics, error.DuplicateParam, node.name, "", p.name);
            if (std.meta.activeTag(p.value) != desc.params[j].kind) {
                return fail(diagnostics, error.ParamTypeMismatch, node.name, "", p.name);
            }
            values[j] = try graph.cloneParamValue(out, p.value);
            set[j] = true;
        }
        for (desc.params, 0..) |param, j| {
            if (set[j]) continue;
            const default = param.default orelse return fail(diagnostics, error.MissingRequiredParam, node.name, "", param.name);
            values[j] = try graph.cloneParamValue(out, default);
        }
        for (values, desc.params) |value, param| {
            switch (value) {
                .clip => |ref| ref.validate() catch return fail(diagnostics, error.InvalidAssetUri, node.name, "", param.name),
                else => {},
            }
        }
        if (desc.validate) |validate| {
            validate(values) catch |err| return fail(diagnostics, err, node.name, "", "");
        }
        resolved[i] = values;
    }

    // Edges: endpoints, pin names, pin types and duplicate sources.
    const input_from = try tmp.alloc([]u32, n);
    const remaining = try tmp.alloc(u32, n);
    @memset(remaining, 0);
    for (input_from, 0..) |*row, i| {
        row.* = try tmp.alloc(u32, registry.get(type_of[i]).inputs.len);
        @memset(row.*, graph.NO_SLOT);
    }
    for (asset.edges) |edge| {
        const from = names.get(edge.from) orelse return fail(diagnostics, error.UnknownNode, edge.from, edge.from_pin, "");
        const to = names.get(edge.to) orelse return fail(diagnostics, error.UnknownNode, edge.to, edge.to_pin, "");
        const source = registry.get(type_of[from]);
        const target = registry.get(type_of[to]);
        const src_pin = source.output orelse return fail(diagnostics, error.UnknownPin, edge.from, edge.from_pin, "");
        if (!std.mem.eql(u8, src_pin.name, edge.from_pin)) return fail(diagnostics, error.UnknownPin, edge.from, edge.from_pin, "");
        const j = node_registry.findInput(target, edge.to_pin) orelse return fail(diagnostics, error.UnknownPin, edge.to, edge.to_pin, "");
        if (target.inputs[j].pin_type != src_pin.pin_type) return fail(diagnostics, error.PinTypeMismatch, edge.to, edge.to_pin, "");
        if (input_from[to][j] != graph.NO_SLOT) return fail(diagnostics, error.DuplicateInputEdge, edge.to, edge.to_pin, "");
        input_from[to][j] = from;
        remaining[from] += 1;
    }

    for (0..n) |i| {
        const desc = registry.get(type_of[i]);
        for (desc.inputs, 0..) |pin, j| {
            if (pin.required and input_from[i][j] == graph.NO_SLOT) {
                return fail(diagnostics, error.MissingRequiredInput, asset.nodes[i].name, pin.name, "");
            }
        }
    }

    // Output node: exists, is a sink with at least one input, and its first input is connected.
    if (asset.output.len == 0) return fail(diagnostics, error.MissingOutput, "", "", "");
    const out_node = names.get(asset.output) orelse return fail(diagnostics, error.MissingOutput, asset.output, "", "");
    const out_desc = registry.get(type_of[out_node]);
    if (out_desc.output != null or out_desc.inputs.len == 0) {
        return fail(diagnostics, error.InvalidOutputNode, asset.output, "", "");
    }
    const result_source = input_from[out_node][0];
    if (result_source == graph.NO_SLOT) return fail(diagnostics, error.MissingOutput, asset.output, out_desc.inputs[0].name, "");

    // Topological order: Kahn with the lowest declaration index first among ready nodes.
    const order = try tmp.alloc(u32, n);
    const placed = try tmp.alloc(bool, n);
    @memset(placed, false);
    for (0..n) |k| {
        const next = nextReady(input_from, placed) orelse {
            const stuck = firstUnplaced(placed) orelse unreachable;
            return fail(diagnostics, error.CycleDetected, asset.nodes[stuck].name, "", "");
        };
        placed[next] = true;
        order[k] = @intCast(next);
    }

    // Buffer lifetime plan. A slot is released after its last reader in the order. The output
    // producer is never released, so the result survives to the end of the plan. Released slots are
    // reused only by values of the same storage class (see `FreeSlots`).
    const slot_of = try tmp.alloc(u32, n);
    @memset(slot_of, graph.NO_SLOT);
    var free: FreeSlots = .{};
    var next_slot: u32 = 0;
    var uses_skeleton = false;
    for (order) |p| {
        if (out_type[p]) |pin_type| {
            if (pin_type == .skeleton_pose) uses_skeleton = true;
            slot_of[p] = free.of(pin_type).pop() orelse blk: {
                next_slot += 1;
                break :blk next_slot - 1;
            };
        }
        for (input_from[p]) |src| {
            if (src == graph.NO_SLOT) continue;
            remaining[src] -= 1;
            if (remaining[src] == 0 and src != result_source) try free.of(out_type[src].?).append(tmp, slot_of[src]);
        }
        // A value nobody reads is released right after it is produced.
        if (out_type[p]) |pin_type| {
            if (remaining[p] == 0 and p != result_source) try free.of(pin_type).append(tmp, slot_of[p]);
        }
    }

    const steps = try out.alloc(Step, n);
    var total_state_bytes: usize = 0;
    for (order, 0..) |p, k| {
        const desc = registry.get(type_of[p]);
        const slots = try out.alloc(u32, desc.inputs.len);
        for (input_from[p], slots) |src, *slot| {
            slot.* = if (src == graph.NO_SLOT) graph.NO_SLOT else slot_of[src];
        }
        steps[k] = .{
            .lifetime = desc.lifetime,
            .node_index = p,
            .node_name = try out.dupe(u8, asset.nodes[p].name),
            .descriptor_index = type_of[p],
            .type_id = try out.dupe(u8, desc.id),
            .evaluate = desc.evaluate,
            .input_slots = slots,
            .output_slot = slot_of[p],
            .output_type = out_type[p],
            .params = resolved[p],
            .param_names = blk: {
                const parameter_names = try out.alloc([]const u8, desc.params.len);
                for (desc.params, parameter_names) |param, *name| name.* = try out.dupe(u8, param.name);
                break :blk parameter_names;
            },
            .state_offset = if (desc.state_size == 0) graph.NO_SLOT else blk: {
                total_state_bytes = std.mem.alignForward(usize, total_state_bytes, 16);
                const offset: u32 = @intCast(total_state_bytes);
                total_state_bytes += desc.state_size;
                break :blk offset;
            },
            .state_size = @intCast(desc.state_size),
        };
    }

    // Retain only after every fallible allocation succeeds, so failed compilation
    // never leaves references behind. No owner callback runs during teardown.
    for (steps) |step| {
        if (step.lifetime) |lifetime| lifetime.retain();
    }
    return .{
        .arena = plan_arena,
        .source_revision = asset.revision,
        .steps = steps,
        .slot_count = next_slot,
        .output_slot = slot_of[result_source],
        .output_type = out_desc.inputs[0].pin_type,
        .uses_skeleton = uses_skeleton,
        .state_bytes = @intCast(total_state_bytes),
    };
}

/// Released slot indices, kept apart by storage class. Skeleton slots are sized per evaluation by the
/// evaluator, so a slot that once held a bone pose or scalar is never handed to a skeleton value, and
/// the reverse. Non-skeleton graphs use only `values`, which gives the same numbering as a single list.
const FreeSlots = struct {
    values: std.ArrayList(u32) = .empty,
    skeleton: std.ArrayList(u32) = .empty,

    /// Returns the free list for values of `pin_type`.
    fn of(self: *FreeSlots, pin_type: graph.PinType) *std.ArrayList(u32) {
        return switch (pin_type) {
            .scalar, .pose => &self.values,
            .skeleton_pose => &self.skeleton,
        };
    }
};

fn fail(diagnostics: ?*graph.Diagnostics, err: CompileError, node: []const u8, pin: []const u8, param: []const u8) CompileError {
    if (diagnostics) |d| d.* = .{ .node = node, .pin = pin, .param = param };
    return err;
}

/// Lowest-index node that is unplaced and whose producers are all placed.
fn nextReady(input_from: []const []u32, placed: []const bool) ?usize {
    for (placed, 0..) |done, i| {
        if (done) continue;
        for (input_from[i]) |src| {
            if (src != graph.NO_SLOT and !placed[src]) break;
        } else return i;
    }
    return null;
}

fn firstUnplaced(placed: []const bool) ?usize {
    for (placed, 0..) |done, i| {
        if (!done) return i;
    }
    return null;
}

fn hashInt(h: *std.hash.Wyhash, comptime T: type, value: T) void {
    var bytes: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &bytes, value, .little);
    h.update(&bytes);
}

fn hashParam(h: *std.hash.Wyhash, param: graph.ParamValue) void {
    hashInt(h, u32, @backingInt(std.meta.activeTag(param)));
    switch (param) {
        .scalar => |v| hashInt(h, u32, @bitCast(v)),
        .pose => |v| {
            for (v.translation) |x| hashInt(h, u32, @bitCast(x));
            for (v.rotation) |x| hashInt(h, u32, @bitCast(x));
            for (v.scale) |x| hashInt(h, u32, @bitCast(x));
        },
        .target => |v| hashInt(h, u64, v),
        .clip => |ref| {
            hashInt(h, u64, ref.uri.len);
            h.update(ref.uri);
        },
    }
}
