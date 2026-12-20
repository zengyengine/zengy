//! Scene composition IR (A06.2): the single canonical value that Zig builders, patches and future
//! textual sources produce, which validation, fingerprinting and lowering consume.
//!
//! Identity rules:
//! - `NodeId` is the authored local id, unique within one definition. It is never a runtime
//!   `EntityHandle` and never derived from a child index. Parents, relations and patches address
//!   nodes by id only.
//! - Component and relation kinds are identified by `TypeRef` (namespace, name, version). Component
//!   values are `ReflectValue` trees; lowering converts them through a `binding.Catalog`.
//! - Asset and template URIs are `AssetReference` values (`assets.reference.AssetRef`). A node may
//!   instance a template declared in `Definition.template_refs`; its entity is created by the template
//!   and its asset slots are filled from the node's `TemplateUse.slots` (A06.5).
//!
//! This IR is deliberately separate from `scene.authoring.SceneDocument` (editor placements keyed by
//! logical id), from `prefab.Prefab` (a runtime instance plan), and from world snapshots (persisted
//! state). Converting between them is an adapter's job, not a shared type.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");

const ReflectValue = engine.ReflectValue;

/// One named asset slot of a template, bound to a URI. Same shape as the A05 binding table entry, so a
/// node's slots pass to `AssetTemplate.instantiate` without conversion.
pub const SlotBinding = assets.BindingTable.Entry;

/// Longest accepted node id, in bytes.
pub const max_node_id_len = 128;

/// Authored local id of a scene node. Borrowed in views; owned by the `Definition` arena otherwise.
pub const NodeId = []const u8;

/// Returns whether `id` is a legal node id: 1 to 128 bytes from `[A-Za-z0-9_.-]`. The slash is
/// reserved for scoped patch paths.
pub fn isValidNodeId(id: NodeId) bool {
    if (id.len == 0 or id.len > max_node_id_len) return false;
    for (id) |byte| switch (byte) {
        'A'...'Z', 'a'...'z', '0'...'9', '_', '-', '.' => {},
        else => return false,
    };
    return true;
}

/// Versioned identity of a component or relation kind, as named by the scene source.
pub const TypeRef = struct {
    namespace: []const u8,
    name: []const u8,
    version: u32 = 1,

    /// Returns true when both refer to the same namespace, name and version.
    pub fn eql(a: TypeRef, b: TypeRef) bool {
        return a.version == b.version and std.mem.eql(u8, a.namespace, b.namespace) and std.mem.eql(u8, a.name, b.name);
    }

    /// Orders by namespace, then name, then version. This is the canonical order.
    pub fn lessThan(a: TypeRef, b: TypeRef) bool {
        const by_namespace = std.mem.order(u8, a.namespace, b.namespace);
        if (by_namespace != .eq) return by_namespace == .lt;
        const by_name = std.mem.order(u8, a.name, b.name);
        if (by_name != .eq) return by_name == .lt;
        return a.version < b.version;
    }
};

/// Reflected component value on a node. `value` is an object of authored fields. Fields that are
/// absent take their declared defaults during lowering, and explicit values (including zero and
/// null) are kept.
pub const Component = struct {
    type_ref: TypeRef,
    value: ReflectValue,
};

/// Instancing of a template as the entity of one node. `uri` must be declared in
/// `Definition.template_refs`. The template creates the node's entity with its own component, so the
/// node's `components` must not contain that component kind. `slots` bind the template's asset fields by
/// field name; unbound required fields fail the whole instancing with `error.MissingAssetBinding`.
pub const TemplateUse = struct {
    uri: []const u8,
    slots: []const SlotBinding = &.{},
};

/// One scene node. Its position in the hierarchy is `parent` by id, not a child index.
pub const Node = struct {
    id: NodeId,
    /// Parent node id, or null for a root.
    parent: ?NodeId = null,
    /// Components in canonical order (by `TypeRef`) when the definition is canonical.
    components: []const Component = &.{},
    /// Template that creates this node's entity, or null for a plain entity.
    template: ?TemplateUse = null,
};

/// A directed edge `source -> target` of one relation kind between two nodes.
pub const Relation = struct {
    relation: TypeRef,
    source: NodeId,
    target: NodeId,
    /// Required relations are dependency edges: they, together with parent links, must not form a cycle.
    required: bool = false,
};

