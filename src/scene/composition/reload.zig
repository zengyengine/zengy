//! Reload diff (A06.5): plans the patches that move a live scene instance to a new authored definition of the same
//! scene. `SceneInstance.reload` applies the plan through the `apply` path, so validation, reconcile and rollback are
//! shared with every other change to an instance.
//!
//! Three definitions take part. `live` is what the instance holds now. `old` is the authored baseline the instance was
//! last loaded or reloaded from. `next` is what the author saved. A local override is a value of `live` that differs
//! from `old`, so no override flag is stored. The plan changes a value only when the author changed it (`old` differs
//! from `next`) and the live value still equals the baseline. When the live value already differs from the baseline,
//! the local value is kept and the author's change is reported as a conflict, unless the live value already equals the
//! new one.
//!
//! Identity: nodes match by `NodeId`, components by kind, fields by name, and relations by kind and endpoints.
//! Runtime-owned fields (`binding.RuntimeField`) are never compared and never written from a definition.
//!
//! Rules, per node id:
//! - Added by the author: spawned under its parent with its components. A node that already exists locally is reported
//!   (`node_exists_locally`), and a node whose parent is not in the instance is reported (`parent_missing`). Neither is added.
//! - Removed by the author: despawned with its subtree when neither the node nor a live descendant has a local
//!   override, under `RemovePolicy.despawn_if_unmodified`. Otherwise the node is kept and reported (`removal_blocked`).
//!   A removed node that was already removed locally is not restored.
//! - Kept by the author: its parent and its template use must not change. Otherwise the reload is rejected with
//!   `error.UnsupportedStructuralChange`, because moving an entity in place would lose its runtime state.
//!
//! Rules, per component kind and top-level field of a kept node:
//! - The author did not change the field: nothing is written, so a local override stays.
//! - The author changed it and the live value equals the baseline: the field is set to the new value.
//! - The author changed it and the live value already equals the new value: nothing is written.
//! - The author changed it and the live value differs from both: `field_conflict`, and the live value is kept.
//! A component the author added or removed follows the same test on the whole component (`component_conflict`).
//! A relation follows the same test on its `required` flag (`relation_conflict`).
//!
//! The patches are returned in the order `apply` runs them: add nodes (parents first), change components, remove
//! relation edges, remove node subtrees, then set relation edges. Every endpoint therefore exists when it is used.
//!
//! Limits: a new template URI that the live definition does not declare is rejected by validation
//! (`UndeclaredTemplateRef`), because a patch cannot add a template reference. Nested object fields are compared
//! as a whole, so an override and an authored change to two different nested members of one field conflict.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const patch_mod = @import("patch.zig");

const ReflectValue = engine.ReflectValue;
const Definition = definition.Definition;
const Node = definition.Node;
const NodeId = definition.NodeId;
const Relation = definition.Relation;
const TypeRef = definition.TypeRef;
const Patch = patch_mod.Patch;

const Index = std.StringHashMapUnmanaged(usize);

/// What a reload does with a node that the new authored definition removes.
pub const RemovePolicy = enum {
    /// Despawn the node with its subtree when neither holds a local override. Otherwise keep it and report it.
    despawn_if_unmodified,
    /// Despawn nothing. Every removed node is kept and reported as `removal_blocked`.
    keep,
};

/// Options of `SceneInstance.reload`.
pub const Options = struct {
    /// What to do with the nodes that the new authored definition removes.
    removed_nodes: RemovePolicy = .despawn_if_unmodified,
};

/// Kind of a change that a reload kept instead of applying, or could not apply.
pub const ConflictKind = enum {
    /// The author changed a field that also has a different local value. The local value is kept.
    field_conflict,
    /// The author added, removed or changed a component, and the live component differs from the baseline. Kept.
    component_conflict,
    /// The author changed the `required` flag of a relation, and the live edge differs from the baseline. Kept.
    relation_conflict,
    /// The author added a node whose id already exists in the instance. The author's node is not added.
    node_exists_locally,
    /// The author added a node whose parent is not in the instance, because the parent was removed locally. Not added.
    parent_missing,
    /// The author still has a node that was removed locally. The node is not restored.
    node_removed_locally,
    /// The author removed a node, and it is kept because it or a live descendant has a local override, or the policy is `keep`.
    removal_blocked,
};

