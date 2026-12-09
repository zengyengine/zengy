//! Validation of scene composition definitions (A06.2).
//!
//! `checkStructure` needs no catalog. It checks the scene name, node ids, duplicate ids and
//! components, parent and relation references, duplicate relations, URI syntax, and cycles through
//! parent links and required relations. `checkDefinition` runs the same checks and then requires
//! every component and relation kind to be in the catalog, every component value to decode against
//! its schema, and `.one` cardinalities to hold.
//!
//! Failures return an explicit `definition.Error`. Pass a `Diagnostic` to learn which node, kind or
//! URI caused it. The diagnostic borrows from the validated definition.

const std = @import("std");
const definition = @import("definition.zig");
const binding = @import("binding.zig");

const Error = definition.Error;
const Structure = definition.Structure;
const Relation = definition.Relation;

/// Optional detail filled when validation fails.
pub const Diagnostic = struct {
    /// Node id, kind name or URI that caused the failure. Borrowed from the validated definition.
    subject: []const u8 = "",
    /// Underlying conversion error, set only for `error.InvalidComponentValue`.
    cause: ?anyerror = null,
};

fn fail(diagnostic: ?*Diagnostic, subject: []const u8, err: Error) Error {
    if (diagnostic) |details| details.subject = subject;
    return err;
}

/// Checks everything that does not need a catalog. Allocates a temporary id index and cycle
/// tables, which are freed before returning.
pub fn checkStructure(allocator: std.mem.Allocator, s: Structure, diagnostic: ?*Diagnostic) Error!void {
    if (s.name.len == 0) return fail(diagnostic, s.name, error.InvalidSceneName);

    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(allocator);
    try index.ensureTotalCapacity(allocator, @intCast(s.nodes.len));
    for (s.nodes, 0..) |node, i| {
        if (!definition.isValidNodeId(node.id)) return fail(diagnostic, node.id, error.InvalidNodeId);
        const slot = index.getOrPutAssumeCapacity(node.id);
        if (slot.found_existing) return fail(diagnostic, node.id, error.DuplicateNodeId);
        slot.value_ptr.* = i;
        for (node.components, 0..) |component, c| {
            for (node.components[0..c]) |earlier| {
                if (earlier.type_ref.eql(component.type_ref)) return fail(diagnostic, node.id, error.DuplicateComponent);
            }
        }
    }

    for (s.nodes) |node| {
        if (node.parent) |parent| {
            if (!index.contains(parent)) return fail(diagnostic, parent, error.UnknownNodeReference);
        }
    }

    for (s.relations, 0..) |relation, r| {
        if (!index.contains(relation.source)) return fail(diagnostic, relation.source, error.UnknownNodeReference);
        if (!index.contains(relation.target)) return fail(diagnostic, relation.target, error.UnknownNodeReference);
        for (s.relations[0..r]) |earlier| {
            if (earlier.relation.eql(relation.relation) and
                std.mem.eql(u8, earlier.source, relation.source) and
                std.mem.eql(u8, earlier.target, relation.target))
            {
                return fail(diagnostic, relation.source, error.DuplicateRelation);
            }
        }
    }

    for (s.asset_dependencies) |reference| {
        reference.validate() catch return fail(diagnostic, reference.uri, error.InvalidUri);
    }
    for (s.template_refs) |reference| {
        reference.validate() catch return fail(diagnostic, reference.uri, error.InvalidUri);
    }

    for (s.nodes) |node| {
        const use = node.template orelse continue;
        if (!definition.declaresTemplate(s.template_refs, use.uri)) return fail(diagnostic, use.uri, error.UndeclaredTemplateRef);
        for (use.slots, 0..) |slot, k| {
            if (slot.field.len == 0) return fail(diagnostic, node.id, error.InvalidTemplateSlot);
            for (use.slots[0..k]) |earlier| {
                if (std.mem.eql(u8, earlier.field, slot.field)) return fail(diagnostic, slot.field, error.InvalidTemplateSlot);
            }
            definition.AssetReference.init(slot.uri).validate() catch return fail(diagnostic, slot.uri, error.InvalidUri);
        }
    }

    try checkRequiredCycles(allocator, s, index, diagnostic);
}