/// One parsed include call retained beside the flattened runtime definition.
pub const SourceInclude = struct {
    reference: []const u8,
    alias: []const u8,
    parent: ?NodeId = null,
    arguments: []const SourceArgument = &.{},
};

/// One named argument supplied to a parsed include.
pub const SourceArgument = struct {
    name: []const u8,
    value: ReflectValue,
};

/// One parsed field assignment in a ZSN v2 patch statement.
pub const SourcePatchSet = struct {
    path: []const u8,
    value: ReflectValue,
    /// True when the source used the v2 `reset PATH` form. `value` stores the resulting normalized value.
    reset: bool = false,
};

/// One parsed ZSN v2 patch statement, preserving its authored target and operation order.
pub const SourcePatch = struct {
    pub const Operation = enum { set_fields, remove_component };
    target: []const u8,
    component: TypeRef,
    operation: Operation = .set_fields,
    sets: []const SourcePatchSet = &.{},
};

/// One ZSN v2 relation removal, preserving the authored nested-include paths.
pub const SourceRelationRemoval = struct {
    source: []const u8,
    relation: TypeRef,
    target: []const u8,
};

/// One included document fetched while parsing a ZSN source, retained separately from the flattened definition.
/// `uri` is the resolver's stable document identity, or the authored reference path for legacy resolvers.
pub const ResolvedSourceDocument = struct {
    uri: []const u8,
    text: []const u8,
};

/// Source-level ZSN metadata retained for tools that need to preserve the root document, fetched include texts,
/// v2 include calls, patches and relation removals. `Definition.nodes` and `Definition.relations` remain flattened.
pub const SourceDocument = struct {
    version: u32,
    text: []const u8,
    /// Included authored documents, deduplicated by their path portion and kept in first-resolution order.
    included_documents: []const ResolvedSourceDocument = &.{},
    includes: []const SourceInclude = &.{},
    patches: []const SourcePatch = &.{},
    relation_removals: []const SourceRelationRemoval = &.{},
};

/// Untyped asset or template URI. Only the URI syntax is checked here (`AssetRef.validate`); the
/// asset type is decided when the reference is resolved.
pub const AssetReference = assets.reference.AssetRef(AnyAsset);

/// Placeholder asset type for URIs whose type is not known to the IR.
const AnyAsset = opaque {};

/// Stable digest of a canonical definition. Equal definitions produce equal digests.
pub const Fingerprint = [32]u8;

/// Every explicit failure of composition validation, building, patching and lowering.
pub const Error = error{
    /// The scene name is empty.
    InvalidSceneName,
    /// A node id is empty, longer than `max_node_id_len`, or contains a character outside `[A-Za-z0-9_.-]`.
    InvalidNodeId,
    /// Two nodes of one definition share an id.
    DuplicateNodeId,
    /// A parent, relation endpoint or patch target names no node of the definition.
    UnknownNodeReference,
    /// One node declares two components of the same kind.
    DuplicateComponent,
    /// The same relation kind links the same ordered pair of nodes twice.
    DuplicateRelation,
    /// A relation kind with `.one` cardinality has more than one edge at that end.
    RelationCardinalityConflict,
    /// Parent links and required relations form a cycle, so no instantiation order exists.
    RequiredRelationCycle,
    /// A component kind is not in the catalog (unknown namespace, name or version).
    UnknownComponentType,
    /// A relation kind is not in the catalog.
    UnknownRelationType,
    /// A component value does not satisfy its schema: wrong type, unknown or missing field, or out of bounds.
    InvalidComponentValue,
    /// An asset or template URI is malformed.
    InvalidUri,
    /// A node handle belongs to another builder or is out of range.
    InvalidNodeRef,
    /// The builder was already finished and accepts no more input.
    BuilderFinished,
    /// A patch addresses a component that the node does not have.
    ComponentNotFound,
    /// A patch path names a field that does not exist.
    PropertyNotFound,
    /// A patch path is empty, or addresses a value that cannot be set or reset in that way.
    InvalidPatchPath,
    /// A node instances a template, but the lowering context has no asset scope to own its leases
    /// (`instantiate` never has one). Use `load` with `LoadContext.asset_scope`.
    UnresolvedTemplate,
    /// A node instances a template URI that the lowering context's catalog does not contain.
    UnknownTemplate,
    /// A node instances a template URI that the definition does not declare in `template_refs`.
    UndeclaredTemplateRef,
    /// A template slot has an empty field name, a field bound twice, or a URI that fails validation.
    InvalidTemplateSlot,
    /// A patch removes a relation edge that does not exist.
    RelationNotFound,
    /// A patch batch would leave a declared asset dependency that no component value names, neither before nor
    /// after the batch. Such a dependency cannot be written to ZSN, and the batch cannot repair it, so the batch
    /// is rejected before anything changes. Dependencies that a batch stops using are removed instead.
    UnnamedAssetDependency,
    /// `ApplyOptions.expected_revision` names a revision the instance no longer has.
    StaleRevision,
    /// The instance was despawned and accepts no more patches.
    InstanceDespawned,
    OutOfMemory,
};

