//! Granular patches over a scene definition (A06.2), and `variant` (A06.3).
//!
//! `variant` deep-clones the base definition, applies each patch in order to the clone, puts the
//! result in canonical order and revalidates its structure. The base is never modified, and the
//! patch data is read only during the call. Patches do not add components to a node that lacks
//! them: add the node with `add_child` and its components, or build a new definition.
//!
//! Absence and null are different. `reset` removes a field, so lowering applies its default.
//! `set` with `ReflectValue.null` stores an explicit null. Explicit zero is also kept as written.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");

const ReflectValue = engine.ReflectValue;
const Definition = definition.Definition;
const Error = definition.Error;
const TypeRef = definition.TypeRef;
const NodeId = definition.NodeId;
const Node = definition.Node;
const Component = definition.Component;
const Relation = definition.Relation;
const AssetReference = definition.AssetReference;
const Structure = definition.Structure;

/// Replaces the field at `path` (dot-separated) inside component `component` of `node`. A missing
/// object field is inserted. Array indexes and tagged payloads must already exist.
pub const Set = struct {
    node: NodeId,
    component: TypeRef,
    path: []const u8,
    value: ReflectValue,
};

/// Removes the field at `path` so that lowering applies its declared default.
pub const Reset = struct {
    node: NodeId,
    component: TypeRef,
    path: []const u8,
};

/// Identifies one component of one node.
pub const ComponentSelector = struct {
    node: NodeId,
    component: TypeRef,
};

/// Adds the node `id` with the given components under `parent`.
pub const AddChild = struct {
    parent: NodeId,
    id: NodeId,
    components: []const Component = &.{},
};

/// One granular change. Operations apply in order.
pub const Patch = union(enum) {
    /// Sets a field of an existing component. Errors: `UnknownNodeReference`, `ComponentNotFound`,
    /// `PropertyNotFound`, `InvalidPatchPath`.
    set: Set,
    /// Removes a field of an existing component so its default applies. Same errors as `set`.
    reset: Reset,
    /// Removes a component from a node. Errors: `UnknownNodeReference`, `ComponentNotFound`.
    remove_component: ComponentSelector,
    /// Adds a node under an existing parent. Errors: `UnknownNodeReference`, `DuplicateNodeId`, `InvalidNodeId`.
    add_child: AddChild,
    /// Removes a node, all its descendants, and every relation that touches a removed node.
    remove_child: NodeId,
    /// Adds the edge, or updates its `required` flag when the same edge exists. Both endpoints must exist.
    set_relation: Relation,
};

/// Input of `variant`.
pub const VariantOptions = struct {
    /// Patches applied in order to a copy of the base.
    patches: []const Patch = &.{},
};

/// Returns a new canonical definition: `base` with `options.patches` applied. `base` is unchanged.
/// The caller owns the result and releases it with `deinit`. Errors: every error listed on `Patch`,
/// every structural error in `definition.Error` for the result, and `OutOfMemory`.
pub fn variant(allocator: std.mem.Allocator, base: *const Definition, options: VariantOptions) Error!Definition {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var draft = try Draft.fromStructure(alloc, base.structure());
    for (options.patches) |patch| try draft.apply(alloc, patch);
    return draft.finish(alloc, &arena);
}

/// Returns a copy of `base` whose component values are in canonical reflected form: each value is
/// decoded through its binding and encoded again, so absent fields carry their declared defaults
/// and explicit values are kept. Two definitions that differ only in omitted defaults therefore
/// share a fingerprint after canonicalization. Errors: `UnknownComponentType`, `InvalidComponentValue`
/// (schema mismatch or out of bounds), structural errors, and `OutOfMemory`.
pub fn canonicalize(allocator: std.mem.Allocator, base: *const Definition, catalog: *const binding.Catalog) Error!Definition {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();

    var draft = try Draft.fromStructure(alloc, base.structure());
    for (draft.nodes.items) |*node| {
        for (node.components.items) |*component| {
            const bound = catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            component.value = bound.normalize(alloc, &component.value) catch |err| return normalizeError(err);
        }
    }
    return draft.finish(alloc, &arena);
}