/// One diagnosed change. A node conflict has an empty `component` and `field`. A field conflict names the field. For a
/// relation conflict, `node` is the source, `component` is the relation kind and `field` is the target node id.
pub const Conflict = struct {
    /// Why the change was kept or refused.
    kind: ConflictKind,
    /// Local id of the node the conflict concerns. Owned by the `Report`.
    node: []const u8,
    /// `namespace.name@version` of the component or relation kind, or empty. Owned by the `Report`.
    component: []const u8,
    /// Field name, or the target node id of a relation, or empty. Owned by the `Report`.
    field: []const u8,
};

/// Collects the diagnoses of one reload. It owns the strings it stores, so it outlives the reload's input definitions.
/// Release it with `deinit`.
pub const Report = struct {
    /// Allocator of every stored string and of the list.
    allocator: std.mem.Allocator,
    /// Every diagnosed change, in planning order. A failed reload may leave some entries behind.
    conflicts: std.ArrayList(Conflict) = .empty,

    /// Returns an empty report whose strings are allocated with `allocator`.
    pub fn init(allocator: std.mem.Allocator) Report {
        return .{ .allocator = allocator };
    }

    /// Releases every conflict, its strings and the list.
    pub fn deinit(self: *Report) void {
        for (self.conflicts.items) |conflict| {
            self.allocator.free(conflict.node);
            self.allocator.free(conflict.component);
            self.allocator.free(conflict.field);
        }
        self.conflicts.deinit(self.allocator);
        self.* = undefined;
    }

    fn add(self: *Report, kind: ConflictKind, node: NodeId, component: ?TypeRef, field: []const u8) !void {
        const node_copy = try self.allocator.dupe(u8, node);
        errdefer self.allocator.free(node_copy);
        const component_copy = if (component) |ref|
            try std.fmt.allocPrint(self.allocator, "{s}.{s}@{d}", .{ ref.namespace, ref.name, ref.version })
        else
            try self.allocator.dupe(u8, "");
        errdefer self.allocator.free(component_copy);
        const field_copy = try self.allocator.dupe(u8, field);
        errdefer self.allocator.free(field_copy);
        try self.conflicts.append(self.allocator, .{ .kind = kind, .node = node_copy, .component = component_copy, .field = field_copy });
    }
};

/// Plans the patches that move `live` to `next`, given the authored baseline `old`. The returned slice and every
/// value it refers to live in `scratch`, and it is valid for `live` as `patch.applyWithUndo` takes it. Diagnoses go to
/// `report` when it is not null. Errors: `UnsupportedStructuralChange` (a kept node changed its parent or template),
/// `UnknownComponentType`, `InvalidComponentValue` (a component value that is not an object), `UnknownNodeReference`,
/// and `OutOfMemory`.
pub fn plan(
    scratch: std.mem.Allocator,
    catalog: *const binding.Catalog,
    live: *const Definition,
    old: *const Definition,
    next: *const Definition,
    options: Options,
    report: ?*Report,
) ![]Patch {
    var planner: Planner = .{
        .scratch = scratch,
        .catalog = catalog,
        .live = live,
        .old = old,
        .next = next,
        .policy = options.removed_nodes,
        .report = report,
    };
    try planner.run();
    return planner.ops.items;
}

