//! Granular patches over a scene definition (A06.2), `variant` (A06.3), and reversible batches (A06.5).
//!
//! `variant` deep-clones the base definition, applies each patch in order to the clone, puts the
//! result in canonical order and revalidates its structure. `applyWithUndo` does the same and also
//! returns an `Undo` that reverts the batch. The base is never modified, and the patch data is read
//! only during the call. Use `add_component` to give an existing node a new component, or `add_child`
//! with its components.
//!
//! Every component value of a result is canonical, as `zsn.parse` makes it. Each value is normalized through
//! the catalog after the batch, so `reset` leaves the declared default in place, a `set` of `ReflectValue.null`
//! on an optional field stores the optional's empty form, and explicit values are kept as written. Component
//! values therefore match the same scene parsed from its canonical ZSN text.
//!
//! Asset dependencies follow the values of a batch that has patches. The result lists exactly the normalized URIs
//! that its `AssetLease` fields name, sorted by URI, plus each declared dependency that a value still names by its
//! exact URI. A dependency whose last use the batch removes is dropped. A declared dependency that no value names
//! before or after the batch makes the batch fail with `UnnamedAssetDependency`. The check runs before any World
//! change, so a batch that would produce an unwritable dependency list changes nothing.
//!
//! Undo: each operation records its inverse from the state it sees before it runs. The batch undo
//! applies those inverses in reverse operation order. Within one operation, nodes come back before
//! the relations that reference them.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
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
const TemplateUse = definition.TemplateUse;
const SlotBinding = definition.SlotBinding;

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

/// Adds `component` to `node`, which must not have that kind yet. Errors: `UnknownNodeReference`,
/// `DuplicateComponent`.
pub const ComponentAdd = struct {
    node: NodeId,
    component: Component,
};

/// Adds the node `id` with the given components and optional template. A null `parent` adds a root.
/// Errors: `UnknownNodeReference`, `DuplicateNodeId`, `InvalidNodeId`.
pub const AddChild = struct {
    parent: ?NodeId,
    id: NodeId,
    components: []const Component = &.{},
    template: ?TemplateUse = null,
};

/// Identifies one relation edge by kind and ordered endpoints.
pub const RelationKey = struct {
    relation: TypeRef,
    source: NodeId,
    target: NodeId,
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
    /// Adds a component to an existing node. Errors: `UnknownNodeReference`, `DuplicateComponent`.
    add_component: ComponentAdd,
    /// Adds a node under an existing parent, or as a root. Errors: `UnknownNodeReference`, `DuplicateNodeId`,
    /// `InvalidNodeId`.
    add_child: AddChild,
    /// Removes a node, all its descendants, and every relation that touches a removed node.
    remove_child: NodeId,
    /// Adds the edge, or updates its `required` flag when the same edge exists. Both endpoints must exist.
    set_relation: Relation,
    /// Removes one relation edge. Error: `RelationNotFound`.
    remove_relation: RelationKey,
};

/// Input of `variant`.
pub const VariantOptions = struct {
    /// Catalog that normalizes every component value of the result, exactly as `zsn.parse` and
    /// `Builder.componentFromValue` do. Absent fields take their defaults and optional nulls take their
    /// canonical form. Borrowed for the call only.
    catalog: *const binding.Catalog,
    /// Patches applied in order to a copy of the base.
    patches: []const Patch = &.{},
};

