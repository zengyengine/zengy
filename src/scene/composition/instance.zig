//! Lowering of scene compositions into a World, and live patching of a lowered instance (A06.2, A06.5).
//!
//! One path moves the World. `reconcile` takes the live state (the nodes, relations and entities of the
//! definition the World realizes) and a target definition, and makes the World match the target. `load`
//! reconciles from an empty state; `SceneInstance.apply` reconciles from the instance's definition to the
//! patched one. Both therefore share validation, template instancing, component encoding and rollback.
//!
//! Work order inside `reconcile`:
//! 1. Create: spawn the new nodes (instancing their templates), link them under their parents, write
//!    their unmanaged components, then write the managed components (components with asset leases)
//!    through the asset scope in two phases: every lease is acquired first, then every value is committed.
//!    Next disconnect the relation edges the target drops, then connect the new edges. Each step that changes
//!    the World is journaled.
//! 2. Remove: drop the components and the nodes the target no longer has, with their subtrees. A managed
//!    component is removed through the scope, so its leases are released.
//!
//! A failure in step 1 rolls the journal back in reverse order: spawned entities are despawned (which
//! releases the leases they hold), restored or added components are reverted, and edges are reverted. A
//! managed component that was replaced is restored through the scope. Step 2 runs only after every fallible
//! operation of step 1 has succeeded, so its failures are returned without rollback. Rollback itself is best
//! effort when the World's own allocator or the asset provider fails.
//! The relation registry may replace an edge at a `.one` end while connecting; such a replacement is not
//! journaled and is not restored by a rollback.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
const graph = @import("../graph.zig");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");
const patch_mod = @import("patch.zig");

const EntityHandle = engine.EntityHandle;
const ComponentTypeId = engine.ComponentTypeId;
const Definition = definition.Definition;
const Node = definition.Node;
const Relation = definition.Relation;
const Component = definition.Component;
const TypeRef = definition.TypeRef;
const TemplateUse = definition.TemplateUse;

/// Everything a load or a patch takes from the caller. The pointers are borrowed for the call, and the
/// World, the relation registry and the asset scope must outlive every instance created with them.
pub const LoadContext = struct {
    world: *engine.World,
    relations: *engine.relationships.Registry,
    catalog: *const binding.Catalog,
    /// Asset scope that owns the leases of template instances and of managed components (components that hold
    /// `AssetLease` fields). Required when a node instances a template or a change writes or removes a managed
    /// component; a load or patch without it fails with `MissingAssetScope`. Its despawn observer must be
    /// attached, so that despawning an instance entity releases the leases it holds.
    asset_scope: ?*assets.EntityAssetBindings = null,
};

/// Options of `SceneInstance.apply`.
pub const ApplyOptions = struct {
    /// When set, the batch applies only if the instance is still at this revision. Otherwise the call fails
    /// with `error.StaleRevision` and changes nothing.
    expected_revision: ?u64 = null,
};