/// The state of one planning run. All slices and maps are allocated in `scratch`.
const Planner = struct {
    scratch: std.mem.Allocator,
    catalog: *const binding.Catalog,
    live: *const Definition,
    old: *const Definition,
    next: *const Definition,
    policy: RemovePolicy,
    report: ?*Report,
    live_index: Index = .empty,
    old_index: Index = .empty,
    next_index: Index = .empty,
    /// For each node of `old`: whether the plan despawns it. A removed child of a removed node is also true, but
    /// is covered by its parent's removal.
    removing: []bool = &.{},
    /// For each node of `next`: whether the node exists in the instance once the plan has run.
    present: []bool = &.{},
    ops: std.ArrayList(Patch) = .empty,

    fn run(self: *Planner) !void {
        self.live_index = try buildIndex(self.scratch, self.live.nodes);
        self.old_index = try buildIndex(self.scratch, self.old.nodes);
        self.next_index = try buildIndex(self.scratch, self.next.nodes);
        self.removing = try self.scratch.alloc(bool, self.old.nodes.len);
        @memset(self.removing, false);
        self.present = try self.scratch.alloc(bool, self.next.nodes.len);
        @memset(self.present, false);

        try self.checkStructure();
        try self.classifyRemovals();
        try self.planAdds();
        try self.planKept();
        try self.planRelationRemovals();
        try self.planRemovals();
        try self.planRelationSets();
    }

    /// Rejects a kept node whose parent or template use changed. Such a change needs a fresh instance.
    fn checkStructure(self: *Planner) !void {
        for (self.next.nodes) |node| {
            const old_node = self.oldNode(node.id) orelse continue;
            if (!sameParent(old_node.parent, node.parent) or !definition.sameTemplateUse(old_node.template, node.template)) {
                return error.UnsupportedStructuralChange;
            }
        }
    }

    /// Decides which nodes the author removed are despawned, and reports the ones that are kept.
    fn classifyRemovals(self: *Planner) !void {
        for (self.old.nodes, 0..) |node, i| {
            if (self.next_index.contains(node.id)) continue;
            // Already removed locally: nothing to despawn, and the author's removal is already in effect.
            if (!self.live_index.contains(node.id)) continue;
            if (self.policy == .despawn_if_unmodified and !self.subtreeModified(node.id)) {
                self.removing[i] = true;
            } else {
                try self.note(.removal_blocked, node.id, null, "");
            }
        }
    }

    /// Plans every node the author added, parents first. A pass decides every node whose parent is decided, so a
    /// node whose parent was refused is refused too.
    fn planAdds(self: *Planner) !void {
        const decided = try self.scratch.alloc(bool, self.next.nodes.len);
        @memset(decided, false);
        for (self.next.nodes, 0..) |node, i| {
            if (!self.old_index.contains(node.id)) continue;
            // A kept node is present when the live instance still has it. A locally removed kept node is not restored.
            decided[i] = true;
            self.present[i] = self.live_index.contains(node.id);
        }

        var progress = true;
        while (progress) {
            progress = false;
            for (self.next.nodes, 0..) |node, i| {
                if (decided[i]) continue;
                const parent_index: ?usize = if (node.parent) |parent_id|
                    self.next_index.get(parent_id) orelse return error.UnknownNodeReference
                else
                    null;
                // Wait until the parent is decided, so it is either added or refused first.
                if (parent_index) |parent| {
                    if (!decided[parent]) continue;
                }
                decided[i] = true;
                progress = true;
                if (self.live_index.contains(node.id)) {
                    try self.note(.node_exists_locally, node.id, null, "");
                    continue;
                }
                if (parent_index) |parent| {
                    if (!self.present[parent]) {
                        try self.note(.parent_missing, node.id, null, "");
                        continue;
                    }
                }
                try self.emit(.{ .add_child = .{
                    .parent = node.parent,
                    .id = node.id,
                    .components = node.components,
                    .template = node.template,
                } });
                self.present[i] = true;
            }
        }
    }

    /// Plans the component changes of every node that the author kept.
    fn planKept(self: *Planner) !void {
        for (self.next.nodes) |node| {
            const old_node = self.oldNode(node.id) orelse continue;
            const live_index = self.live_index.get(node.id) orelse {
                try self.note(.node_removed_locally, node.id, null, "");
                continue;
            };
            try self.planComponents(node.id, old_node, node, self.live.nodes[live_index]);
        }
    }

    fn planComponents(self: *Planner, id: NodeId, old_node: Node, next_node: Node, live_node: Node) !void {
        for (next_node.components) |component| {
            const bound = self.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            const old_component = findComponent(old_node.components, component.type_ref);
            const live_component = findComponent(live_node.components, component.type_ref);
            if (old_component == null) {
                // The author added this component.
                if (live_component) |held| {
                    if (!componentEqual(bound, &held.value, &component.value)) try self.note(.component_conflict, id, component.type_ref, "");
                } else {
                    try self.emit(.{ .add_component = .{ .node = id, .component = component } });
                }
                continue;
            }
            const previous = old_component.?;
            const held = live_component orelse {
                // The component was removed locally, so the author's change to it cannot be applied on top.
                if (!componentEqual(bound, &previous.value, &component.value)) try self.note(.component_conflict, id, component.type_ref, "");
                continue;
            };
            try self.planFields(id, component.type_ref, bound, &previous.value, &component.value, &held.value);
        }
        for (old_node.components) |component| {
            if (findComponent(next_node.components, component.type_ref) != null) continue;
            const held = findComponent(live_node.components, component.type_ref) orelse continue;
            const bound = self.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            if (componentEqual(bound, &held.value, &component.value)) {
                try self.emit(.{ .remove_component = .{ .node = id, .component = component.type_ref } });
            } else {
                try self.note(.component_conflict, id, component.type_ref, "");
            }
        }
    }

    fn planFields(
        self: *Planner,
        id: NodeId,
        kind: TypeRef,
        bound: *const binding.ComponentBinding,
        old_value: *const ReflectValue,
        next_value: *const ReflectValue,
        live_value: *const ReflectValue,
    ) !void {
        if (old_value.* != .object or next_value.* != .object or live_value.* != .object) return error.InvalidComponentValue;
        for (next_value.object) |field| {
            if (isRuntimeField(bound, field.name)) continue;
            const old_field = objectField(old_value.object, field.name);
            if (old_field) |base| {
                if (valueEqual(base, &field.value)) continue;
            }
            if (objectField(live_value.object, field.name)) |current| {
                if (valueEqual(current, &field.value)) continue;
                if (old_field) |base| {
                    if (valueEqual(current, base)) {
                        try self.emit(.{ .set = .{ .node = id, .component = kind, .path = field.name, .value = field.value } });
                        continue;
                    }
                }
            }
            try self.note(.field_conflict, id, kind, field.name);
        }
    }

    /// Plans the removal of edges that the author removed, before any node is removed.
    fn planRelationRemovals(self: *Planner) !void {
        for (self.old.relations) |edge| {
            if (findEdge(self.next.relations, edge) != null) continue;
            const live_edge = findEdge(self.live.relations, edge) orelse continue;
            if (live_edge.required != edge.required) {
                try self.noteRelation(edge);
                continue;
            }
            try self.emit(.{ .remove_relation = .{ .relation = edge.relation, .source = edge.source, .target = edge.target } });
        }
    }

    /// Plans the despawn of each removed subtree. Only the roots of a removal are listed, because a root takes its
    /// subtree with it.
    fn planRemovals(self: *Planner) !void {
        for (self.old.nodes, 0..) |node, i| {
            if (!self.removing[i]) continue;
            if (node.parent) |parent_id| {
                const parent_index = self.old_index.get(parent_id) orelse return error.UnknownNodeReference;
                if (self.removing[parent_index]) continue;
            }
            try self.emit(.{ .remove_child = node.id });
        }
    }

    /// Plans the edges the author added or whose `required` flag the author changed, after every node exists.
    fn planRelationSets(self: *Planner) !void {
        for (self.next.relations) |edge| {
            if (!self.endpointPresent(edge.source) or !self.endpointPresent(edge.target)) continue;
            const old_edge = findEdge(self.old.relations, edge);
            if (findEdge(self.live.relations, edge)) |current| {
                if (current.required == edge.required) continue;
                if (old_edge) |base| {
                    if (current.required == base.required) {
                        try self.emit(.{ .set_relation = edge });
                        continue;
                    }
                }
                try self.noteRelation(edge);
                continue;
            }
            if (old_edge) |base| {
                // The author kept this edge and it was removed locally, so the local removal stands unless the flag changed.
                if (base.required != edge.required) try self.noteRelation(edge);
                continue;
            }
            try self.emit(.{ .set_relation = edge });
        }
    }

    /// Whether a node of `next` exists in the instance once the plan has run.
    fn endpointPresent(self: *const Planner, id: NodeId) bool {
        const index = self.next_index.get(id) orelse return false;
        return self.present[index];
    }

    fn oldNode(self: *const Planner, id: NodeId) ?Node {
        const index = self.old_index.get(id) orelse return null;
        return self.old.nodes[index];
    }

    /// Whether the live subtree of `root` (the node and its live descendants) holds a local override or a local change
    /// of its structure. Such a subtree is kept when the author removes its root.
    fn subtreeModified(self: *const Planner, root: NodeId) bool {
        for (self.live.nodes) |node| {
            if (self.inSubtree(node, root) and self.nodeModified(node)) return true;
        }
        return false;
    }

    fn inSubtree(self: *const Planner, node: Node, root: NodeId) bool {
        var current = node;
        var steps: usize = 0;
        while (steps <= self.live.nodes.len) : (steps += 1) {
            if (std.mem.eql(u8, current.id, root)) return true;
            const parent_id = current.parent orelse return false;
            const index = self.live_index.get(parent_id) orelse return false;
            current = self.live.nodes[index];
        }
        return false;
    }

    /// Whether a live node differs from its baseline: it is local, or its hierarchy, components, relations or children
    /// differ from the baseline.
    fn nodeModified(self: *const Planner, live_node: Node) bool {
        const old_node = self.oldNode(live_node.id) orelse return true;
        if (!sameParent(old_node.parent, live_node.parent)) return true;
        if (!definition.sameTemplateUse(old_node.template, live_node.template)) return true;
        if (!self.componentsMatch(old_node, live_node)) return true;
        if (!self.relationsMatch(live_node.id)) return true;
        for (self.live.nodes) |other| {
            if (!parentIs(other, live_node.id)) continue;
            const old_other = self.oldNode(other.id) orelse return true;
            if (!parentIs(old_other, live_node.id)) return true;
        }
        for (self.old.nodes) |other| {
            if (!parentIs(other, live_node.id)) continue;
            if (!self.live_index.contains(other.id)) return true;
        }
        return false;
    }

    fn componentsMatch(self: *const Planner, old_node: Node, live_node: Node) bool {
        for (live_node.components) |component| {
            const old_component = findComponent(old_node.components, component.type_ref) orelse return false;
            const bound = self.catalog.component(component.type_ref) orelse return false;
            if (!componentEqual(bound, &component.value, &old_component.value)) return false;
        }
        for (old_node.components) |component| {
            if (findComponent(live_node.components, component.type_ref) == null) return false;
        }
        return true;
    }

    fn relationsMatch(self: *const Planner, id: NodeId) bool {
        for (self.live.relations) |edge| {
            if (!touches(edge, id)) continue;
            const old_edge = findEdge(self.old.relations, edge) orelse return false;
            if (old_edge.required != edge.required) return false;
        }
        for (self.old.relations) |edge| {
            if (!touches(edge, id)) continue;
            if (findEdge(self.live.relations, edge) == null) return false;
        }
        return true;
    }

    fn emit(self: *Planner, op: Patch) !void {
        try self.ops.append(self.scratch, op);
    }

    fn note(self: *Planner, kind: ConflictKind, id: NodeId, component: ?TypeRef, field: []const u8) !void {
        if (self.report) |report| try report.add(kind, id, component, field);
    }

    fn noteRelation(self: *Planner, edge: Relation) !void {
        try self.note(.relation_conflict, edge.source, edge.relation, edge.target);
    }
};