/// Patches that revert one applied batch. Applying `patches` to the definition that the batch produced
/// restores the base's nodes, components, relations and template uses. Object field order inside a
/// component may differ, which does not change lowering or the fingerprint. Owns every string and value
/// it references, so it stays valid after the base is replaced. Release with `deinit`.
pub const Undo = struct {
    arena: std.heap.ArenaAllocator,
    /// Inverse patches in the order they must be applied.
    patches: []const Patch = &.{},

    /// Releases the undo and every string and value it owns. Invalidates `patches`.
    pub fn deinit(self: *Undo) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Result of `applyWithUndo`: the patched canonical definition and the undo of the batch.
pub const Applied = struct {
    /// The patched definition, owned by the caller.
    definition: Definition,
    /// Reverts the batch. Owned by the caller.
    undo: Undo,
};

/// Returns a new canonical definition: `base` with `options.patches` applied, and every component value
/// normalized through `options.catalog`. Its asset dependencies are recomputed from the result (see the module
/// doc), unless `patches` is empty. `base` is unchanged. The caller owns the result and releases it with
/// `deinit`. Errors: every error listed on `Patch`, `UnknownComponentType`, `InvalidComponentValue` for a value
/// the schema rejects (such as an overlong asset URI), `UnnamedAssetDependency`, every structural error in
/// `definition.Error` for the result, and `OutOfMemory`.
pub fn variant(allocator: std.mem.Allocator, base: *const Definition, options: VariantOptions) Error!Definition {
    var applied = try applyBatch(allocator, base, options.catalog, options.patches, false);
    applied.undo.deinit();
    return applied.definition;
}

/// Applies `patches` to a copy of `base` like `variant` (values are normalized through `catalog`), and also
/// returns the `Undo` that reverts the batch. Nothing is changed when an error is returned. Errors: those of `variant`.
pub fn applyWithUndo(allocator: std.mem.Allocator, base: *const Definition, catalog: *const binding.Catalog, patches: []const Patch) Error!Applied {
    return applyBatch(allocator, base, catalog, patches, true);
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
    try normalizeDraft(alloc, &draft, catalog);
    return draft.finish(alloc, &arena);
}

/// Replaces every component value of `draft` by its canonical reflected form, allocated in `alloc`.
/// Errors: `UnknownComponentType`, `InvalidComponentValue`, `OutOfMemory`.
fn normalizeDraft(alloc: std.mem.Allocator, draft: *Draft, catalog: *const binding.Catalog) Error!void {
    for (draft.nodes.items) |*node| {
        for (node.components.items) |*component| {
            const bound = catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            component.value = bound.normalize(alloc, &component.value) catch |err| return normalizeError(err);
        }
    }
}

fn normalizeError(err: anyerror) Error {
    return if (err == error.OutOfMemory) error.OutOfMemory else error.InvalidComponentValue;
}

/// Returns the asset dependencies of `draft` after a batch, which must already be normalized. They are the URIs
/// that its lease fields name, plus each dependency of `base` that some value still names by its exact URI. A
/// dependency that only `base` named is dropped, because the batch removed its last use. A dependency that no
/// value named, before or after, is an error, so the batch fails before the World changes. The result is sorted
/// by URI, without repeats, as `Definition.fingerprint` orders it. Allocates only in `alloc`. Errors:
/// `UnknownComponentType`, `InvalidComponentValue`, `UnnamedAssetDependency`, `OutOfMemory`.
fn recomputeDependencies(alloc: std.mem.Allocator, catalog: *const binding.Catalog, base: Structure, draft: *const Draft) Error![]AssetReference {
    var uris: std.ArrayList([]const u8) = .empty;
    for (draft.nodes.items) |node| {
        for (node.components.items) |*component| try appendLeasedUris(alloc, catalog, component, &uris);
    }
    for (base.asset_dependencies) |dependency| {
        if (contains(uris.items, dependency.uri)) continue;
        if (draftNames(draft, dependency.uri)) {
            try uris.append(alloc, try alloc.dupe(u8, dependency.uri));
        } else if (!baseNames(base.nodes, dependency.uri)) {
            return error.UnnamedAssetDependency;
        }
    }

    std.mem.sort([]const u8, uris.items, {}, uriLessThan);
    var unique: usize = 0;
    for (uris.items) |uri| {
        if (unique > 0 and std.mem.eql(u8, uri, uris.items[unique - 1])) continue;
        uris.items[unique] = uri;
        unique += 1;
    }
    const references = try alloc.alloc(AssetReference, unique);
    for (references, uris.items[0..unique]) |*slot, uri| slot.* = AssetReference.init(uri);
    return references;
}

/// Appends a copy of each asset lease URI that `component` holds to `out`. The value is normalized, so `decode`
/// accepts it. Errors: `UnknownComponentType`, `InvalidComponentValue`, `OutOfMemory`.
fn appendLeasedUris(alloc: std.mem.Allocator, catalog: *const binding.Catalog, component: *const Component, out: *std.ArrayList([]const u8)) Error!void {
    const bound = catalog.component(component.type_ref) orelse return error.UnknownComponentType;
    const ops = bound.managed orelse return;
    const bytes = try alloc.alloc(u8, bound.size);
    bound.decode(&component.value, bytes) catch return error.InvalidComponentValue;
    const leases = try alloc.alloc(assets.FixedUri, ops.lease_count);
    const count = ops.uris(bytes, leases);
    for (leases[0..count]) |lease| try out.append(alloc, try alloc.dupe(u8, lease.text()));
}

fn uriLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Returns whether some string of any component of `draft` equals `uri`.
fn draftNames(draft: *const Draft, uri: []const u8) bool {
    for (draft.nodes.items) |node| {
        if (componentsName(node.components.items, uri)) return true;
    }
    return false;
}

/// Returns whether some string of any component of `nodes` equals `uri`.
fn baseNames(nodes: []const Node, uri: []const u8) bool {
    for (nodes) |node| {
        if (componentsName(node.components, uri)) return true;
    }
    return false;
}

fn componentsName(components: []const Component, uri: []const u8) bool {
    for (components) |*component| {
        if (valueNames(&component.value, uri)) return true;
    }
    return false;
}

/// Returns whether a string inside `value` equals `uri`. This is the test the ZSN writer applies when it looks
/// for the use of a dependency, so a dependency that passes here is written and read back.
fn valueNames(value: *const ReflectValue, uri: []const u8) bool {
    switch (value.*) {
        .string => |text| return std.mem.eql(u8, text, uri),
        .array => |items| {
            for (items) |*item| {
                if (valueNames(item, uri)) return true;
            }
        },
        .object => |fields| {
            for (fields) |*field| {
                if (valueNames(&field.value, uri)) return true;
            }
        },
        .optional => |maybe| {
            if (maybe) |inner| return valueNames(inner, uri);
        },
        .tagged => |tagged| {
            if (tagged.value) |inner| return valueNames(inner, uri);
        },
        else => {},
    }
    return false;
}

fn applyBatch(allocator: std.mem.Allocator, base: *const Definition, catalog: *const binding.Catalog, patches: []const Patch, want_undo: bool) Error!Applied {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const alloc = arena.allocator();
    var undo_arena = std.heap.ArenaAllocator.init(allocator);
    errdefer undo_arena.deinit();
    const undo_alloc = undo_arena.allocator();

    // Inverse group of each operation, in application order. Empty when no undo is wanted.
    var inverses: std.ArrayList([]const Patch) = .empty;
    defer inverses.deinit(allocator);

    var draft = try Draft.fromStructure(alloc, base.structure());
    for (patches) |patch| {
        if (want_undo) try inverses.append(allocator, try inverseOf(undo_alloc, &draft, patch));
        try draft.apply(alloc, patch);
    }

    var undo_patches: []const Patch = &.{};
    if (want_undo) {
        var total: usize = 0;
        for (inverses.items) |group| total += group.len;
        const flat = try undo_alloc.alloc(Patch, total);
        var at: usize = 0;
        var group_index = inverses.items.len;
        while (group_index > 0) {
            group_index -= 1;
            for (inverses.items[group_index]) |inverse| {
                flat[at] = inverse;
                at += 1;
            }
        }
        undo_patches = flat;
    }

    // Canonical values: a reset field takes its default, and a patched null takes the optional's empty form.
    try normalizeDraft(alloc, &draft, catalog);
    // The dependencies follow the normalized values, so `finish` checks the recomputed list before anything is applied.
    // A batch without patches changes no value and keeps the list it started from.
    if (patches.len > 0) draft.asset_dependencies = try recomputeDependencies(alloc, catalog, base.structure(), &draft);
    const next = try draft.finish(alloc, &arena);
    return .{
        .definition = next,
        .undo = .{ .arena = undo_arena, .patches = undo_patches },
    };
}

const DraftNode = struct {
    id: NodeId,
    parent: ?NodeId,
    components: std.ArrayList(Component) = .empty,
    template: ?TemplateUse = null,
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
                .template = try cloneTemplateUse(alloc, node.template),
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
            .add_component => |op| {
                const node = try self.nodeOf(op.node);
                for (node.components.items) |existing| {
                    if (existing.type_ref.eql(op.component.type_ref)) return error.DuplicateComponent;
                }
                try node.components.append(alloc, try cloneComponent(alloc, op.component));
            },
            .add_child => |op| try self.addChild(alloc, op),
            .remove_child => |id| try self.removeSubtree(alloc, id),
            .set_relation => |relation| try self.setRelation(alloc, relation),
            .remove_relation => |key| {
                const index = self.relationIndex(key.relation, key.source, key.target) orelse return error.RelationNotFound;
                _ = self.relations.orderedRemove(index);
            },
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
                .template = draft_node.template,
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

    fn relationIndex(self: *const Draft, kind: TypeRef, source: NodeId, target: NodeId) ?usize {
        for (self.relations.items, 0..) |existing, i| {
            if (existing.relation.eql(kind) and std.mem.eql(u8, existing.source, source) and std.mem.eql(u8, existing.target, target)) {
                return i;
            }
        }
        return null;
    }

    fn addChild(self: *Draft, alloc: std.mem.Allocator, op: AddChild) Error!void {
        if (op.parent) |parent_id| _ = try self.nodeOf(parent_id);
        if (!definition.isValidNodeId(op.id)) return error.InvalidNodeId;
        for (self.nodes.items) |node| {
            if (std.mem.eql(u8, node.id, op.id)) return error.DuplicateNodeId;
        }
        var node: DraftNode = .{
            .id = try alloc.dupe(u8, op.id),
            .parent = if (op.parent) |parent_id| try alloc.dupe(u8, parent_id) else null,
            .template = try cloneTemplateUse(alloc, op.template),
        };
        for (op.components) |component| {
            try node.components.append(alloc, try cloneComponent(alloc, component));
        }
        try self.nodes.append(alloc, node);
    }

    /// Returns `id` and every node below it, parent before child. Borrows the ids of the draft.
    fn subtreeOf(self: *Draft, alloc: std.mem.Allocator, id: NodeId) Error!std.ArrayList(NodeId) {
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
        return removed;
    }

    /// Removes `id` and every node below it, then every relation that touches a removed node.
    fn removeSubtree(self: *Draft, alloc: std.mem.Allocator, id: NodeId) Error!void {
        const removed = try self.subtreeOf(alloc, id);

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
        if (self.relationIndex(relation.relation, relation.source, relation.target)) |index| {
            self.relations.items[index].required = relation.required;
            return;
        }
        try self.relations.append(alloc, try cloneRelation(alloc, relation));
    }
};

/// Returns the inverse of `patch` as it would apply to `draft` before the patch runs. Every value the
/// inverse keeps is cloned into `alloc`, which belongs to the undo. Errors: the errors `patch` would raise
/// for the lookups it makes; the patch itself then fails the same way.
fn inverseOf(alloc: std.mem.Allocator, draft: *Draft, patch: Patch) Error![]const Patch {
    switch (patch) {
        .set => |op| {
            const component = try draft.componentOf(op.node, op.component);
            if (lookupProperty(&component.value, op.path)) |old| {
                return oneInverse(alloc, .{ .set = .{
                    .node = try alloc.dupe(u8, op.node),
                    .component = try cloneTypeRef(alloc, op.component),
                    .path = try alloc.dupe(u8, op.path),
                    .value = try cloneValue(alloc, old),
                } });
            }
            // The field is inserted by `set`, so undoing it removes the field again.
            return oneInverse(alloc, .{ .reset = .{
                .node = try alloc.dupe(u8, op.node),
                .component = try cloneTypeRef(alloc, op.component),
                .path = try alloc.dupe(u8, op.path),
            } });
        },
        .reset => |op| {
            const component = try draft.componentOf(op.node, op.component);
            const old = lookupProperty(&component.value, op.path) orelse return &.{};
            return oneInverse(alloc, .{ .set = .{
                .node = try alloc.dupe(u8, op.node),
                .component = try cloneTypeRef(alloc, op.component),
                .path = try alloc.dupe(u8, op.path),
                .value = try cloneValue(alloc, old),
            } });
        },
        .remove_component => |op| {
            const node = try draft.nodeOf(op.node);
            for (node.components.items) |existing| {
                if (existing.type_ref.eql(op.component)) {
                    return oneInverse(alloc, .{ .add_component = .{
                        .node = try alloc.dupe(u8, op.node),
                        .component = try cloneComponent(alloc, existing),
                    } });
                }
            }
            return &.{};
        },
        .add_component => |op| return oneInverse(alloc, .{ .remove_component = .{
            .node = try alloc.dupe(u8, op.node),
            .component = try cloneTypeRef(alloc, op.component.type_ref),
        } }),
        .add_child => |op| return oneInverse(alloc, .{ .remove_child = try alloc.dupe(u8, op.id) }),
        .remove_child => |id| {
            const removed = try draft.subtreeOf(alloc, id);
            var group: std.ArrayList(Patch) = .empty;
            // Nodes come back parent first, then the relations that touch them.
            for (removed.items) |node_id| {
                const node = try draft.nodeOf(node_id);
                try group.append(alloc, .{ .add_child = .{
                    .parent = if (node.parent) |parent| try alloc.dupe(u8, parent) else null,
                    .id = try alloc.dupe(u8, node.id),
                    .components = try cloneComponents(alloc, node.components.items),
                    .template = try cloneTemplateUse(alloc, node.template),
                } });
            }
            for (draft.relations.items) |relation| {
                if (contains(removed.items, relation.source) or contains(removed.items, relation.target)) {
                    try group.append(alloc, .{ .set_relation = try cloneRelation(alloc, relation) });
                }
            }
            return try group.toOwnedSlice(alloc);
        },
        .set_relation => |relation| {
            if (draft.relationIndex(relation.relation, relation.source, relation.target)) |index| {
                return oneInverse(alloc, .{ .set_relation = try cloneRelation(alloc, draft.relations.items[index]) });
            }
            return oneInverse(alloc, .{ .remove_relation = .{
                .relation = try cloneTypeRef(alloc, relation.relation),
                .source = try alloc.dupe(u8, relation.source),
                .target = try alloc.dupe(u8, relation.target),
            } });
        },
        .remove_relation => |key| {
            const index = draft.relationIndex(key.relation, key.source, key.target) orelse return &.{};
            return oneInverse(alloc, .{ .set_relation = try cloneRelation(alloc, draft.relations.items[index]) });
        },
    }
}

fn oneInverse(alloc: std.mem.Allocator, patch: Patch) Error![]const Patch {
    return try alloc.dupe(Patch, &[_]Patch{patch});
}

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

fn cloneComponents(alloc: std.mem.Allocator, components: []const Component) Error![]Component {
    const copy = try alloc.alloc(Component, components.len);
    for (components, copy) |component, *slot| slot.* = try cloneComponent(alloc, component);
    return copy;
}

fn cloneRelation(alloc: std.mem.Allocator, relation: Relation) Error!Relation {
    return .{
        .relation = try cloneTypeRef(alloc, relation.relation),
        .source = try alloc.dupe(u8, relation.source),
        .target = try alloc.dupe(u8, relation.target),
        .required = relation.required,
    };
}

fn cloneTemplateUse(alloc: std.mem.Allocator, use: ?TemplateUse) Error!?TemplateUse {
    const value = use orelse return null;
    const slots = try alloc.alloc(SlotBinding, value.slots.len);
    for (value.slots, slots) |slot, *copy| {
        copy.* = .{ .field = try alloc.dupe(u8, slot.field), .uri = try alloc.dupe(u8, slot.uri) };
    }
    return .{ .uri = try alloc.dupe(u8, value.uri), .slots = slots };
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

fn unwrapOptionalConst(value: *const ReflectValue) ?*const ReflectValue {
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

/// Read-only counterpart of `childOf`: returns null instead of an error.
fn childOfConst(parent: *const ReflectValue, segment: []const u8) ?*const ReflectValue {
    switch (parent.*) {
        .object => |fields| {
            for (fields) |*field| {
                if (std.mem.eql(u8, field.name, segment)) return &field.value;
            }
            return null;
        },
        .array => |items| {
            const index = std.fmt.parseInt(usize, segment, 10) catch return null;
            if (index >= items.len) return null;
            return &items[index];
        },
        .tagged => |tagged| {
            if (!std.mem.eql(u8, tagged.tag, segment)) return null;
            return tagged.value;
        },
        else => return null,
    }
}

/// Returns the value at `path` below `root`, or null when `path` does not resolve. Walks the same way as
/// `setProperty`, so a path that `set` accepts resolves here, except that the final field may be missing.
fn lookupProperty(root: *const ReflectValue, path: []const u8) ?*const ReflectValue {
    if (path.len == 0) return null;
    const current = unwrapOptionalConst(root) orelse return null;
    if (std.mem.indexOfScalar(u8, path, '.')) |dot| {
        const child = childOfConst(current, path[0..dot]) orelse return null;
        return lookupProperty(child, path[dot + 1 ..]);
    }
    return childOfConst(current, path);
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