/// A lowered composition: the canonical definition it realizes, the entity of each node, and the revision.
/// Owns the definition copy and the entity list. `deinit` releases bookkeeping only. Use `despawn` to remove
/// the entities from the World.
pub const SceneInstance = struct {
    /// Allocator that owns `definition` and `entities`.
    allocator: std.mem.Allocator,
    /// Canonical copy of the composition as it is live now. Patches are validated against it.
    definition: Definition,
    /// Entity of each node, parallel to `definition.nodes`. Node identity is the `NodeId`, never the handle.
    entities: []EntityHandle,
    /// Number of successful `apply` calls. A failed apply leaves it unchanged.
    revision: u64 = 0,
    despawned: bool = false,

    /// Returns the entity of node `id`, or null for an unknown id or after `despawn`.
    pub fn find(self: *const SceneInstance, id: definition.NodeId) ?EntityHandle {
        if (self.despawned) return null;
        const index = nodeIndex(self.definition.nodes, id) orelse return null;
        return self.entities[index];
    }

    /// Number of nodes this instance was lowered from.
    pub fn len(self: *const SceneInstance) usize {
        return self.entities.len;
    }

    /// Applies `patches` to the live instance as one batch and returns the `Undo` that reverts it.
    ///
    /// The batch is validated against the instance's definition before the World changes: an unknown or
    /// stale `NodeId`, a missing component or field, a cycle or an invalid component value rejects the whole
    /// batch with no change. Nodes are addressed by `NodeId`; kept nodes keep their entities. The asset dependencies
    /// of the patched definition are recomputed from its values before the World changes (see `patch.variant`). On
    /// success the revision increases by one. On error the World, the entities and the revision are unchanged.
    ///
    /// Errors: every error of `patch_mod.Patch` operations (including `InvalidComponentValue` for a value the
    /// schema rejects), `UnnamedAssetDependency`, and of `definition.Error`, `StaleRevision`, `InstanceDespawned`,
    /// the template and managed
    /// component errors of `load` (`UnresolvedTemplate`, `MissingAssetScope`, `UnknownAsset`, ...), World and
    /// relationship errors, and `OutOfMemory`.
    pub fn apply(self: *SceneInstance, ctx: LoadContext, options: ApplyOptions, patches: []const patch_mod.Patch) !patch_mod.Undo {
        if (self.despawned) return error.InstanceDespawned;
        if (options.expected_revision) |expected| {
            if (expected != self.revision) return error.StaleRevision;
        }
        var applied = try patch_mod.applyWithUndo(self.allocator, &self.definition, ctx.catalog, patches);
        errdefer applied.definition.deinit();
        errdefer applied.undo.deinit();

        const entities = try reconcile(self.allocator, ctx, self.live(), &applied.definition);

        // Commit. Nothing below can fail.
        self.definition.deinit();
        self.allocator.free(self.entities);
        self.definition = applied.definition;
        self.entities = entities;
        self.revision += 1;
        return applied.undo;
    }

    /// Despawns every node of the instance with its subtree, releasing their template leases through the asset
    /// scope. Every node is attempted, then the first error is returned. Afterwards `find` returns null and the
    /// instance accepts no patches. Calling it again does nothing.
    pub fn despawn(self: *SceneInstance, world: *engine.World) !void {
        if (self.despawned) return;
        var failure: ?anyerror = null;
        for (self.entities) |entity| {
            graph.despawnNode(world, entity, .cascade) catch |err| {
                if (failure == null) failure = err;
            };
        }
        self.despawned = true;
        if (failure) |err| return err;
    }

    /// Releases the definition copy and the entity list. Does not despawn the entities.
    pub fn deinit(self: *SceneInstance) void {
        self.definition.deinit();
        self.allocator.free(self.entities);
        self.* = undefined;
    }

    fn live(self: *const SceneInstance) Live {
        return .{ .nodes = self.definition.nodes, .relations = self.definition.relations, .entities = self.entities };
    }
};

/// Lowers `source` into the World: validates it against the catalog, instances its templates through the asset
/// scope, spawns its nodes and connects its relations. The returned instance owns the entities' bookkeeping.
///
/// Errors: `InvalidComponentValue`, `UnknownComponentType`, `UnknownRelationType`, every structural error of
/// `definition.Error`, `UnknownTemplate`, `UnresolvedTemplate` (a template node but no asset scope),
/// `MissingAssetScope` (a managed component but no asset scope, or a scope whose observer is not attached),
/// `DuplicateComponent` (a node declares the component its template writes), the asset errors of a template
/// or a managed component (`MissingAssetBinding`, `UnknownAsset`, `UriTooLong`, `AssetTypeMismatch`, loader
/// errors, `UndeclaredAssetField`), World and relationship errors, and `OutOfMemory`. On any error every entity,
/// lease and edge the call created is released, and the World's entity count is restored.
pub fn load(allocator: std.mem.Allocator, ctx: LoadContext, source: *const Definition) !SceneInstance {
    var canonical = try patch_mod.variant(allocator, source, .{ .catalog = ctx.catalog });
    errdefer canonical.deinit();
    const entities = try reconcile(allocator, ctx, .{ .nodes = &.{}, .relations = &.{}, .entities = &.{} }, &canonical);
    return .{ .allocator = allocator, .definition = canonical, .entities = entities };
}

/// Lowers `source` into `world`, connecting relation kinds through `relations`. Same as `load` without an
/// asset scope, so a definition with a template node fails with `error.UnresolvedTemplate` and a definition with
/// a managed component fails with `error.MissingAssetScope`. The registry must be attached to the same World and
/// must outlive the returned instance.
pub fn instantiate(
    allocator: std.mem.Allocator,
    world: *engine.World,
    relations: *engine.relationships.Registry,
    catalog: *const binding.Catalog,
    source: *const Definition,
) !SceneInstance {
    return load(allocator, .{ .world = world, .relations = relations, .catalog = catalog }, source);
}