fn buildIndex(scratch: std.mem.Allocator, nodes: []const Node) !Index {
    var index: Index = .empty;
    try index.ensureTotalCapacity(scratch, @intCast(nodes.len));
    for (nodes, 0..) |node, i| index.putAssumeCapacity(node.id, i);
    return index;
}

fn sameParent(a: ?NodeId, b: ?NodeId) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

fn parentIs(node: Node, id: NodeId) bool {
    const parent = node.parent orelse return false;
    return std.mem.eql(u8, parent, id);
}

fn touches(edge: Relation, id: NodeId) bool {
    return std.mem.eql(u8, edge.source, id) or std.mem.eql(u8, edge.target, id);
}

fn findComponent(components: []const definition.Component, kind: TypeRef) ?*const definition.Component {
    for (components) |*component| {
        if (component.type_ref.eql(kind)) return component;
    }
    return null;
}

/// The relation with the same kind and endpoints as `key`, ignoring its `required` flag.
fn findEdge(relations: []const Relation, key: Relation) ?Relation {
    for (relations) |edge| {
        if (edge.relation.eql(key.relation) and std.mem.eql(u8, edge.source, key.source) and std.mem.eql(u8, edge.target, key.target)) {
            return edge;
        }
    }
    return null;
}

fn isRuntimeField(bound: *const binding.ComponentBinding, name: []const u8) bool {
    for (bound.runtime_fields) |field| {
        if (std.mem.eql(u8, field.name, name)) return true;
    }
    return false;
}