/// Borrowed view of the fields that structural checks read. `Definition.structure` and the builder
/// both produce one, so the same checks run on every source.
pub const Structure = struct {
    name: []const u8,
    nodes: []const Node = &.{},
    relations: []const Relation = &.{},
    asset_dependencies: []const AssetReference = &.{},
    template_refs: []const AssetReference = &.{},
};

/// An owned scene composition. All strings and reflected values live in `arena`, so `deinit`
/// releases everything. Obtain definitions from `Builder.finish` or `variant`; they are canonical.
pub const Definition = struct {
    /// Owns every byte this definition references.
    arena: std.heap.ArenaAllocator,
    /// Scene name, used as the scene's identity in diagnostics and fingerprints.
    name: []const u8,
    nodes: []const Node = &.{},
    relations: []const Relation = &.{},
    /// Assets the scene needs, checked for URI syntax. Each URI is named by a component value, and every
    /// patch batch that changes values recomputes this list (see `patch.variant`). The slice and its strings
    /// belong to `arena`.
    asset_dependencies: []const AssetReference = &.{},
    /// Templates instanced by nodes of the scene. Every `Node.template` URI must appear here.
    template_refs: []const AssetReference = &.{},
    /// Parsed source provenance, when this definition came from ZSN. It does not affect validation,
    /// fingerprints, or lowering; it exists for source-preserving tools and writers.
    source_document: ?SourceDocument = null,

    /// Releases the arena and therefore every node, value and string of the definition.
    pub fn deinit(self: *Definition) void {
        self.arena.deinit();
    }

    /// Returns the borrowed structural view of this definition.
    pub fn structure(self: *const Definition) Structure {
        return .{
            .name = self.name,
            .nodes = self.nodes,
            .relations = self.relations,
            .asset_dependencies = self.asset_dependencies,
            .template_refs = self.template_refs,
        };
    }

    /// Computes the canonical fingerprint. The digest does not depend on the order in which the
    /// definition was built: nodes, components, relations, URIs and object fields are sorted
    /// first. It does depend on every id, kind, value, URI and the scene name. An absent field and
    /// an explicit null produce different digests. Allocates only temporary sort indexes.
    pub fn fingerprint(self: *const Definition, allocator: std.mem.Allocator) Error!Fingerprint {
        return fingerprintOf(allocator, self.structure());
    }
};

/// Sorts nodes by id. Builders and patches call this to reach canonical order.
pub fn sortNodes(nodes: []Node) void {
    std.mem.sort(Node, nodes, {}, nodeLessThanCtx);
}

/// Sorts components by kind. Builders and patches call this to reach canonical order.
pub fn sortComponents(components: []Component) void {
    std.mem.sort(Component, components, {}, componentLessThanCtx);
}

/// Sorts relations by (kind, source, target). Builders and patches call this to reach canonical order.
pub fn sortRelations(relations: []Relation) void {
    std.mem.sort(Relation, relations, {}, relationLessThanCtx);
}

fn nodeLessThanCtx(_: void, a: Node, b: Node) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

fn componentLessThanCtx(_: void, a: Component, b: Component) bool {
    return a.type_ref.lessThan(b.type_ref);
}

fn relationLessThanCtx(_: void, a: Relation, b: Relation) bool {
    return relationLessThan(a, b);
}

