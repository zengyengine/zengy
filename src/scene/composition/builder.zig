//! Zig code-first builder for scene composition (A06.3).
//!
//! The builder produces the same `Definition` that every other source produces, so there is no
//! second path to keep in sync. Component values are validated against their native schema when
//! they are added, and `finish` runs the structural checks and returns the canonical order.
//!
//! `NodeRef` handles are builder-local. They never reach the definition, which holds only authored
//! ids. A handle from another builder is rejected with `error.InvalidNodeRef`.

const std = @import("std");
const engine = @import("engine");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");

const native = engine.reflection.native;
const ReflectValue = engine.ReflectValue;
const Definition = definition.Definition;
const Error = definition.Error;
const TypeRef = definition.TypeRef;
const NodeId = definition.NodeId;
const Node = definition.Node;
const Component = definition.Component;
const Relation = definition.Relation;
const AssetReference = definition.AssetReference;
const SlotBinding = definition.SlotBinding;

/// Source of builder owner ids, so a `NodeRef` is rejected by any other builder.
var next_owner = std.atomic.Value(u32).init(1);

/// Handle to a node created by one `Builder`. Valid only for the builder that issued it.
pub const NodeRef = struct {
    owner: u32,
    index: u32,
};

/// Options for `Builder.relation`.
pub const RelationOptions = struct {
    /// Marks the edge as a dependency. It then takes part in the required-cycle check.
    required: bool = false,
};

const PendingNode = struct {
    id: NodeId,
    parent: ?u32,
    components: std.ArrayList(Component) = .empty,
    template: ?definition.TemplateUse = null,
};

const PendingRelation = struct {
    relation: TypeRef,
    source: u32,
    target: u32,
    required: bool,
};

