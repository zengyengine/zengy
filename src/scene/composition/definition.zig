//! Scene composition IR (A06.2): the single canonical value that Zig builders, patches and future
//! textual sources produce, which validation, fingerprinting and lowering consume.
//!
//! Identity rules:
//! - `NodeId` is the authored local id, unique within one definition. It is never a runtime
//!   `EntityHandle` and never derived from a child index. Parents, relations and patches address
//!   nodes by id only.
//! - Component and relation kinds are identified by `TypeRef` (namespace, name, version). Component
//!   values are `ReflectValue` trees; lowering converts them through a `binding.Catalog`.
//! - Asset and template URIs are `AssetReference` values (`assets.reference.AssetRef`). Template
//!   references are recorded and fingerprinted, but lowering rejects them until template resolution
//!   exists (A06.5).
//!
//! This IR is deliberately separate from `scene.authoring.SceneDocument` (editor placements keyed by
//! logical id), from `prefab.Prefab` (a runtime instance plan), and from world snapshots (persisted
//! state). Converting between them is an adapter's job, not a shared type.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");

const ReflectValue = engine.ReflectValue;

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

/// One scene node. Its position in the hierarchy is `parent` by id, not a child index.
pub const Node = struct {
    id: NodeId,
    /// Parent node id, or null for a root.
    parent: ?NodeId = null,
    /// Components in canonical order (by `TypeRef`) when the definition is canonical.
    components: []const Component = &.{},
};

/// A directed edge `source -> target` of one relation kind between two nodes.
pub const Relation = struct {
    relation: TypeRef,
    source: NodeId,
    target: NodeId,
    /// Required relations are dependency edges: they, together with parent links, must not form a cycle.
    required: bool = false,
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
    /// The definition references a template, which lowering cannot resolve yet (A06.5).
    UnresolvedTemplate,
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
    /// Assets the scene needs, checked for URI syntax.
    asset_dependencies: []const AssetReference = &.{},
    /// Templates (scenes or prefabs) instanced by the scene. Lowering rejects them until A06.5.
    template_refs: []const AssetReference = &.{},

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

/// Format tag hashed first, so the digest changes if the canonical encoding changes.
const format_tag = "zengy.scene.composition.v1";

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

fn putTypeRef(hasher: *std.crypto.hash.sha2.Sha256, type_ref: TypeRef) void {
    putString(hasher, type_ref.namespace);
    putString(hasher, type_ref.name);
    putU64(hasher, type_ref.version);
}