fn relationLessThan(a: Relation, b: Relation) bool {
    if (!a.relation.eql(b.relation)) return a.relation.lessThan(b.relation);
    const by_source = std.mem.order(u8, a.source, b.source);
    if (by_source != .eq) return by_source == .lt;
    return std.mem.lessThan(u8, a.target, b.target);
}

fn nodeLessThan(a: Node, b: Node) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

fn componentLessThan(a: Component, b: Component) bool {
    return a.type_ref.lessThan(b.type_ref);
}

fn fieldLessThan(a: ReflectValue.ObjectField, b: ReflectValue.ObjectField) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn assetLessThan(a: AssetReference, b: AssetReference) bool {
    return std.mem.lessThan(u8, a.uri, b.uri);
}

/// Format tag hashed first, so the digest changes if the canonical encoding changes. v2 added the
/// per-node template use.
const format_tag = "zengy.scene.composition.v2";

fn fingerprintOf(allocator: std.mem.Allocator, s: Structure) Error!Fingerprint {
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    putString(&hasher, format_tag);
    putString(&hasher, s.name);

    const node_order = try sortedOrder(allocator, Node, s.nodes, nodeLessThan);
    defer allocator.free(node_order);
    putCount(&hasher, s.nodes.len);
    for (node_order) |node_index| {
        const node = s.nodes[node_index];
        putString(&hasher, node.id);
        putOptionalString(&hasher, node.parent);
        const component_order = try sortedOrder(allocator, Component, node.components, componentLessThan);
        defer allocator.free(component_order);
        putCount(&hasher, node.components.len);
        for (component_order) |component_index| {
            const component = node.components[component_index];
            putTypeRef(&hasher, component.type_ref);
            try putValue(&hasher, allocator, &component.value);
        }
        try putOptionalTemplate(&hasher, allocator, node.template);
    }

    const relation_order = try sortedOrder(allocator, Relation, s.relations, relationLessThan);
    defer allocator.free(relation_order);
    putCount(&hasher, s.relations.len);
    for (relation_order) |relation_index| {
        const relation = s.relations[relation_index];
        putTypeRef(&hasher, relation.relation);
        putString(&hasher, relation.source);
        putString(&hasher, relation.target);
        putTag(&hasher, @intFromBool(relation.required));
    }

    const asset_order = try sortedOrder(allocator, AssetReference, s.asset_dependencies, assetLessThan);
    defer allocator.free(asset_order);
    putCount(&hasher, s.asset_dependencies.len);
    for (asset_order) |asset_index| putString(&hasher, s.asset_dependencies[asset_index].uri);

    const template_order = try sortedOrder(allocator, AssetReference, s.template_refs, assetLessThan);
    defer allocator.free(template_order);
    putCount(&hasher, s.template_refs.len);
    for (template_order) |template_index| putString(&hasher, s.template_refs[template_index].uri);

    var digest: Fingerprint = undefined;
    hasher.final(&digest);
    return digest;
}

/// Returns the indexes of `items` in ascending `lessThan` order. The caller frees the slice.
fn sortedOrder(allocator: std.mem.Allocator, comptime T: type, items: []const T, comptime lessThan: fn (T, T) bool) Error![]usize {
    const order = try allocator.alloc(usize, items.len);
    for (order, 0..) |*slot, i| slot.* = i;
    const Context = struct {
        items: []const T,
        fn less(ctx: @This(), a: usize, b: usize) bool {
            return lessThan(ctx.items[a], ctx.items[b]);
        }
    };
    std.mem.sort(usize, order, Context{ .items = items }, Context.less);
    return order;
}