/// The live state a reconcile starts from: the nodes and relations of the definition that the World realizes,
/// and the entity of each node (parallel to `nodes`).
const Live = struct {
    nodes: []const Node,
    relations: []const Relation,
    entities: []const EntityHandle,
};

/// One component value that the World must hold on a node of the target definition.
const Write = struct {
    /// Index of the node in the target definition.
    node: usize,
    bound: *const binding.ComponentBinding,
    bytes: []u8,
    /// Previous bytes of a component the kept node already had. Null for a new component.
    previous: ?[]u8,
    /// True when the node is created by this reconcile, so its despawn undoes the write.
    fresh: bool,
    type_id: ComponentTypeId = 0,
};

/// One component that a kept node loses.
const Removal = struct {
    entity: EntityHandle,
    bound: *const binding.ComponentBinding,
    type_id: ComponentTypeId = 0,
};

/// One relation edge of the target definition to connect. Endpoints are indexes into the target nodes.
const Connect = struct {
    bound: *const binding.RelationBinding,
    source: usize,
    target: usize,
};

/// One relation edge between two surviving entities to disconnect.
const Disconnect = struct {
    bound: *const binding.RelationBinding,
    source: EntityHandle,
    target: EntityHandle,
};

/// The decisions of one reconcile, made before the World changes. All slices live in the reconcile's arena.
const Plan = struct {
    /// Node index in the target definition by id.
    index: std.StringHashMapUnmanaged(usize),
    /// For each target node, the live node it keeps, or null when the node is created.
    live_of: []?usize,
    /// Live nodes that the target does not keep. They are despawned with their subtrees in the removal step.
    dropped: []usize,
    writes: []Write,
    removals: []Removal,
    disconnects: []Disconnect,
    connects: []Connect,
};

/// Journal entry of a reversible change made by the create step.
const Edge = struct {
    bound: *const binding.RelationBinding,
    source: EntityHandle,
    target: EntityHandle,
};

const Step = union(enum) {
    spawned: EntityHandle,
    restored: struct { entity: EntityHandle, type_id: ComponentTypeId, bytes: []const u8 },
    added: struct { entity: EntityHandle, type_id: ComponentTypeId },
    /// A managed component of a kept node was replaced. `bytes` is the previous value in pending form (URIs only).
    managed_restored: struct { entity: EntityHandle, bound: *const binding.ComponentBinding, bytes: []const u8 },
    /// A managed component was added to a kept node. Rollback removes it through the scope.
    managed_added: struct { entity: EntityHandle, bound: *const binding.ComponentBinding },
    connected: Edge,
    disconnected: Edge,
};

/// One managed write of the create step after its leases were bound: the write, and the leases it acquired
/// (not the ones it reused from the component it replaces). Until the write commits, these are owned by the reconcile.
const BoundWrite = struct {
    write: *const Write,
    tokens: []assets.LeaseToken,
};

/// Moves the World from `live` to `next` and returns the entity of each node of `next`, owned by `allocator`.
/// On error the create step is rolled back, the removal step has not run, and `live` is unchanged.
fn reconcile(allocator: std.mem.Allocator, ctx: LoadContext, live: Live, next: *const Definition) ![]EntityHandle {
    try validate.checkDefinition(allocator, next.structure(), ctx.catalog, null);
    try ctx.world.checkMutable();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    const plan = try buildPlan(scratch, ctx, live, next);

    // Kinds are registered before anything is spawned. Registration is idempotent and survives a failure.
    for (plan.writes) |*write| write.type_id = try write.bound.register(ctx.world);
    for (plan.removals) |*removal| removal.type_id = try removal.bound.register(ctx.world);
    for (plan.connects) |edge| try edge.bound.register(ctx.relations, ctx.world);
    for (plan.disconnects) |edge| try edge.bound.register(ctx.relations, ctx.world);

    const entities = try allocator.alloc(EntityHandle, next.nodes.len);
    errdefer allocator.free(entities);
    for (entities, plan.live_of) |*slot, maybe_live| {
        slot.* = if (maybe_live) |j| live.entities[j] else EntityHandle.invalid;
    }

    // Every spawn, link, write and edge change journals at most one step, and links at most one per new node.
    const steps = try scratch.alloc(Step, 2 * next.nodes.len + plan.writes.len + plan.disconnects.len + plan.connects.len);
    var count: usize = 0;
    create(ctx, scratch, next, plan, entities, steps, &count) catch |err| {
        rollback(ctx, scratch, steps[0..count]);
        return err;
    };
    try removeDropped(ctx, live, plan);
    return entities;
}