fn normalizeError(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidComponentValue;
}

const DraftNode = struct {
    id: NodeId,
    parent: ?NodeId,
    components: std.ArrayList(Component) = .empty,
};

/// Mutable copy of a definition, owned by the variant's arena.
const Draft = struct {
    name: []const u8,
    nodes: std.ArrayList(DraftNode) = .empty,
    relations: std.ArrayList(Relation) = .empty,
    asset_dependencies: []AssetReference,
    template_refs: []AssetReference,

    fn fromStructure(alloc: std.mem.Allocator, base: Structure) Error!Draft {
        var draft: Draft = .{
            .name = try alloc.dupe(u8, base.name),
            .asset_dependencies = try cloneReferences(alloc, base.asset_dependencies),
            .template_refs = try cloneReferences(alloc, base.template_refs),
        };
        for (base.nodes) |node| {
            var copy: DraftNode = .{
                .id = try alloc.dupe(u8, node.id),
                .parent = if (node.parent) |parent| try alloc.dupe(u8, parent) else null,
            };
            for (node.components) |component| {
                try copy.components.append(alloc, try cloneComponent(alloc, component));
            }
            try draft.nodes.append(alloc, copy);
        }
        for (base.relations) |relation| {
            try draft.relations.append(alloc, try cloneRelation(alloc, relation));
        }
        return draft;
    }

    fn apply(self: *Draft, alloc: std.mem.Allocator, patch: Patch) Error!void {
        switch (patch) {
            .set => |op| {
                const component = try self.componentOf(op.node, op.component);
                const replacement = try cloneValue(alloc, &op.value);
                try setProperty(alloc, &component.value, op.path, replacement);
            },
            .reset => |op| {
                const component = try self.componentOf(op.node, op.component);
                try removeProperty(alloc, &component.value, op.path);
            },
            .remove_component => |op| {
                const node = try self.nodeOf(op.node);
                for (node.components.items, 0..) |existing, i| {
                    if (existing.type_ref.eql(op.component)) {
                        _ = node.components.orderedRemove(i);
                        return;
                    }
                }
                return error.ComponentNotFound;
            },
            .add_child => |op| try self.addChild(alloc, op),
            .remove_child => |id| try self.removeSubtree(alloc, id),
            .set_relation => |relation| try self.setRelation(alloc, relation),
        }
    }

    fn finish(self: *Draft, alloc: std.mem.Allocator, arena: *std.heap.ArenaAllocator) Error!Definition {
        const nodes = try alloc.alloc(Node, self.nodes.items.len);
        for (self.nodes.items, 0..) |*draft_node, i| {
            definition.sortComponents(draft_node.components.items);
            nodes[i] = .{
                .id = draft_node.id,
                .parent = draft_node.parent,
                .components = draft_node.components.items,
            };
        }
        definition.sortNodes(nodes);
        definition.sortRelations(self.relations.items);

        try validate.checkStructure(alloc, .{
            .name = self.name,
            .nodes = nodes,
            .relations = self.relations.items,
            .asset_dependencies = self.asset_dependencies,
            .template_refs = self.template_refs,
        }, null);

        // Copy the arena last, after every allocation of this variant.
        return .{
            .arena = arena.*,
            .name = self.name,
            .nodes = nodes,
            .relations = self.relations.items,
            .asset_dependencies = self.asset_dependencies,
            .template_refs = self.template_refs,
        };
    }

    fn nodeOf(self: *Draft, id: NodeId) Error!*DraftNode {
        for (self.nodes.items) |*node| {
            if (std.mem.eql(u8, node.id, id)) return node;
        }
        return error.UnknownNodeReference;
    }

    fn componentOf(self: *Draft, node_id: NodeId, kind: TypeRef) Error!*Component {
        const node = try self.nodeOf(node_id);
        for (node.components.items) |*component| {
            if (component.type_ref.eql(kind)) return component;
        }
        return error.ComponentNotFound;
    }

    fn addChild(self: *Draft, alloc: std.mem.Allocator, op: AddChild) Error!void {
        const parent = try self.nodeOf(op.parent);
        if (!definition.isValidNodeId(op.id)) return error.InvalidNodeId;
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, op.id)) return error.DuplicateNodeId;
        }
        var node: DraftNode = .{
            .id = try alloc.dupe(u8, op.id),
            .parent = try alloc.dupe(u8, parent.id),
        };
        for (op.components) |component| {
            try node.components.append(alloc, try cloneComponent(alloc, component));
        }
        try self.nodes.append(alloc, node);
    }

    /// Removes `id` and every node below it, then every relation that touches a removed node.
    fn removeSubtree(self: *Draft, alloc: std.mem.Allocator, id: NodeId) Error!void {
        _ = try self.nodeOf(id);
        var removed: std.ArrayList(NodeId) = .empty;
        try removed.append(alloc, id);
        var changed = true;
        while (changed) {
            changed = false;
            for (self.nodes.items) |node| {
                const parent = node.parent orelse continue;
                if (contains(removed.items, parent) and !contains(removed.items, node.id)) {
                    try removed.append(alloc, node.id);
                    changed = true;
                }
            }
        }

        var kept_nodes: std.ArrayList(DraftNode) = .empty;
        for (self.nodes.items) |node| {
            if (!contains(removed.items, node.id)) try kept_nodes.append(alloc, node);
        }
        self.nodes = kept_nodes;

        var kept_relations: std.ArrayList(Relation) = .empty;
        for (self.relations.items) |relation| {
            if (!contains(removed.items, relation.source) and !contains(removed.items, relation.target)) {
                try kept_relations.append(alloc, relation);
            }
        }
        self.relations = kept_relations;
    }

    fn setRelation(self: *Draft, alloc: std.mem.Allocator, relation: Relation) Error!void {
        _ = try self.nodeOf(relation.source);
        _ = try self.nodeOf(relation.target);
        for (self.relations.items) |*existing| {
            if (existing.relation.eql(relation.relation) and
                std.mem.eql(u8, existing.source, relation.source) and
                std.mem.eql(u8, existing.target, relation.target))
            {
                existing.required = relation.required;
                return;
            }
        }
        try self.relations.append(alloc, try cloneRelation(alloc, relation));
    }
};

