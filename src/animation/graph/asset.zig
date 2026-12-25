//! Immutable graph description and its builder (A08.1).
//!
//! `GraphBuilder` is an authoring helper and performs no structural validation. Duplicate names,
//! unknown types, pin types, missing inputs and cycles are rejected by `compileGraph`, so an
//! invalid graph can be built and then rejected with a precise error.

const std = @import("std");
const graph = @import("graph.zig");

/// One node instance: a stable name plus the registered type it instantiates.
pub const Node = struct {
    /// Stable node ID, unique within the graph. Edges and the output name nodes by this value.
    name: []const u8,
    /// `NodeDescriptor.id` of the registered type, for example `builtin.blend`.
    type_id: []const u8,
    /// Parameter overrides. Parameters not listed take the descriptor default.
    params: []const Param = &.{},
};

/// Named parameter override on a node.
pub const Param = struct {
    /// Parameter name declared by the node type.
    name: []const u8,
    /// Override value. Its kind must match the declared parameter kind.
    value: graph.ParamValue,
};

/// Connection from one node's output pin to another node's input pin.
pub const Edge = struct {
    /// Source node name.
    from: []const u8,
    /// Source output pin name (the node's single output).
    from_pin: []const u8,
    /// Destination node name.
    to: []const u8,
    /// Destination input pin name.
    to_pin: []const u8,
};

/// Pin record of a parsed text document, kept until the pins are checked against a node registry.
pub const DeclaredPin = struct {
    /// Index of the node in `AnimationGraphAsset.nodes`.
    node: u32,
    /// `true` for the output pin, `false` for an input pin.
    output: bool,
    name: []const u8,
    pin_type: graph.PinType,
};

/// Graph asset: nodes, edges, the output node and a revision counter.
///
/// Owns every string and slice through `arena`; `deinit` frees them. Once built, the asset is not
/// mutated by the framework. A `CompiledPlan` copies what it needs, so a plan may outlive the asset.
pub const AnimationGraphAsset = struct {
    /// Schema version. Must equal `graph.SCHEMA_VERSION` to compile.
    schema_version: u32 = graph.SCHEMA_VERSION,
    /// Author-maintained revision. Instances can compare it to detect a changed graph.
    revision: u64 = 1,
    /// Nodes in declaration order. The order breaks ties when the plan is built.
    nodes: []const Node,
    /// Edges in declaration order.
    edges: []const Edge,
    /// Name of the node whose single input is the graph result.
    output: []const u8,
    /// Pin records, in document order, of an asset read by `graph_format.parse` that `graph_format.validate` has not
    /// checked yet. `null` for every other asset.
    declared_pins: ?[]const DeclaredPin = null,
    /// Storage for every string and slice above.
    arena: std.heap.ArenaAllocator,

    /// Frees all memory owned by the asset and invalidates it.
    pub fn deinit(self: *AnimationGraphAsset) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Builds an `AnimationGraphAsset`. All strings are copied into the builder's arena.
///
/// Errors from the builder methods are `error.OutOfMemory` only. After `finish` the builder is
/// empty again, so `deinit` remains safe to call afterwards.
pub const GraphBuilder = struct {
    child: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    output: []const u8 = "",
    revision: u64 = 1,

    /// Creates an empty builder. Memory is requested from `child` on first use.
    pub fn init(child: std.mem.Allocator) GraphBuilder {
        return .{ .child = child, .arena = std.heap.ArenaAllocator.init(child) };
    }

    /// Frees the builder's memory. Safe to call before or after `finish`.
    pub fn deinit(self: *GraphBuilder) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// Appends a node named `name` of registered type `type_id`, with parameter overrides `params`.
    /// Everything is copied. No validation happens here; `compileGraph` reports bad input.
    /// Errors: `error.OutOfMemory`.
    pub fn addNode(self: *GraphBuilder, name: []const u8, type_id: []const u8, params: []const Param) std.mem.Allocator.Error!void {
        const a = self.arena.allocator();
        const owned_params = try a.alloc(Param, params.len);
        for (params, owned_params) |src, *dst| {
            dst.* = .{
                .name = try a.dupe(u8, src.name),
                .value = try graph.cloneParamValue(a, src.value),
            };
        }
        try self.nodes.append(a, .{
            .name = try a.dupe(u8, name),
            .type_id = try a.dupe(u8, type_id),
            .params = owned_params,
        });
    }

    /// Adds an edge from `from`'s pin `from_pin` to `to`'s pin `to_pin`. Node names are copied.
    /// Errors: `error.OutOfMemory`.
    pub fn connect(self: *GraphBuilder, from: []const u8, from_pin: []const u8, to: []const u8, to_pin: []const u8) std.mem.Allocator.Error!void {
        const a = self.arena.allocator();
        try self.edges.append(a, .{
            .from = try a.dupe(u8, from),
            .from_pin = try a.dupe(u8, from_pin),
            .to = try a.dupe(u8, to),
            .to_pin = try a.dupe(u8, to_pin),
        });
    }

    /// Names the node whose input is the graph result. Replaces any earlier choice.
    /// Errors: `error.OutOfMemory`.
    pub fn setOutput(self: *GraphBuilder, name: []const u8) std.mem.Allocator.Error!void {
        self.output = try self.arena.allocator().dupe(u8, name);
    }

    /// Moves the built graph into an asset that owns the memory, and resets this builder.
    /// Infallible. The returned asset must be freed with `AnimationGraphAsset.deinit`.
    pub fn finish(self: *GraphBuilder) AnimationGraphAsset {
        const asset: AnimationGraphAsset = .{
            .revision = self.revision,
            .nodes = self.nodes.items,
            .edges = self.edges.items,
            .output = self.output,
            .arena = self.arena,
        };
        self.* = GraphBuilder.init(self.child);
        return asset;
    }
};