/// Decides every change of a reconcile without touching the World. Allocates only in `scratch`. Errors:
/// `UnknownTemplate`, `UnresolvedTemplate`, `DuplicateComponent` for template nodes, `UnknownComponentType`,
/// `UnknownRelationType`, `InvalidComponentValue`, `OutOfMemory`.
fn buildPlan(scratch: std.mem.Allocator, ctx: LoadContext, live: Live, next: *const Definition) !Plan {
    const live_index = try indexNodes(scratch, live.nodes);
    const next_index = try indexNodes(scratch, next.nodes);

    // A target node keeps a live node with the same id when its parent and template are unchanged. A
    // changed node is replaced: the live one is dropped and a new entity is created.
    const live_of = try scratch.alloc(?usize, next.nodes.len);
    for (next.nodes, live_of) |node, *slot| {
        slot.* = null;
        const j = live_index.get(node.id) orelse continue;
        if (sameHierarchySlot(live.nodes[j], node)) slot.* = j;
    }
    // A kept node needs a kept parent, otherwise its entity would be despawned with the old parent.
    var changed = true;
    while (changed) {
        changed = false;
        for (next.nodes, live_of) |node, *slot| {
            if (slot.* == null) continue;
            const parent = node.parent orelse continue;
            if (live_of[next_index.get(parent).?] == null) {
                slot.* = null;
                changed = true;
            }
        }
    }

    var used = try scratch.alloc(bool, live.nodes.len);
    @memset(used, false);
    for (live_of) |maybe_live| {
        if (maybe_live) |j| used[j] = true;
    }
    var dropped: std.ArrayList(usize) = .empty;
    for (used, 0..) |is_used, j| {
        if (!is_used) try dropped.append(scratch, j);
    }

    for (next.nodes, 0..) |node, i| {
        if (live_of[i] != null) continue;
        const use = node.template orelse continue;
        if (ctx.asset_scope == null) return error.UnresolvedTemplate;
        const template = ctx.catalog.template(use.uri) orelse return error.UnknownTemplate;
        if (findComponent(node.components, template.component) != null) return error.DuplicateComponent;
    }

    var writes: std.ArrayList(Write) = .empty;
    var removals: std.ArrayList(Removal) = .empty;
    for (next.nodes, 0..) |node, i| {
        if (live_of[i]) |j| {
            const old = live.nodes[j];
            for (old.components) |old_component| {
                if (findComponent(node.components, old_component.type_ref) != null) continue;
                const bound = ctx.catalog.component(old_component.type_ref) orelse return error.UnknownComponentType;
                try checkManaged(ctx, bound);
                try removals.append(scratch, .{ .entity = live.entities[j], .bound = bound });
            }
            for (node.components) |component| {
                const bound = ctx.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
                const bytes = try encode(scratch, bound, &component.value);
                if (findComponent(old.components, component.type_ref)) |old_component| {
                    const previous = try encode(scratch, bound, &old_component.value);
                    // Same bytes: the World already holds this value, so nothing is written.
                    if (std.mem.eql(u8, bytes, previous)) continue;
                    try checkManaged(ctx, bound);
                    try writes.append(scratch, .{ .node = i, .bound = bound, .bytes = bytes, .previous = previous, .fresh = false });
                } else {
                    try checkManaged(ctx, bound);
                    try writes.append(scratch, .{ .node = i, .bound = bound, .bytes = bytes, .previous = null, .fresh = false });
                }
            }
        } else {
            for (node.components) |component| {
                const bound = ctx.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
                try checkManaged(ctx, bound);
                const bytes = try encode(scratch, bound, &component.value);
                try writes.append(scratch, .{ .node = i, .bound = bound, .bytes = bytes, .previous = null, .fresh = true });
            }
        }
    }

    var connects: std.ArrayList(Connect) = .empty;
    for (next.relations) |relation| {
        const source = next_index.get(relation.source).?;
        const target = next_index.get(relation.target).?;
        if (live_of[source] != null and live_of[target] != null and containsRelation(live.relations, relation)) continue;
        const bound = ctx.catalog.relation(relation.relation) orelse return error.UnknownRelationType;
        try connects.append(scratch, .{ .bound = bound, .source = source, .target = target });
    }

    var disconnects: std.ArrayList(Disconnect) = .empty;
    for (live.relations) |relation| {
        if (containsRelation(next.relations, relation)) continue;
        // An edge with a dropped or replaced endpoint leaves with that entity's despawn.
        const source = next_index.get(relation.source) orelse continue;
        const target = next_index.get(relation.target) orelse continue;
        const source_live = live_of[source] orelse continue;
        const target_live = live_of[target] orelse continue;
        const bound = ctx.catalog.relation(relation.relation) orelse return error.UnknownRelationType;
        try disconnects.append(scratch, .{ .bound = bound, .source = live.entities[source_live], .target = live.entities[target_live] });
    }

    return .{
        .index = next_index,
        .live_of = live_of,
        .dropped = dropped.items,
        .writes = writes.items,
        .removals = removals.items,
        .disconnects = disconnects.items,
        .connects = connects.items,
    };
}

