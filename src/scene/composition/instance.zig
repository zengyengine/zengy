//! Lowering of a validated scene composition into a World (A06.2 instancing).
//!
//! `instantiate` runs in two phases. First it validates the definition against the catalog and
//! decodes every component into native bytes, allocating only outside the World. Only then does it
//! mutate the World: it registers pools and relation sets, spawns the nodes, sets hierarchy through
//! `scene.graph.reparent`, writes components, and connects relations. Any failure after the first
//! spawn despawns every entity this call created, so the World's entity count is restored.
//!
//! Component pools and relation sets registered for the definition stay registered after a failed
//! call. They hold no scene entities.

const std = @import("std");
const engine = @import("engine");
const graph = @import("../graph.zig");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");

const EntityHandle = engine.EntityHandle;

/// Entities created by one `instantiate` call, addressable by authored id. Owns copies of the ids.
/// `deinit` releases bookkeeping only. Use `despawn` to remove the entities from the World.
pub const SceneInstance = struct {
    allocator: std.mem.Allocator,
    /// Authored id of each node, parallel to `entities`.
    ids: [][]u8,
    entities: []EntityHandle,
    despawned: bool = false,

    /// Returns the entity of node `id`, or null for an unknown id or after `despawn`.
    pub fn find(self: *const SceneInstance, id: definition.NodeId) ?EntityHandle {
        if (self.despawned) return null;
        for (self.ids, self.entities) |candidate, entity| {
            if (std.mem.eql(u8, candidate, id)) return entity;
        }
        return null;
    }

    /// Number of nodes this instance was lowered from.
    pub fn len(self: *const SceneInstance) usize {
        return self.entities.len;
    }

    /// Despawns every entity of the instance. Relation edges go with them, because relation sets
    /// are attached to the World. Every entity is attempted, then the first error is returned.
    /// Afterwards `find` returns null. Calling it again does nothing.
    pub fn despawn(self: *SceneInstance, world: *engine.World) !void {
        if (self.despawned) return;
        var failure: ?anyerror = null;
        for (self.entities) |entity| {
            _ = world.despawn(entity) catch |err| {
                if (failure == null) failure = err;
                continue;
            };
        }
        self.despawned = true;
        if (failure) |err| return err;
    }

    /// Releases the id copies and the entity list. Does not despawn the entities.
    pub fn deinit(self: *SceneInstance) void {
        for (self.ids) |id| self.allocator.free(id);
        self.allocator.free(self.ids);
        self.allocator.free(self.entities);
        self.* = undefined;
    }
};

/// Lowers `source` into `world`, connecting relation kinds through `relations`. The registry must be
/// attached to the same World and outlive the returned instance.
///
/// Errors: every structural or catalog error in `definition.Error` (including `InvalidComponentValue`
/// and `UnresolvedTemplate`), `OutOfMemory`, and World or relationship errors that occur after
/// validation. Every error leaves the World's entity count as it was before the call.
pub fn instantiate(
    allocator: std.mem.Allocator,
    world: *engine.World,
    relations: *engine.relationships.Registry,
    catalog: *const binding.Catalog,
    source: *const definition.Definition,
) !SceneInstance {
    try validate.checkDefinition(allocator, source.structure(), catalog, null);
    if (source.template_refs.len != 0) return error.UnresolvedTemplate;

    const nodes = source.nodes;
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    defer index.deinit(allocator);
    try index.ensureTotalCapacity(allocator, @intCast(nodes.len));
    for (nodes, 0..) |node, i| index.putAssumeCapacity(node.id, i);

    // Phase 1: decode everything outside the World.
    const Prepared = struct {
        node: usize,
        bound: *const binding.ComponentBinding,
        bytes: []u8,
        type_id: engine.ComponentTypeId = 0,
    };
    var prepared: std.ArrayList(Prepared) = .empty;
    defer {
        for (prepared.items) |item| allocator.free(item.bytes);
        prepared.deinit(allocator);
    }
    for (nodes, 0..) |node, n| {
        for (node.components) |component| {
            const bound = catalog.component(component.type_ref).?;
            const bytes = try allocator.alloc(u8, bound.size);
            errdefer allocator.free(bytes);
            bound.decode(&component.value, bytes) catch return error.InvalidComponentValue;
            try prepared.append(allocator, .{ .node = n, .bound = bound, .bytes = bytes });
        }
    }

    const relation_bindings = try allocator.alloc(*const binding.RelationBinding, source.relations.len);
    defer allocator.free(relation_bindings);
    for (source.relations, 0..) |relation, r| relation_bindings[r] = catalog.relation(relation.relation).?;

    const ids = try allocator.alloc([]u8, nodes.len);
    var ids_ready: usize = 0;
    errdefer {
        for (ids[0..ids_ready]) |id| allocator.free(id);
        allocator.free(ids);
    }
    for (nodes, 0..) |node, i| {
        ids[i] = try allocator.dupe(u8, node.id);
        ids_ready = i + 1;
    }
    const entities = try allocator.alloc(EntityHandle, nodes.len);
    errdefer allocator.free(entities);

    // Phase 2: register kinds (no scene entities yet), then mutate the World.
    for (prepared.items) |*item| item.type_id = try item.bound.register(world);
    for (relation_bindings) |bound| try bound.register(relations, world);

    var spawned: usize = 0;
    errdefer despawnAll(world, entities[0..spawned]);
    for (entities) |*slot| {
        slot.* = try world.spawn();
        spawned += 1;
    }

    for (nodes, 0..) |node, i| {
        const parent_id = node.parent orelse continue;
        try graph.reparent(world, entities[i], entities[index.get(parent_id).?], .{});
    }
    for (prepared.items) |item| {
        try world.setRaw(entities[item.node], item.type_id, item.bytes);
    }
    for (source.relations, relation_bindings) |relation, bound| {
        _ = try bound.connect(
            relations,
            entities[index.get(relation.source).?],
            entities[index.get(relation.target).?],
        );
    }

    return .{ .allocator = allocator, .ids = ids, .entities = entities };
}

/// Despawns `entities` in reverse order, ignoring errors. Used only to undo a failed `instantiate`.
fn despawnAll(world: *engine.World, entities: []const EntityHandle) void {
    var i = entities.len;
    while (i > 0) {
        i -= 1;
        _ = world.despawn(entities[i]) catch {};
    }
}