fn contains(ids: []const NodeId, id: NodeId) bool {
    for (ids) |candidate| {
        if (std.mem.eql(u8, candidate, id)) return true;
    }
    return false;
}

fn cloneTypeRef(alloc: std.mem.Allocator, type_ref: TypeRef) Error!TypeRef {
    return .{
        .namespace = try alloc.dupe(u8, type_ref.namespace),
        .name = try alloc.dupe(u8, type_ref.name),
        .version = type_ref.version,
    };
}

fn cloneValue(alloc: std.mem.Allocator, value: *const ReflectValue) Error!ReflectValue {
    return value.clone(alloc) catch return error.OutOfMemory;
}

fn cloneComponent(alloc: std.mem.Allocator, component: Component) Error!Component {
    return .{
        .type_ref = try cloneTypeRef(alloc, component.type_ref),
        .value = try cloneValue(alloc, &component.value),
    };
}

fn cloneRelation(alloc: std.mem.Allocator, relation: Relation) Error!Relation {
    return .{
        .relation = try cloneTypeRef(alloc, relation.relation),
        .source = try alloc.dupe(u8, relation.source),
        .target = try alloc.dupe(u8, relation.target),
        .required = relation.required,
    };
}

fn cloneReferences(alloc: std.mem.Allocator, references: []const AssetReference) Error![]AssetReference {
    const copy = try alloc.alloc(AssetReference, references.len);
    for (references, 0..) |reference, i| copy[i] = AssetReference.init(try alloc.dupe(u8, reference.uri));
    return copy;
}