/// Create step: spawns and links new nodes, writes components, disconnects dropped edges, then connects new
/// edges. Every change that could fail after it was made is journaled in `steps` (length `count`).
fn create(ctx: LoadContext, scratch: std.mem.Allocator, next: *const Definition, plan: Plan, entities: []EntityHandle, steps: []Step, count: *usize) !void {
    for (next.nodes, plan.live_of, 0..) |node, maybe_live, i| {
        if (maybe_live != null) continue;
        entities[i] = if (node.template) |use| try instanceTemplate(ctx, use) else try ctx.world.spawn();
        push(steps, count, .{ .spawned = entities[i] });
    }

    for (next.nodes, plan.live_of, 0..) |node, maybe_live, i| {
        if (maybe_live != null) continue;
        const parent_id = node.parent orelse continue;
        const parent = entities[plan.index.get(parent_id).?];
        const had_links = ctx.world.has(parent, graph.HierarchyLinks);
        try graph.reparent(ctx.world, entities[i], parent, .{});
        // Linking may give a kept parent its hierarchy component for the first time.
        if (!had_links and ctx.world.has(parent, graph.HierarchyLinks)) {
            const links = try ctx.world.registerComponent(graph.HierarchyLinks);
            push(steps, count, .{ .added = .{ .entity = parent, .type_id = links } });
        }
    }

    for (plan.writes) |write| {
        if (write.bound.managed != null) continue;
        const entity = entities[write.node];
        try ctx.world.setRaw(entity, write.type_id, write.bytes);
        if (write.fresh) continue;
        if (write.previous) |previous| {
            push(steps, count, .{ .restored = .{ .entity = entity, .type_id = write.type_id, .bytes = previous } });
        } else {
            push(steps, count, .{ .added = .{ .entity = entity, .type_id = write.type_id } });
        }
    }
    try writeManaged(ctx, scratch, plan, entities, steps, count);

    for (plan.disconnects) |edge| {
        if (try edge.bound.disconnect(ctx.relations, edge.source, edge.target)) {
            push(steps, count, .{ .disconnected = .{ .bound = edge.bound, .source = edge.source, .target = edge.target } });
        }
    }
    for (plan.connects) |edge| {
        const source = entities[edge.source];
        const target = entities[edge.target];
        if (try edge.bound.connect(ctx.relations, source, target)) {
            push(steps, count, .{ .connected = .{ .bound = edge.bound, .source = source, .target = target } });
        }
    }
}