fn putValue(hasher: *std.crypto.hash.sha2.Sha256, allocator: std.mem.Allocator, value: *const ReflectValue) Error!void {
    switch (value.*) {
        .null => putTag(hasher, 0),
        .boolean => |flag| {
            putTag(hasher, 1);
            putTag(hasher, @intFromBool(flag));
        },
        .signed => |number| {
            putTag(hasher, 2);
            putU64(hasher, @bitCast(number));
        },
        .unsigned => |number| {
            putTag(hasher, 3);
            putU64(hasher, number);
        },
        .float => |number| {
            putTag(hasher, 4);
            putU64(hasher, canonicalFloatBits(number));
        },
        .string => |text| {
            putTag(hasher, 5);
            putString(hasher, text);
        },
        .array => |items| {
            putTag(hasher, 6);
            putCount(hasher, items.len);
            for (items) |*item| try putValue(hasher, allocator, item);
        },
        .object => |fields| {
            putTag(hasher, 7);
            putCount(hasher, fields.len);
            const order = try sortedOrder(allocator, ReflectValue.ObjectField, fields, fieldLessThan);
            defer allocator.free(order);
            for (order) |field_index| {
                putString(hasher, fields[field_index].name);
                try putValue(hasher, allocator, &fields[field_index].value);
            }
        },
        .optional => |maybe| {
            putTag(hasher, 8);
            if (maybe) |inner| {
                putTag(hasher, 1);
                try putValue(hasher, allocator, inner);
            } else {
                putTag(hasher, 0);
            }
        },
        .tagged => |tagged| {
            putTag(hasher, 9);
            putString(hasher, tagged.tag);
            if (tagged.value) |inner| {
                putTag(hasher, 1);
                try putValue(hasher, allocator, inner);
            } else {
                putTag(hasher, 0);
            }
        },
    }
}

/// Collapses every zero to +0 and every NaN to one canonical NaN, so equal values hash equally.
fn canonicalFloatBits(number: f64) u64 {
    if (std.math.isNan(number)) return @bitCast(std.math.nan(f64));
    if (number == 0) return 0;
    return @bitCast(number);
}

fn putTag(hasher: *std.crypto.hash.sha2.Sha256, tag: u8) void {
    hasher.update(&.{tag});
}

fn putU64(hasher: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var buffer: [8]u8 = undefined;
    std.mem.writeInt(u64, &buffer, value, .little);
    hasher.update(&buffer);
}

fn putCount(hasher: *std.crypto.hash.sha2.Sha256, count: usize) void {
    putU64(hasher, @intCast(count));
}

fn putString(hasher: *std.crypto.hash.sha2.Sha256, text: []const u8) void {
    putCount(hasher, text.len);
    hasher.update(text);
}

fn putOptionalString(hasher: *std.crypto.hash.sha2.Sha256, text: ?[]const u8) void {
    if (text) |value| {
        putTag(hasher, 1);
        putString(hasher, value);
    } else {
        putTag(hasher, 0);
    }
}

/// Hashes a node's template use: absent, or the URI and its slots sorted by field name.
fn putOptionalTemplate(hasher: *std.crypto.hash.sha2.Sha256, allocator: std.mem.Allocator, use: ?TemplateUse) Error!void {
    const value = use orelse {
        putTag(hasher, 0);
        return;
    };
    putTag(hasher, 1);
    putString(hasher, value.uri);
    const order = try sortedOrder(allocator, SlotBinding, value.slots, slotLessThan);
    defer allocator.free(order);
    putCount(hasher, value.slots.len);
    for (order) |slot_index| {
        putString(hasher, value.slots[slot_index].field);
        putString(hasher, value.slots[slot_index].uri);
    }
}

fn slotLessThan(a: SlotBinding, b: SlotBinding) bool {
    return std.mem.lessThan(u8, a.field, b.field);
}

/// Returns whether two template uses are equal: both absent, or the same URI with the same slots by field name.
pub fn sameTemplateUse(a: ?TemplateUse, b: ?TemplateUse) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    if (!std.mem.eql(u8, x.uri, y.uri) or x.slots.len != y.slots.len) return false;
    for (x.slots, y.slots) |p, q| {
        if (!std.mem.eql(u8, p.field, q.field) or !std.mem.eql(u8, p.uri, q.uri)) return false;
    }
    return true;
}

/// Returns whether `refs` contains a reference whose URI equals `uri`.
pub fn declaresTemplate(refs: []const AssetReference, uri: []const u8) bool {
    for (refs) |reference| {
        if (std.mem.eql(u8, reference.uri, uri)) return true;
    }
    return false;
}

fn putTypeRef(hasher: *std.crypto.hash.sha2.Sha256, type_ref: TypeRef) void {
    putString(hasher, type_ref.namespace);
    putString(hasher, type_ref.name);
    putU64(hasher, type_ref.version);
}