/// Follows optional wrappers, which are transparent to paths, as in `ReflectValue.getPath`.
fn unwrapOptional(value: *ReflectValue) ?*ReflectValue {
    var current = value;
    while (std.meta.activeTag(current.*) == .optional) {
        current = current.optional orelse return null;
    }
    return current;
}

/// Returns the child of `parent` named `segment`: an object field, an array index, or a tagged payload.
fn childOf(parent: *ReflectValue, segment: []const u8) Error!*ReflectValue {
    switch (parent.*) {
        .object => |fields| {
            for (fields) |*field| {
                if (std.mem.eql(u8, field.name, segment)) return &field.value;
            }
            return error.PropertyNotFound;
        },
        .array => |items| {
            const index = std.fmt.parseInt(usize, segment, 10) catch return error.InvalidPatchPath;
            if (index >= items.len) return error.PropertyNotFound;
            return &items[index];
        },
        .tagged => |tagged| {
            if (!std.mem.eql(u8, tagged.tag, segment)) return error.PropertyNotFound;
            return tagged.value orelse return error.PropertyNotFound;
        },
        else => return error.PropertyNotFound,
    }
}

/// Sets the field at `path` below `root` to `replacement`. Takes ownership of `replacement`.
fn setProperty(alloc: std.mem.Allocator, root: *ReflectValue, path: []const u8, replacement: ReflectValue) Error!void {
    if (path.len == 0) return error.InvalidPatchPath;
    const current = unwrapOptional(root) orelse return error.PropertyNotFound;
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        const child = try childOf(current, path[0..dot]);
        return setProperty(alloc, child, path[dot + 1 ..], replacement);
    }
    switch (current.*) {
        .object => |fields| {
            for (fields) |*field| {
                if (std.mem.eql(u8, field.name, path)) {
                    field.value = replacement;
                    return;
                }
            }
            const grown = try alloc.alloc(ReflectValue.ObjectField, fields.len + 1);
            @memcpy(grown[0..fields.len], fields);
            grown[fields.len] = .{ .name = try alloc.dupe(u8, path), .value = replacement };
            current.* = .{ .object = grown };
        },
        .array => |items| {
            const index = std.fmt.parseInt(usize, path, 10) catch return error.InvalidPatchPath;
            if (index >= items.len) return error.PropertyNotFound;
            items[index] = replacement;
        },
        .tagged => |tagged| {
            if (!std.mem.eql(u8, tagged.tag, path)) return error.PropertyNotFound;
            const inner = tagged.value orelse return error.InvalidPatchPath;
            inner.* = replacement;
        },
        else => return error.InvalidPatchPath,
    }
}

/// Removes the object field at `path` below `root`, so its declared default applies on lowering.
fn removeProperty(alloc: std.mem.Allocator, root: *ReflectValue, path: []const u8) Error!void {
    if (path.len == 0) return error.InvalidPatchPath;
    const current = unwrapOptional(root) orelse return error.PropertyNotFound;
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        const child = try childOf(current, path[0..dot]);
        return removeProperty(alloc, child, path[dot + 1 ..]);
    }
    switch (current.*) {
        .object => |fields| {
            var position: ?usize = null;
            for (fields, 0..) |field, i| {
                if (std.mem.eql(u8, field.name, path)) {
                    position = i;
                    break;
                }
            }
            const at = position orelse return error.PropertyNotFound;
            const shrunk = try alloc.alloc(ReflectValue.ObjectField, fields.len - 1);
            @memcpy(shrunk[0..at], fields[0..at]);
            @memcpy(shrunk[at..], fields[at + 1 ..]);
            current.* = .{ .object = shrunk };
        },
        else => return error.InvalidPatchPath,
    }
}