/// Managed writes of the create step, in two phases. Phase one binds the leases of every managed write, so an
/// unknown or invalid URI fails before any managed component changes, and the leases bound so far are released.
/// Phase two commits each write through the scope, which adopts its leases and releases the leases it replaces.
/// A failed commit releases the leases of the writes it did not commit. Each committed write is journaled, so
/// the caller's rollback restores it. Errors: `MissingAssetScope`, the lease errors of `ManagedOps.bind`, and the
/// errors of `ManagedOps.commit`.
fn writeManaged(ctx: LoadContext, scratch: std.mem.Allocator, plan: Plan, entities: []const EntityHandle, steps: []Step, count: *usize) !void {
    var managed_count: usize = 0;
    for (plan.writes) |write| {
        if (write.bound.managed != null) managed_count += 1;
    }
    if (managed_count == 0) return;
    const scope = try requireScope(ctx);

    const bound = try scratch.alloc(BoundWrite, managed_count);
    var bound_count: usize = 0;
    for (plan.writes) |*write| {
        const ops = write.bound.managed orelse continue;
        const tokens = scratch.alloc(assets.LeaseToken, ops.lease_count) catch |err| {
            releaseBound(scope, bound[0..bound_count]);
            return err;
        };
        const acquired = ops.bind(scope, entities[write.node], write.bytes, tokens) catch |err| {
            releaseBound(scope, bound[0..bound_count]);
            return err;
        };
        bound[bound_count] = .{ .write = write, .tokens = tokens[0..acquired] };
        bound_count += 1;
    }

    for (bound[0..bound_count], 0..) |item, index| {
        const write = item.write;
        const entity = entities[write.node];
        write.bound.managed.?.commit(scope, entity, write.bytes) catch |err| {
            releaseBound(scope, bound[index..bound_count]);
            return err;
        };
        if (write.fresh) continue;
        if (write.previous) |previous| {
            push(steps, count, .{ .managed_restored = .{ .entity = entity, .bound = write.bound, .bytes = previous } });
        } else {
            push(steps, count, .{ .managed_added = .{ .entity = entity, .bound = write.bound } });
        }
    }
}

/// Releases the leases of writes that were bound but not committed. Never fails.
fn releaseBound(scope: *assets.EntityAssetBindings, pending: []const BoundWrite) void {
    for (pending) |item| _ = assets.bindings.releaseTokens(scope.service, scope.leases, item.tokens);
}

/// Returns the asset scope that owns the leases of managed components. Errors: `MissingAssetScope` when the
/// context has none, or when its despawn observer is not attached, because despawning would then leak the leases.
fn requireScope(ctx: LoadContext) !*assets.EntityAssetBindings {
    const scope = ctx.asset_scope orelse return error.MissingAssetScope;
    if (scope.observer == null) return error.MissingAssetScope;
    return scope;
}

/// Fails with `MissingAssetScope` when `bound` is a managed component and no scope is usable. Called before any
/// World change, so a rejected change leaves the World as it was.
fn checkManaged(ctx: LoadContext, bound: *const binding.ComponentBinding) !void {
    if (bound.managed != null) _ = try requireScope(ctx);
}

/// Removal step: drops the components of kept nodes that the target lacks, then despawns the dropped nodes
/// with their subtrees. A managed component is removed through the scope, which releases its leases. Runs after
/// the create step succeeded and is not rolled back.
fn removeDropped(ctx: LoadContext, live: Live, plan: Plan) !void {
    for (plan.removals) |removal| {
        if (removal.bound.managed) |ops| {
            _ = try ops.remove(try requireScope(ctx), removal.entity);
        } else {
            _ = try ctx.world.removeRaw(removal.entity, removal.type_id);
        }
    }
    for (plan.dropped) |j| {
        try graph.despawnNode(ctx.world, live.entities[j], .cascade);
    }
}

/// Undoes the journaled steps of a failed create step, newest first. Failures here are ignored: each
/// operation is the inverse of one that just succeeded, except a managed restore, which re-acquires the
/// previous URIs through the asset provider and is best effort.
fn rollback(ctx: LoadContext, scratch: std.mem.Allocator, steps: []const Step) void {
    var index = steps.len;
    while (index > 0) {
        index -= 1;
        switch (steps[index]) {
            .spawned => |entity| graph.despawnNode(ctx.world, entity, .cascade) catch {},
            .restored => |restore| ctx.world.setRaw(restore.entity, restore.type_id, restore.bytes) catch {},
            .added => |added| _ = ctx.world.removeRaw(added.entity, added.type_id) catch false,
            .managed_restored => |restore| restoreManaged(ctx, scratch, restore.bound, restore.entity, restore.bytes),
            .managed_added => |added| removeManaged(ctx, added.bound, added.entity),
            .connected => |edge| _ = edge.bound.disconnect(ctx.relations, edge.source, edge.target) catch false,
            .disconnected => |edge| _ = edge.bound.connect(ctx.relations, edge.source, edge.target) catch false,
        }
    }
}