/// Runs `checkStructure`, then checks every kind against `catalog`, decodes every component value
/// into a scratch buffer, and enforces `.one` cardinality on relations.
pub fn checkDefinition(
    allocator: std.mem.Allocator,
    s: Structure,
    catalog: *const binding.Catalog,
    diagnostic: ?*Diagnostic,
) Error!void {
    try checkStructure(allocator, s, diagnostic);

    for (s.nodes) |node| {
        for (node.components) |component| {
            const bound = catalog.component(component.type_ref) orelse
                return fail(diagnostic, component.type_ref.name, error.UnknownComponentType);
            const bytes = try allocator.alloc(u8, bound.size);
            defer allocator.free(bytes);
            bound.decode(&component.value, bytes) catch |cause| {
                if (diagnostic) |details| {
                    details.subject = node.id;
                    details.cause = cause;
                }
                return error.InvalidComponentValue;
            };
        }
    }

    for (s.relations) |relation| {
        const bound = catalog.relation(relation.relation) orelse
            return fail(diagnostic, relation.relation.name, error.UnknownRelationType);
        if (bound.source_one or bound.target_one) {
            try checkCardinality(s.relations, relation, bound.*, diagnostic);
        }
    }
}

fn checkCardinality(relations: []const Relation, relation: Relation, bound: binding.RelationBinding, diagnostic: ?*Diagnostic) Error!void {
    for (relations) |other| {
        if (!other.relation.eql(relation.relation)) continue;
        if (bound.source_one and std.mem.eql(u8, other.source, relation.source) and !std.mem.eql(u8, other.target, relation.target)) {
            return fail(diagnostic, relation.source, error.RelationCardinalityConflict);
        }
        if (bound.target_one and std.mem.eql(u8, other.target, relation.target) and !std.mem.eql(u8, other.source, relation.source)) {
            return fail(diagnostic, relation.target, error.RelationCardinalityConflict);
        }
    }
}

/// A dependency edge: node `from` requires node `to` (parent link or required relation).
const Edge = struct { from: usize, to: usize };

fn checkRequiredCycles(allocator: std.mem.Allocator, s: Structure, index: std.StringHashMapUnmanaged(usize), diagnostic: ?*Diagnostic) Error!void {
    var edges: std.ArrayList(Edge) = .empty;
    defer edges.deinit(allocator);
    for (s.nodes, 0..) |node, i| {
        if (node.parent) |parent| {
            try edges.append(allocator, .{ .from = i, .to = index.get(parent).? });
        }
    }
    for (s.relations) |relation| {
        if (relation.required) {
            try edges.append(allocator, .{
                .from = index.get(relation.source).?,
                .to = index.get(relation.target).?,
            });
        }
    }
    if (try findCycle(allocator, s.nodes.len, edges.items)) |on_cycle| {
        return fail(diagnostic, s.nodes[on_cycle].id, error.RequiredRelationCycle);
    }
}

fn edgeLessThan(_: void, a: Edge, b: Edge) bool {
    return a.from < b.from;
}

/// Returns a node that lies on a cycle of `edges`, or null when the edges form a DAG. Iterative
/// depth-first search over a compressed adjacency list, so depth does not depend on the call stack.
fn findCycle(allocator: std.mem.Allocator, node_count: usize, edges: []Edge) Error!?usize {
    if (edges.len == 0) return null;
    std.mem.sort(Edge, edges, {}, edgeLessThan);

    // offsets[n]..offsets[n + 1] is the range of edges that start at node n.
    const offsets = try allocator.alloc(usize, node_count + 1);
    defer allocator.free(offsets);
    @memset(offsets, 0);
    for (edges) |edge| offsets[edge.from + 1] += 1;
    for (1..node_count + 1) |i| offsets[i] += offsets[i - 1];

    // 0 = unvisited, 1 = on the current path, 2 = finished.
    const color = try allocator.alloc(u8, node_count);
    defer allocator.free(color);
    @memset(color, 0);
    const cursor = try allocator.alloc(usize, node_count);
    defer allocator.free(cursor);
    const stack = try allocator.alloc(usize, node_count);
    defer allocator.free(stack);

    for (0..node_count) |root| {
        if (color[root] != 0) continue;
        stack[0] = root;
        color[root] = 1;
        cursor[root] = offsets[root];
        var depth: usize = 1;
        while (depth > 0) {
            const node = stack[depth - 1];
            if (cursor[node] < offsets[node + 1]) {
                const next = edges[cursor[node]].to;
                cursor[node] += 1;
                switch (color[next]) {
                    1 => return next,
                    0 => {
                        color[next] = 1;
                        cursor[next] = offsets[next];
                        stack[depth] = next;
                        depth += 1;
                    },
                    else => {},
                }
            } else {
                color[node] = 2;
                depth -= 1;
            }
        }
    }
    return null;
}