/// Accumulates a scene and produces a canonical `Definition` in `finish`. Every allocation lives in
/// one arena, which `finish` hands to the definition. Call `deinit` when `finish` was not reached.
pub const Builder = struct {
    arena: std.heap.ArenaAllocator,
    owner: u32,
    name: []const u8,
    nodes: std.ArrayList(PendingNode) = .empty,
    relations: std.ArrayList(PendingRelation) = .empty,
    asset_dependencies: std.ArrayList(AssetReference) = .empty,
    template_refs: std.ArrayList(AssetReference) = .empty,
    finished: bool = false,

    /// Starts a builder for a scene called `name` (copied). Errors: `OutOfMemory`.
    pub fn init(allocator: std.mem.Allocator, name: []const u8) Error!Builder {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const owned_name = try arena.allocator().dupe(u8, name);
        return .{
            .arena = arena,
            .owner = next_owner.fetchAdd(1, .monotonic),
            .name = owned_name,
        };
    }

    /// Releases the builder's memory. A no-op after a successful `finish`, because the definition
    /// took that memory over.
    pub fn deinit(self: *Builder) void {
        if (!self.finished) self.arena.deinit();
    }

    /// Adds a node with authored id `id`, under `parent` or as a root. Errors: `InvalidNodeId`,
    /// `DuplicateNodeId`, `InvalidNodeRef`, `BuilderFinished`, `OutOfMemory`.
    pub fn entity(self: *Builder, id: NodeId, parent: ?NodeRef) Error!NodeRef {
        try self.checkOpen();
        if (!definition.isValidNodeId(id)) return error.InvalidNodeId;
        const parent_index: ?u32 = if (parent) |ref| try self.resolve(ref) else null;
        for (self.nodes.items) |existing| {
            if (std.mem.eql(u8, existing.id, id)) return error.DuplicateNodeId;
        }
        const alloc = self.arena.allocator();
        const owned_id = try alloc.dupe(u8, id);
        const index: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(alloc, .{ .id = owned_id, .parent = parent_index });
        return .{ .owner = self.owner, .index = index };
    }

    /// Adds a component value to `node`. The value's type must declare `reflection` metadata. It is
    /// checked against its schema and stored in reflected form. Errors: `InvalidNodeRef`,
    /// `DuplicateComponent` (the node already has this kind), `InvalidComponentValue` (out of bounds
    /// or unrepresentable), `BuilderFinished`, `OutOfMemory`.
    pub fn component(self: *Builder, node: NodeRef, value: anytype) Error!void {
        const T = @TypeOf(value);
        if (@typeInfo(T) != .@"struct") @compileError("Builder.component expects a struct value with reflection metadata");
        const identity = comptime native.identityOf(T);
        try self.checkOpen();
        const index = try self.resolve(node);
        const type_ref: TypeRef = .{ .namespace = identity.namespace, .name = identity.name, .version = identity.version };

        const target = &self.nodes.items[index];
        for (target.components.items) |existing| {
            if (existing.type_ref.eql(type_ref)) return error.DuplicateComponent;
        }
        var checked = value;
        native.validate(T, &checked) catch return error.InvalidComponentValue;

        const alloc = self.arena.allocator();
        const reflected = native.toValue(T, alloc, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DepthExceeded => return error.InvalidComponentValue,
        };
        try target.components.append(alloc, .{ .type_ref = type_ref, .value = reflected });
    }

    /// Adds a component whose kind is only known at runtime, such as one read from ZSN text. The
    /// kind is looked up in `catalog`, and `value` is normalized through its binding (absent fields
    /// take their defaults, explicit values are kept), so the stored value equals the one `component`
    /// stores for the same data. The caller keeps ownership of `value`. Errors: `InvalidNodeRef`,
    /// `UnknownComponentType`, `DuplicateComponent`, `InvalidComponentValue` (schema mismatch, unknown
    /// or missing field, out of bounds), `BuilderFinished`, `OutOfMemory`.
    pub fn componentFromValue(
        self: *Builder,
        node: NodeRef,
        catalog: *const binding.Catalog,
        type_ref: TypeRef,
        value: *const ReflectValue,
    ) Error!void {
        try self.checkOpen();
        const index = try self.resolve(node);
        const bound = catalog.component(type_ref) orelse return error.UnknownComponentType;

        const target = &self.nodes.items[index];
        for (target.components.items) |existing| {
            if (existing.type_ref.eql(type_ref)) return error.DuplicateComponent;
        }
        const alloc = self.arena.allocator();
        const normalized = bound.normalize(alloc, value) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidComponentValue,
        };
        // Copy the kind into the arena: the caller may free the text it passed in.
        const owned_type: TypeRef = .{
            .namespace = try alloc.dupe(u8, type_ref.namespace),
            .name = try alloc.dupe(u8, type_ref.name),
            .version = type_ref.version,
        };
        try target.components.append(alloc, .{ .type_ref = owned_type, .value = normalized });
    }

    /// Links `source -> target` with relation kind `kind`. Errors: `InvalidNodeRef`,
    /// `DuplicateRelation`, `BuilderFinished`, `OutOfMemory`.
    pub fn relation(self: *Builder, source: NodeRef, kind: TypeRef, target: NodeRef, options: RelationOptions) Error!void {
        try self.checkOpen();
        const source_index = try self.resolve(source);
        const target_index = try self.resolve(target);
        for (self.relations.items) |existing| {
            if (existing.source == source_index and existing.target == target_index and existing.relation.eql(kind)) {
                return error.DuplicateRelation;
            }
        }
        const alloc = self.arena.allocator();
        const owned_kind: TypeRef = .{
            .namespace = try alloc.dupe(u8, kind.namespace),
            .name = try alloc.dupe(u8, kind.name),
            .version = kind.version,
        };
        try self.relations.append(alloc, .{
            .relation = owned_kind,
            .source = source_index,
            .target = target_index,
            .required = options.required,
        });
    }

    /// Declares an asset the scene depends on. The URI is checked for syntax and copied.
    /// Errors: `InvalidUri`, `BuilderFinished`, `OutOfMemory`.
    pub fn assetDependency(self: *Builder, uri: []const u8) Error!void {
        try self.checkOpen();
        const reference = try self.ownedReference(uri);
        try self.asset_dependencies.append(self.arena.allocator(), reference);
    }

    /// Records a template instanced by this scene without instancing it here. Duplicate URIs are kept
    /// once. Errors: `InvalidUri`, `BuilderFinished`, `OutOfMemory`.
    pub fn template(self: *Builder, uri: []const u8) Error!void {
        try self.checkOpen();
        _ = try self.declareTemplate(uri);
    }

    /// Adds a node whose entity is created by the template at `uri`, with its asset slots bound by
    /// `slots`. The URI is recorded in `template_refs` when it is not declared yet. The node may also
    /// carry components of other kinds. All input is validated before the node is added, so a failed
    /// call adds nothing except a template declaration. Errors: `InvalidNodeId`, `DuplicateNodeId`,
    /// `InvalidNodeRef`, `InvalidUri`, `InvalidTemplateSlot`, `BuilderFinished`, `OutOfMemory`.
    pub fn templateEntity(self: *Builder, id: NodeId, parent: ?NodeRef, uri: []const u8, slots: []const SlotBinding) Error!NodeRef {
        try self.checkOpen();
        for (slots, 0..) |slot, k| {
            if (slot.field.len == 0) return error.InvalidTemplateSlot;
            for (slots[0..k]) |earlier| {
                if (std.mem.eql(u8, earlier.field, slot.field)) return error.InvalidTemplateSlot;
            }
            AssetReference.init(slot.uri).validate() catch return error.InvalidUri;
        }
        const declared = try self.declareTemplate(uri);
        const node = try self.entity(id, parent);
        const alloc = self.arena.allocator();
        const owned_slots = try alloc.alloc(SlotBinding, slots.len);
        for (slots, owned_slots) |slot, *owned| {
            owned.* = .{ .field = try alloc.dupe(u8, slot.field), .uri = try alloc.dupe(u8, slot.uri) };
        }
        self.nodes.items[node.index].template = .{ .uri = declared, .slots = owned_slots };
        return node;
    }

    /// Returns the arena copy of `uri` after recording it in `template_refs` (once).
    fn declareTemplate(self: *Builder, uri: []const u8) Error![]const u8 {
        for (self.template_refs.items) |existing| {
            if (std.mem.eql(u8, existing.uri, uri)) return existing.uri;
        }
        const reference = try self.ownedReference(uri);
        try self.template_refs.append(self.arena.allocator(), reference);
        return reference.uri;
    }

    /// Validates the structure and returns the canonical definition, which takes over the builder's
    /// memory. On error the builder is still open and must be deinitialized. Errors: every
    /// structural error in `definition.Error` (for example `RequiredRelationCycle`), `BuilderFinished`.
    pub fn finish(self: *Builder) Error!Definition {
        try self.checkOpen();
        const alloc = self.arena.allocator();

        const nodes = try alloc.alloc(Node, self.nodes.items.len);
        for (self.nodes.items, 0..) |pending, i| {
            definition.sortComponents(pending.components.items);
            nodes[i] = .{
                .id = pending.id,
                .parent = if (pending.parent) |parent_index| self.nodes.items[parent_index].id else null,
                .components = pending.components.items,
                .template = pending.template,
            };
        }
        definition.sortNodes(nodes);

        const relations = try alloc.alloc(Relation, self.relations.items.len);
        for (self.relations.items, 0..) |pending, i| {
            relations[i] = .{
                .relation = pending.relation,
                .source = self.nodes.items[pending.source].id,
                .target = self.nodes.items[pending.target].id,
                .required = pending.required,
            };
        }
        definition.sortRelations(relations);

        try validate.checkStructure(alloc, .{
            .name = self.name,
            .nodes = nodes,
            .relations = relations,
            .asset_dependencies = self.asset_dependencies.items,
            .template_refs = self.template_refs.items,
        }, null);

        // Copy the arena only after every allocation above, so the definition sees the final state.
        self.finished = true;
        return .{
            .arena = self.arena,
            .name = self.name,
            .nodes = nodes,
            .relations = relations,
            .asset_dependencies = self.asset_dependencies.items,
            .template_refs = self.template_refs.items,
        };
    }

    fn ownedReference(self: *Builder, uri: []const u8) Error!AssetReference {
        const owned = try self.arena.allocator().dupe(u8, uri);
        const reference = AssetReference.init(owned);
        reference.validate() catch return error.InvalidUri;
        return reference;
    }

    fn checkOpen(self: *const Builder) Error!void {
        if (self.finished) return error.BuilderFinished;
    }

    fn resolve(self: *const Builder, ref: NodeRef) Error!u32 {
        if (ref.owner != self.owner or ref.index >= self.nodes.items.len) return error.InvalidNodeRef;
        return ref.index;
    }
};