/// Rollback of a managed component that the create step replaced: binds the previous value again and commits it.
/// Best effort. It fails only when the asset provider can no longer resolve the previous URIs, or when the World
/// fails, and then the component is left as the failed change left it.
fn restoreManaged(ctx: LoadContext, scratch: std.mem.Allocator, bound: *const binding.ComponentBinding, entity: EntityHandle, previous: []const u8) void {
    const ops = bound.managed orelse return;
    const scope = requireScope(ctx) catch return;
    const bytes = scratch.dupe(u8, previous) catch return;
    const tokens = scratch.alloc(assets.LeaseToken, ops.lease_count) catch return;
    const acquired = ops.bind(scope, entity, bytes, tokens) catch return;
    ops.commit(scope, entity, bytes) catch {
        _ = assets.bindings.releaseTokens(scope.service, scope.leases, tokens[0..acquired]);
    };
}

/// Rollback of a managed component that the create step added: removes it through the scope. Best effort.
fn removeManaged(ctx: LoadContext, bound: *const binding.ComponentBinding, entity: EntityHandle) void {
    const ops = bound.managed orelse return;
    const scope = requireScope(ctx) catch return;
    _ = ops.remove(scope, entity) catch false;
}

/// Instances the template of `use` as one entity, binding its slots from the catalog and asset scope.
/// Errors: `UnknownTemplate`, `UnresolvedTemplate`, and the errors of `AssetTemplate.instantiate`.
fn instanceTemplate(ctx: LoadContext, use: TemplateUse) !EntityHandle {
    const template = ctx.catalog.template(use.uri) orelse return error.UnknownTemplate;
    const scope = ctx.asset_scope orelse return error.UnresolvedTemplate;
    return template.instantiate(template.context, scope, .{ .entries = use.slots });
}

fn push(steps: []Step, count: *usize, step: Step) void {
    steps[count.*] = step;
    count.* += 1;
}

fn indexNodes(scratch: std.mem.Allocator, nodes: []const Node) !std.StringHashMapUnmanaged(usize) {
    var index: std.StringHashMapUnmanaged(usize) = .empty;
    try index.ensureTotalCapacity(scratch, @intCast(nodes.len));
    for (nodes, 0..) |node, i| index.putAssumeCapacity(node.id, i);
    return index;
}

/// Returns the index of node `id` in `nodes`, which are sorted by id, or null.
fn nodeIndex(nodes: []const Node, id: []const u8) ?usize {
    var low: usize = 0;
    var high: usize = nodes.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, nodes[mid].id, id)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return mid,
        }
    }
    return null;
}

/// Whether two nodes with the same id keep the same entity: same parent id and same template use.
fn sameHierarchySlot(a: Node, b: Node) bool {
    const same_parent = if (a.parent) |pa| (if (b.parent) |pb| std.mem.eql(u8, pa, pb) else false) else b.parent == null;
    return same_parent and sameTemplate(a.template, b.template);
}

fn sameTemplate(a: ?TemplateUse, b: ?TemplateUse) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    if (!std.mem.eql(u8, x.uri, y.uri) or x.slots.len != y.slots.len) return false;
    for (x.slots, y.slots) |p, q| {
        if (!std.mem.eql(u8, p.field, q.field) or !std.mem.eql(u8, p.uri, q.uri)) return false;
    }
    return true;
}

fn findComponent(components: []const Component, kind: TypeRef) ?*const Component {
    for (components) |*component| {
        if (component.type_ref.eql(kind)) return component;
    }
    return null;
}

fn containsRelation(relations: []const Relation, relation: Relation) bool {
    for (relations) |candidate| {
        if (candidate.relation.eql(relation.relation) and
            std.mem.eql(u8, candidate.source, relation.source) and
            std.mem.eql(u8, candidate.target, relation.target))
        {
            return true;
        }
    }
    return false;
}

/// Encodes a reflected value into the native bytes of its binding. Absent fields take their defaults.
fn encode(scratch: std.mem.Allocator, bound: *const binding.ComponentBinding, value: *const engine.ReflectValue) ![]u8 {
    const bytes = try scratch.alloc(u8, bound.size);
    bound.decode(value, bytes) catch return error.InvalidComponentValue;
    return bytes;
}