/// Compares two component values field by field. Runtime-owned fields of `bound` are left out, and the order of the
/// fields does not matter.
fn componentEqual(bound: *const binding.ComponentBinding, a: *const ReflectValue, b: *const ReflectValue) bool {
    if (a.* != .object or b.* != .object) return valueEqual(a, b);
    for (a.object) |field| {
        if (isRuntimeField(bound, field.name)) continue;
        const other = objectField(b.object, field.name) orelse return false;
        if (!valueEqual(&field.value, other)) return false;
    }
    for (b.object) |field| {
        if (isRuntimeField(bound, field.name)) continue;
        if (objectField(a.object, field.name) == null) return false;
    }
    return true;
}

fn objectField(fields: []const ReflectValue.ObjectField, name: []const u8) ?*const ReflectValue {
    for (fields) |*field| {
        if (std.mem.eql(u8, field.name, name)) return &field.value;
    }
    return null;
}

/// Structural equality of two reflected values. Object fields are matched by name, so their order does not matter.
fn valueEqual(a: *const ReflectValue, b: *const ReflectValue) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .null => true,
        .boolean => |value| value == b.boolean,
        .signed => |value| value == b.signed,
        .unsigned => |value| value == b.unsigned,
        .float => |value| value == b.float or (std.math.isNan(value) and std.math.isNan(b.float)),
        .string => |text| std.mem.eql(u8, text, b.string),
        .array => |items| blk: {
            if (items.len != b.array.len) break :blk false;
            for (items, b.array) |*x, *y| {
                if (!valueEqual(x, y)) break :blk false;
            }
            break :blk true;
        },
        .object => |fields| blk: {
            for (fields) |field| {
                const other = objectField(b.object, field.name) orelse break :blk false;
                if (!valueEqual(&field.value, other)) break :blk false;
            }
            break :blk fields.len == b.object.len;
        },
        .optional => |maybe| blk: {
            const other = b.optional;
            if (maybe) |x| {
                const y = other orelse break :blk false;
                break :blk valueEqual(x, y);
            }
            break :blk other == null;
        },
        .tagged => |tagged| blk: {
            if (!std.mem.eql(u8, tagged.tag, b.tagged.tag)) break :blk false;
            if (tagged.value) |x| {
                const y = b.tagged.value orelse break :blk false;
                break :blk valueEqual(x, y);
            }
            break :blk b.tagged.value == null;
        },
    };
}
