//! Lowering of scene compositions into a World, and live patching of a lowered instance (A06.2, A06.5).
//!
//! One path moves the World. `reconcile` takes the live state (the nodes, relations and entities of the
//! definition the World realizes) and a target definition, and makes the World match the target. `load`
//! reconciles from an empty state; `SceneInstance.apply` reconciles from the instance's definition to the
//! patched one; `SceneInstance.reload` reconciles to the live definition with the authored changes planned by
//! `reload.zig`. All three therefore share validation, template instancing, component encoding, leases and rollback.
//! Runtime-owned fields (`binding.RuntimeField`) of a kept component keep the bytes the World holds.
//!
//! Work order inside `reconcile` (A10 reservation design):
//! 1. Plan: validate the target, decide every change, register the component and relation kinds it touches,
//!    snapshot the previous bytes of kept components, and acquire the fresh leases of managed components with
//!    their token lists (`LeasePlan`). Nothing in the World changes in this phase.
//! 2. Reserve: `World.reserveSpawns`, `World.reserveDespawns`, `World.reserveComponentSlots` for every type the
//!    change writes, `Registry.reserveRestore` for every edge it disconnects, and the lease entries of the new
//!    token lists. After this phase the only fallible step left is the create step's connect and template work.
//! 3. Create: spawn the new nodes (instancing their templates), link them, write their components, disconnect
//!    the edges the target drops, then connect the new edges. Every step that changes the World is journaled.
//! 4. Commit: swap the token lists of the lease plans (no allocation), remove the components and despawn the
//!    nodes the target no longer has, then release the leases the swap dropped.
//!
//! A failure in step 3 undoes the journal in reverse order and aborts the lease plans. Undo uses only the memory
//! reserved in step 2: an entity is unlinked from its parent and despawned, a component is written back to its
//! previous bytes, and an edge is restored with `Registry.restoreEdge`. Undo never allocates, so a failure in the
//! allocator cannot leave a partial load behind. If an undo step fails anyway, the call returns
//! `error.RollbackFailed` and the World state is unknown. Steps 4 and the removal part of step 4 run only after every
//! fallible operation of step 3 has succeeded.
//!
//! Limits that remain (named, not hidden):
//! - Registering a component kind or a relation kind creates its empty pool or edge set. That is schema state: it
//!   adds no entity, component value, edge or lease, and it survives a failed call.
//! - A relation may replace an edge at a `.one` end while connecting, including an edge that the scene does not track
//!   (for example one that game code connected). The create step journals every replaced edge after the new one, and
//!   a rollback restores it with `Registry.restoreEdge`. The reservation is the one `Registry.connectReplacing` makes
//!   before its first mutation.
//! - Template instancing (`AssetTemplate.instantiate`) keeps its own rollback. Its allocations are not reserved here.
//! - Resolving an asset that is not loaded yet may load it through its provider, which allocates outside the
//!   reservation. That happens in the plan step, before any change, so a failure there changes nothing.
//! - An edge's index bucket is kept after the edge is disconnected, until its entity despawns. This keeps undo
//!   allocation-free and costs memory only for entities that stay alive.
//! - The removal step runs after the commit. An error there, which cannot happen after the reservation, leaves the
//!   World in an unknown state and is returned as is.

const std = @import("std");
const builtin = @import("builtin");
const engine = @import("engine");
const assets = @import("assets");
const graph = @import("../graph.zig");
const ready = @import("../ready.zig");
const scene = @import("../scene.zig");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const validate = @import("validate.zig");
const patch_mod = @import("patch.zig");
const reload_mod = @import("reload.zig");

const EntityHandle = engine.EntityHandle;
const EntityGuid = engine.EntityGuid;
const ComponentTypeId = engine.ComponentTypeId;
const Definition = definition.Definition;
const Node = definition.Node;
const Relation = definition.Relation;
const Component = definition.Component;
const TypeRef = definition.TypeRef;
const TemplateUse = definition.TemplateUse;

/// Test seam for the rollback contract. In test builds, `fail_step` names a journal index: when the rollback reaches
/// that index it fails with `error.InjectedRollbackFault`, and the load returns `error.RollbackFailed`. Outside test
/// builds the struct is empty and the seam does not exist.
pub const test_rollback_seam = if (builtin.is_test) struct {
    /// Journal index whose undo fails. Null disables the seam.
    pub var fail_step: ?usize = null;
} else struct {};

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

/// A canonical scene waiting to be committed into its borrowed world context.
///
/// Created by `loadAndPrepare`. Preparation validates and owns a canonical definition but does not spawn entities,
/// connect relations, resolve template assets or acquire leases. `ctx` is borrowed and must remain valid until the
/// prepared scene is committed or deinitialized. A failed `commitPrepared` leaves this value intact for retry.
pub const PreparedScene = struct {
    allocator: std.mem.Allocator,
    ctx: LoadContext,
    definition: Definition,

    /// Releases the canonical definition without changing the World.
    pub fn deinit(self: *PreparedScene) void {
        self.definition.deinit();
        self.* = undefined;
    }
};

/// A lowered composition: the canonical definition it realizes, the entity of each node, and the revision.
/// Owns the definition copy and the entity list. `deinit` releases bookkeeping only. Use `despawn` to remove
/// the entities from the World.
pub const SceneInstance = struct {
    /// Allocator that owns `definition` and `entities`.
    allocator: std.mem.Allocator,
    /// Canonical copy of the composition as it is live now: the authored baseline plus local patches. Patches are
    /// validated against it.
    definition: Definition,
    /// Canonical copy of the last authored definition this instance was loaded or reloaded from. A local `apply`
    /// does not change it, so a field whose live value differs from its authored value is a local override.
    authored: Definition,
    /// Entity of each node, parallel to `definition.nodes`. Node identity is the `NodeId`, never the handle.
    entities: []EntityHandle,
    /// Persistent `EntityGuid` of each node, parallel to `definition.nodes`, captured when the entity was placed.
    guids: []EntityGuid,
    /// Number of successful `apply` and `reload` calls. A failed call leaves it unchanged.
    revision: u64 = 0,
    despawned: bool = false,

    /// Returns the entity of node `id`, or null for an unknown id or after `despawn`.
    pub fn find(self: *const SceneInstance, id: definition.NodeId) ?EntityHandle {
        if (self.despawned) return null;
        const index = nodeIndex(self.definition.nodes, id) orelse return null;
        return self.entities[index];
    }

    /// Returns the persistent `EntityGuid` of node `id` (stable across saves and loads, unlike the handle), or null
    /// for an unknown id or after `despawn`.
    pub fn findGuid(self: *const SceneInstance, id: definition.NodeId) ?EntityGuid {
        if (self.despawned) return null;
        const index = nodeIndex(self.definition.nodes, id) orelse return null;
        return self.guids[index];
    }

    /// Reports each node's entity that is not `ready.Ready` yet, children before parents. Call it after `load`, and after
    /// `apply` or `reload` to report the nodes they added. See `ready.announce` for the order and the errors.
    pub fn announceReady(self: *const SceneInstance, world: *engine.World, observers: ?*engine.observers.ObserverRegistry, runtime: engine.observers.ObserverRuntimeContext) !usize {
        if (self.despawned) return 0;
        return ready.announce(self.allocator, world, self.entities, observers, runtime);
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
    /// success the revision increases by one. On error the World, the entities and the revision are unchanged, unless
    /// the error is `RollbackFailed`, in which case the World state is unknown.
    ///
    /// Errors: every error of `patch_mod.Patch` operations (including `InvalidComponentValue` for a value the
    /// schema rejects), `UnnamedAssetDependency`, and of `definition.Error`, `StaleRevision`, `InstanceDespawned`,
    /// the template and managed component errors of `load` (`UnresolvedTemplate`, `MissingAssetScope`,
    /// `UnknownAsset`, `ManagedTemplateComponent`, ...), World and relationship errors, `RollbackFailed`, and
    /// `OutOfMemory`.
    pub fn apply(self: *SceneInstance, ctx: LoadContext, options: ApplyOptions, patches: []const patch_mod.Patch) !patch_mod.Undo {
        if (self.despawned) return error.InstanceDespawned;
        if (options.expected_revision) |expected| {
            if (expected != self.revision) return error.StaleRevision;
        }
        var applied = try patch_mod.applyWithUndo(self.allocator, &self.definition, ctx.catalog, patches);
        errdefer applied.definition.deinit();
        errdefer applied.undo.deinit();

        const placed = try reconcile(self.allocator, ctx, self.live(), &applied.definition);

        // Commit. Nothing below can fail.
        self.definition.deinit();
        self.allocator.free(self.entities);
        self.allocator.free(self.guids);
        self.definition = applied.definition;
        self.entities = placed.entities;
        self.guids = placed.guids;
        self.revision += 1;
        return applied.undo;
    }

    /// Moves the instance to `next`, the new authored definition of the same scene, and keeps every local change
    /// that the author did not also change. The diff matches nodes by `NodeId`, components by kind and fields by
    /// name. Rules (see `reload.zig` for the full list):
    /// - an authored field that changed and has no local override is updated;
    /// - a field with a local override keeps its live value, and the change is reported as a conflict;
    /// - runtime-owned fields (`transient`, `serialize = false`) are never written from the definition;
    /// - an added node is spawned and attached under its parent; a removed node is despawned when neither it nor its
    ///   live subtree has a local override, and kept and reported otherwise (see `Options.removed_nodes`);
    /// - a node that changed its parent or template is rejected, because moving it would lose its state.
    ///
    /// The whole change is validated and reconciled before the World changes, so a failed reload leaves the instance,
    /// its entities and the World unchanged. The revision increases by one on success. Diagnoses are appended to
    /// `report` when it is not null; a failed call may already have appended some. The reload takes no asset handle:
    /// asset leases follow the same rollback as `apply`.
    ///
    /// Errors: `InstanceDespawned`, `UnsupportedStructuralChange`, every structural and value error of `variant`
    /// (for `next`), `UnknownComponentType`, `UnknownRelationType`, the errors of `apply` (for the planned patches),
    /// the lowering errors of `load` (World, relationship, template and managed component errors), `RollbackFailed`
    /// (the World state is then unknown), and `OutOfMemory`.
    pub fn reload(self: *SceneInstance, ctx: LoadContext, next: *const Definition, options: reload_mod.Options, report: ?*reload_mod.Report) !void {
        if (self.despawned) return error.InstanceDespawned;
        var authored = try patch_mod.variant(self.allocator, next, .{ .catalog = ctx.catalog });
        errdefer authored.deinit();

        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const patches = try reload_mod.plan(scratch.allocator(), ctx.catalog, &self.definition, &self.authored, &authored, options, report);

        var applied = try patch_mod.applyWithUndo(self.allocator, &self.definition, ctx.catalog, patches);
        applied.undo.deinit();
        errdefer applied.definition.deinit();
        const placed = try reconcile(self.allocator, ctx, self.live(), &applied.definition);

        // Commit. Nothing below can fail.
        self.definition.deinit();
        self.authored.deinit();
        self.allocator.free(self.entities);
        self.allocator.free(self.guids);
        self.definition = applied.definition;
        self.authored = authored;
        self.entities = placed.entities;
        self.guids = placed.guids;
        self.revision += 1;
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

    /// Releases the definition copies, the entity list and the GUID list. Does not despawn the entities.
    pub fn deinit(self: *SceneInstance) void {
        self.definition.deinit();
        self.authored.deinit();
        self.allocator.free(self.entities);
        self.allocator.free(self.guids);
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
/// `ManagedTemplateComponent` (a template node that also declares a managed component), `DuplicateComponent`
/// (a node declares the component its template writes), the asset errors of a template or a managed component
/// (`MissingAssetBinding`, `UnknownAsset`, `UriTooLong`, `AssetTypeMismatch`, loader errors, `UndeclaredAssetField`),
/// World and relationship errors, `RollbackFailed` (the World state is unknown), and `OutOfMemory`. On any other error
/// every entity, lease and edge the call created is released, and the World's entity count is restored.
pub fn load(allocator: std.mem.Allocator, ctx: LoadContext, source: *const Definition) !SceneInstance {
    const canonical = try patch_mod.variant(allocator, source, .{ .catalog = ctx.catalog });
    return loadCanonical(allocator, ctx, canonical);
}

/// Validates and canonicalizes `source` without changing the World. Template/asset resolution and lease acquisition
/// remain commit-time operations. The returned value owns its definition and borrows every pointer in `ctx` until
/// it is committed or deinitialized. Errors: `patch.variant` validation errors and `OutOfMemory`.
pub fn loadAndPrepare(allocator: std.mem.Allocator, ctx: LoadContext, source: *const Definition) !PreparedScene {
    const canonical = try patch_mod.variant(allocator, source, .{ .catalog = ctx.catalog });
    return .{ .allocator = allocator, .ctx = ctx, .definition = canonical };
}

/// Lowers a prepared scene using the same transactional path as `load`. On success, consumes `prepared` and
/// returns the live instance. If loading fails, the World is rolled back and `prepared` remains valid for retry.
/// Asset and template resolution errors can occur here because preparation intentionally has no World mutation or
/// lease acquisition. Errors: every error of `load`.
pub fn commitPrepared(prepared: *PreparedScene) !SceneInstance {
    const canonical = try patch_mod.variant(prepared.allocator, &prepared.definition, .{ .catalog = prepared.ctx.catalog });
    var instance = try loadCanonical(prepared.allocator, prepared.ctx, canonical);
    errdefer instance.deinit();
    prepared.deinit();
    return instance;
}

fn loadCanonical(allocator: std.mem.Allocator, ctx: LoadContext, canonical: Definition) !SceneInstance {
    var owned_canonical = canonical;
    errdefer owned_canonical.deinit();
    var authored = try patch_mod.variant(allocator, &owned_canonical, .{ .catalog = ctx.catalog });
    errdefer authored.deinit();
    const placed = try reconcile(allocator, ctx, .{ .nodes = &.{}, .relations = &.{}, .entities = &.{} }, &owned_canonical);
    return .{
        .allocator = allocator,
        .definition = owned_canonical,
        .authored = authored,
        .entities = placed.entities,
        .guids = placed.guids,
    };
}

/// Removes the entities and relation edges owned by `instance`. Calling it again is safe. The caller still owns
/// the instance bookkeeping and must call `SceneInstance.deinit` afterwards.
pub fn despawnInstance(instance: *SceneInstance, world: *engine.World) !void {
    return instance.despawn(world);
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
    /// Native bytes to store. For a managed component the leases are bound in place by the plan step.
    bytes: []u8,
    /// Bytes the World held before the write, copied in the plan step. Null for a new component.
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
    /// A parent link of `child` changed from `previous` (null for a root) to `parent`. Rollback removes the new edge
    /// and restores the previous one, so the scene hierarchy is journaled like the other relation edges.
    parent_link: struct { child: EntityHandle, parent: EntityHandle, previous: ?EntityHandle },
    connected: Edge,
    disconnected: Edge,
};

/// The lease plans of one reconcile: one per target node whose managed components change. Plans are built in
/// the plan step and committed or aborted as a group.
const Batch = struct {
    /// Scope that owns the leases. Null when the reconcile changes no managed component.
    scope: ?*assets.EntityAssetBindings,
    plans: []LeasePlan,
    /// Target node index of each plan, parallel to `plans`.
    nodes: []usize,
    count: usize = 0,

    /// Aborts every plan. Idempotent, and a no-op for committed plans.
    fn abortAll(self: *Batch) void {
        for (self.plans[0..self.count]) |*plan| plan.abort();
    }

    /// Installs every plan's token list. Requires every plan to have settled.
    fn commitAll(self: *Batch, entities: []const EntityHandle) void {
        for (self.plans[0..self.count], self.nodes[0..self.count]) |*plan, node| {
            plan.bindEntity(entities[node]);
            plan.commit();
        }
    }

    /// Releases the leases each committed plan dropped. Never fails.
    fn finishAll(self: *Batch) void {
        for (self.plans[0..self.count]) |*plan| plan.finish();
    }
};

/// The entity and persistent GUID of each node of a reconciled definition, parallel to its `nodes`. Both slices are
/// owned by the caller's allocator.
const Placed = struct {
    entities: []EntityHandle,
    guids: []EntityGuid,
};

/// Moves the World from `live` to `next` and returns the entity and GUID of each node of `next`, owned by `allocator`.
/// On error every change of the create step is undone, every lease plan is aborted, and `live` is unchanged.
fn reconcile(allocator: std.mem.Allocator, ctx: LoadContext, live: Live, next: *const Definition) !Placed {
    try validate.checkDefinition(allocator, next.structure(), ctx.catalog, null);
    try ctx.world.checkMutable();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const scratch = arena.allocator();

    // Plan: decisions only. Allocations of this phase are scratch or lease storage that an abort releases.
    const plan = try buildPlan(scratch, ctx, live, next);
    try graph.registerHierarchy(ctx.world);
    try registerKinds(ctx, plan);

    const entities = try allocator.alloc(EntityHandle, next.nodes.len);
    errdefer allocator.free(entities);
    const guids = try allocator.alloc(EntityGuid, next.nodes.len);
    errdefer allocator.free(guids);
    for (entities, plan.live_of) |*slot, maybe_live| {
        slot.* = if (maybe_live) |j| live.entities[j] else EntityHandle.invalid;
    }
    for (plan.writes) |*write| {
        if (write.fresh or write.previous == null) continue;
        write.previous = try scratch.dupe(u8, ctx.world.getRawConst(entities[write.node], write.type_id) orelse return error.InvalidEntity);
    }
    const doomed = try collectDoomed(scratch, ctx.world, live, plan.dropped);

    try checkRemovalsAllowed(ctx, plan, doomed);

    const affected = countAffected(plan, entities, next.nodes.len);
    const scope: ?*assets.EntityAssetBindings = if (affected > 0) try requireScope(ctx) else null;
    var batch: Batch = .{
        .scope = scope,
        .plans = try scratch.alloc(LeasePlan, affected),
        .nodes = try scratch.alloc(usize, affected),
    };
    errdefer batch.abortAll();
    try planLeases(scratch, ctx, next, plan, entities, &batch);

    // Reserve: every allocation the rollback and the commit can need, before the first World change.
    // A connect journals at most three steps: the new edge and the two edges a `.one` replacement removes.
    const steps = try scratch.alloc(Step, 2 * next.nodes.len + plan.writes.len + plan.disconnects.len + 3 * plan.connects.len);
    try reserveWorld(ctx, scratch, next, plan, doomed.len, steps.len, &batch);

    var count: usize = 0;
    create(ctx, next, plan, entities, steps, &count) catch |err| {
        rollback(ctx, steps[0..count]) catch {
            batch.abortAll();
            return error.RollbackFailed;
        };
        return err;
    };

    // Commit: nothing here can fail after the reservation. Every entity of a successful create step is alive.
    for (entities, guids) |entity, *slot| slot.* = ctx.world.getGuid(entity) orelse unreachable;
    batch.commitAll(entities);
    removeDropped(ctx, live, plan, doomed) catch |err| {
        batch.finishAll();
        return err;
    };
    batch.finishAll();
    return .{ .entities = entities, .guids = guids };
}

/// Refuses, before any change, a reconcile that has to remove relationship edges while removals are frozen.
/// Those removals run after the commit, where a refusal could no longer be rolled back.
fn checkRemovalsAllowed(ctx: LoadContext, plan: Plan, doomed: []const EntityHandle) !void {
    if (!ctx.world.relations.removals_frozen and !ctx.relations.removals_frozen) return;
    if (plan.disconnects.len > 0) return error.RelationRemovalRefused;
    for (doomed) |entity| {
        if (ctx.world.relations.hasEdgesOf(entity) or ctx.relations.hasEdgesOf(entity)) return error.RelationRemovalRefused;
    }
}

/// Decides every change of a reconcile without touching the World. Allocates only in `scratch`. Errors:
/// `UnknownTemplate`, `UnresolvedTemplate`, `DuplicateComponent` and `ManagedTemplateComponent` for template nodes,
/// `UnknownComponentType`, `UnknownRelationType`, `InvalidComponentValue`, `MissingAssetScope`, `OutOfMemory`.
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

    // A template node writes its own component, and its lease tokens cannot be planned before it is instanced.
    // Such a node therefore declares no managed component of its own.
    for (next.nodes, live_of) |node, maybe_live| {
        const use = node.template orelse continue;
        if (maybe_live == null) {
            if (ctx.asset_scope == null) return error.UnresolvedTemplate;
            const template = ctx.catalog.template(use.uri) orelse return error.UnknownTemplate;
            if (findComponent(node.components, template.component) != null) return error.DuplicateComponent;
        }
        for (node.components) |component| {
            const bound = ctx.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            if (bound.managed != null) return error.ManagedTemplateComponent;
        }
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
                    // Runtime-owned fields are compared as the World holds them, on both sides, so a difference in
                    // them alone never writes the component and never resets the runtime value.
                    if (try heldBytes(ctx, bound, live.entities[j])) |held| {
                        binding.keepRuntimeFields(bound, held, bytes);
                        binding.keepRuntimeFields(bound, held, previous);
                    }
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

/// Registers every component and relation kind the reconcile touches. Idempotent. Creates empty pools and edge
/// sets when they are missing; that is schema state and survives a failed reconcile (see the file comment).
fn registerKinds(ctx: LoadContext, plan: Plan) !void {
    for (plan.writes) |*write| write.type_id = try write.bound.register(ctx.world);
    for (plan.removals) |*removal| removal.type_id = try removal.bound.register(ctx.world);
    for (plan.connects) |edge| try edge.bound.register(ctx.relations, ctx.world);
    for (plan.disconnects) |edge| try edge.bound.register(ctx.relations, ctx.world);
}

/// Detaches `entity` from its parent, removing its `ChildOf` edge. An entity without a parent is left alone. The
/// removal allocates nothing: the edge's index buckets stay, and the records of the removal are reserved.
fn detachFromParent(world: *engine.World, entity: EntityHandle) !void {
    if (graph.parentOf(world, entity) == null) return;
    try graph.reparent(world, entity, null, .{});
}

/// A managed token list of one entity, built before any World change and applied in two steps. The plan allocates
/// the new list and the dropped list up front, `commit` only swaps them (the scope's own entry is updated directly,
/// with the same invariants as `EntityAssetBindings`: one list per entity, the revision bumped on every change, the
/// dropped leases released once by `finish`).
const LeasePlan = struct {
    scope: *assets.EntityAssetBindings,
    /// Entity whose list the plan replaces. Invalid for a new entity until `bindEntity`.
    entity: EntityHandle,
    /// Tokens the entity owns after the commit. Allocated with the scope's allocator. Null when none.
    owned: ?[]assets.LeaseToken = null,
    /// Held tokens that the commit drops, released by `finish`. Null when none.
    dropped: ?[]assets.LeaseToken = null,
    /// The list the entity owned before the commit, freed by `finish`. Null when it owned none.
    previous: ?[]assets.LeaseToken = null,
    committed: bool = false,

    /// Allocates room for `owned_count` tokens. The caller fills `owned`, then calls `settle`. Errors: `OutOfMemory`.
    fn begin(scope: *assets.EntityAssetBindings, entity: EntityHandle, owned_count: usize) !LeasePlan {
        var plan: LeasePlan = .{ .scope = scope, .entity = entity };
        if (owned_count == 0) return plan;
        const owned = try scope.allocator.alloc(assets.LeaseToken, owned_count);
        @memset(owned, assets.LeaseToken{});
        plan.owned = owned;
        return plan;
    }

    /// Computes the held tokens that `owned` drops and allocates their list. On error the plan still needs `abort`.
    fn settle(self: *LeasePlan) !void {
        const owned: []const assets.LeaseToken = self.owned orelse &.{};
        const held = heldTokens(self.scope, self.entity);
        var count: usize = 0;
        for (held) |token| {
            if (!containsToken(owned, token)) count += 1;
        }
        if (count == 0) return;
        const dropped = try self.scope.allocator.alloc(assets.LeaseToken, count);
        var index: usize = 0;
        for (held) |token| {
            if (!containsToken(owned, token)) {
                dropped[index] = token;
                index += 1;
            }
        }
        self.dropped = dropped;
    }

    /// Sets the entity of a plan that was begun for a new entity.
    fn bindEntity(self: *LeasePlan, entity: EntityHandle) void {
        std.debug.assert(!self.committed);
        self.entity = entity;
    }

    /// Installs the owned list and keeps the replaced one for `finish`. Allocation-free when the scope's entry capacity
    /// was reserved for a new entity. Requires `settle` to have succeeded.
    fn commit(self: *LeasePlan) void {
        std.debug.assert(!self.committed);
        self.previous = swapOwned(self.scope, self.entity, self.owned);
        self.owned = null;
        self.committed = true;
    }

    /// Releases the dropped leases and frees the replaced list. Never fails. No-op for an uncommitted plan.
    fn finish(self: *LeasePlan) void {
        if (!self.committed) return;
        if (self.dropped) |tokens| {
            _ = assets.bindings.releaseTokens(self.scope.service, self.scope.leases, tokens);
            self.scope.allocator.free(tokens);
            self.dropped = null;
        }
        if (self.previous) |tokens| {
            self.scope.allocator.free(tokens);
            self.previous = null;
        }
    }

    /// Discards an uncommitted plan: releases the owned leases the entity does not hold, and frees the storage.
    /// Never fails. No-op for a committed plan.
    fn abort(self: *LeasePlan) void {
        if (self.committed) return;
        if (self.owned) |tokens| {
            const held = heldTokens(self.scope, self.entity);
            for (tokens) |token| {
                if (!containsToken(held, token)) _ = assets.bindings.releaseTokens(self.scope.service, self.scope.leases, &.{token});
            }
            self.scope.allocator.free(tokens);
            self.owned = null;
        }
        if (self.dropped) |tokens| {
            self.scope.allocator.free(tokens);
            self.dropped = null;
        }
    }
};

/// The tokens the scope owns for `entity`. Valid until the next change of the scope.
fn heldTokens(scope: *const assets.EntityAssetBindings, entity: EntityHandle) []const assets.LeaseToken {
    return scope.entries.get(entity.toU64()) orelse &.{};
}

/// Replaces the token list of `entity` with `owned` (null removes the entry) and returns the list it replaces, which
/// the caller owns. Allocation-free: a new entry needs capacity reserved by `reserveWorld`.
fn swapOwned(scope: *assets.EntityAssetBindings, entity: EntityHandle, owned: ?[]assets.LeaseToken) ?[]assets.LeaseToken {
    const key = entity.toU64();
    scope.revision += 1;
    if (owned) |tokens| {
        if (scope.entries.getPtr(key)) |slot| {
            const previous = slot.*;
            slot.* = tokens;
            return previous;
        }
        scope.entries.putAssumeCapacity(key, tokens);
        return null;
    }
    const removed = scope.entries.fetchRemove(key) orelse return null;
    return removed.value;
}

fn containsToken(tokens: []const assets.LeaseToken, token: assets.LeaseToken) bool {
    for (tokens) |entry| {
        if (std.meta.eql(entry, token)) return true;
    }
    return false;
}

/// Whether target node `i` changes a managed component: it writes one, or its entity loses one.
fn managedChanged(plan: Plan, entities: []const EntityHandle, i: usize) bool {
    for (plan.writes) |write| {
        if (write.node == i and write.bound.managed != null) return true;
    }
    for (plan.removals) |removal| {
        if (removal.bound.managed != null and std.meta.eql(removal.entity, entities[i])) return true;
    }
    return false;
}

/// Number of target nodes whose managed components change.
fn countAffected(plan: Plan, entities: []const EntityHandle, node_count: usize) usize {
    var count: usize = 0;
    for (0..node_count) |i| {
        if (managedChanged(plan, entities, i)) count += 1;
    }
    return count;
}

/// Plan step for managed components. For each affected target node it acquires the fresh leases of the node's
/// managed writes, and collects the tokens of every managed component the node holds after the change. Each token
/// list is planned, which allocates the held tokens the change drops. Errors: the lease errors of `bind`,
/// `OutOfMemory`. On error the caller aborts the batch.
fn planLeases(scratch: std.mem.Allocator, ctx: LoadContext, next: *const Definition, plan: Plan, entities: []const EntityHandle, batch: *Batch) !void {
    const scope = batch.scope orelse return;
    for (next.nodes, 0..) |node, i| {
        if (!managedChanged(plan, entities, i)) continue;
        const entity = entities[i];

        var owned_count: usize = 0;
        for (node.components) |component| {
            const bound = ctx.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            const ops = bound.managed orelse continue;
            const source = try sourceBytes(ctx, plan, i, entity, bound);
            const out = try scratch.alloc(assets.FixedUri, ops.lease_count);
            owned_count += ops.uris(source.bytes, out);
        }

        const index = batch.count;
        batch.plans[index] = try LeasePlan.begin(scope, entity, owned_count);
        batch.nodes[index] = i;
        batch.count += 1;
        const lease_plan = &batch.plans[index];
        const owned: []assets.LeaseToken = lease_plan.owned orelse &.{};

        var filled: usize = 0;
        for (node.components) |component| {
            const bound = ctx.catalog.component(component.type_ref) orelse return error.UnknownComponentType;
            const ops = bound.managed orelse continue;
            const source = try sourceBytes(ctx, plan, i, entity, bound);
            if (source.write) |write| {
                const tokens = try scratch.alloc(assets.LeaseToken, ops.lease_count);
                _ = try ops.bind(scope, entity, write.bytes, tokens);
            }
            filled += ops.tokens(source.bytes, owned[filled..]);
        }
        std.debug.assert(filled == owned.len);
        try lease_plan.settle();
    }
}

/// The bytes the World holds for `bound` on `entity`, or null when the entity has no such component. Registers the
/// component pool first, which is schema state (see the file comment).
fn heldBytes(ctx: LoadContext, bound: *const binding.ComponentBinding, entity: EntityHandle) !?[]const u8 {
    const type_id = try bound.register(ctx.world);
    return ctx.world.getRawConst(entity, type_id);
}

/// The bytes a managed component of a target node takes after the change, and the write that produced them. For a
/// write, `bytes` aliases the write's storage, so a bind that fills the leases in place is visible through it.
const SourceBytes = struct {
    write: ?*Write,
    bytes: []const u8,
};

/// Finds the write of `bound` on target node `i`, or the bytes the World holds for an unchanged component.
fn sourceBytes(ctx: LoadContext, plan: Plan, i: usize, entity: EntityHandle, bound: *const binding.ComponentBinding) !SourceBytes {
    for (plan.writes) |*write| {
        if (write.node == i and write.bound == bound) return .{ .write = write, .bytes = write.bytes };
    }
    const type_id = try bound.register(ctx.world);
    const bytes = ctx.world.getRawConst(entity, type_id) orelse return error.InvalidEntity;
    return .{ .write = null, .bytes = bytes };
}

/// Reserves every World, relation and lease allocation that the create step, the rollback and the commit can need.
/// Errors: `OutOfMemory`, `ComponentSizeOverflow`, and the registration errors of `World` and the relation registry.
fn reserveWorld(
    ctx: LoadContext,
    scratch: std.mem.Allocator,
    next: *const Definition,
    plan: Plan,
    doomed_count: usize,
    journal_capacity: usize,
    batch: *const Batch,
) !void {
    var new_count: usize = 0;
    for (plan.live_of) |maybe_live| {
        if (maybe_live == null) new_count += 1;
    }
    try ctx.world.reserveSpawns(new_count);
    // Rollback despawns the new nodes and the commit despawns the doomed ones. Rollback removes at most one
    // component per journal step, so the journal capacity bounds its removal records in every pool.
    try ctx.world.reserveDespawns(new_count + doomed_count + plan.removals.len + journal_capacity);

    var counts: std.AutoHashMapUnmanaged(ComponentTypeId, usize) = .empty;
    for (plan.writes) |write| try addCount(scratch, &counts, write.type_id, 1);
    const total_slots = ctx.world.generations.items.len + new_count;
    if (total_slots > 0) {
        var iterator = counts.iterator();
        while (iterator.next()) |entry| {
            if (entry.value_ptr.* == 0) continue;
            try ctx.world.reserveComponentSlots(entry.key_ptr.*, entry.value_ptr.*, @intCast(total_slots - 1));
        }
    }

    for (plan.disconnects) |edge| {
        try edge.bound.reserve_restore(ctx.relations, edge.source, edge.target, plan.disconnects.len);
    }

    if (batch.scope) |scope| {
        // A new entity entry comes from a lease plan without a held list, or from a template instance (one each).
        var absent: usize = 0;
        for (batch.plans[0..batch.count]) |lease_plan| {
            if (lease_plan.owned != null and heldTokens(scope, lease_plan.entity).len == 0) absent += 1;
        }
        for (next.nodes, plan.live_of) |node, maybe_live| {
            if (maybe_live == null and node.template != null) absent += 1;
        }
        try scope.entries.ensureUnusedCapacity(scope.allocator, @intCast(absent));
    }
}

/// Adds `amount` to the count of `tid`, allocating in `scratch`.
fn addCount(scratch: std.mem.Allocator, counts: *std.AutoHashMapUnmanaged(ComponentTypeId, usize), tid: ComponentTypeId, amount: usize) !void {
    const entry = try counts.getOrPut(scratch, tid);
    if (!entry.found_existing) entry.value_ptr.* = 0;
    entry.value_ptr.* += amount;
}

/// The entities a removal step despawns: every dropped live node with its subtree, deduplicated, roots first in
/// breadth-first order. Read-only; the list is taken before the World changes.
fn collectDoomed(scratch: std.mem.Allocator, world: *const engine.World, live: Live, dropped: []const usize) ![]EntityHandle {
    var order: std.ArrayList(EntityHandle) = .empty;
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    for (dropped) |j| {
        const root = live.entities[j];
        if (!world.isAlive(root) or seen.contains(root.toU64())) continue;
        const start = order.items.len;
        try seen.put(scratch, root.toU64(), {});
        try order.append(scratch, root);
        var index = start;
        while (index < order.items.len) : (index += 1) {
            var it = graph.children(world, order.items[index]);
            while (it.next()) |child| {
                if (seen.contains(child.toU64())) continue;
                try seen.put(scratch, child.toU64(), {});
                try order.append(scratch, child);
            }
        }
    }
    return order.items;
}

/// Create step: spawns and links new nodes, writes components, disconnects dropped edges, then connects new
/// edges. Every change is journaled in `steps` (length `count`). After the reservation only template instancing and
/// connecting can fail, and a failure leaves the journal complete for `rollback`.
fn create(ctx: LoadContext, next: *const Definition, plan: Plan, entities: []EntityHandle, steps: []Step, count: *usize) !void {
    for (next.nodes, plan.live_of, 0..) |node, maybe_live, i| {
        if (maybe_live != null) continue;
        entities[i] = if (node.template) |use| try instanceTemplate(ctx, use) else try ctx.world.spawn();
        push(steps, count, .{ .spawned = entities[i] });
    }

    for (next.nodes, plan.live_of, 0..) |node, maybe_live, i| {
        if (maybe_live != null) continue;
        const parent_id = node.parent orelse continue;
        const parent = entities[plan.index.get(parent_id).?];
        const previous = try graph.reparentRecorded(ctx.world, entities[i], parent, .{});
        if (previous == null or !std.meta.eql(previous.?, parent)) {
            push(steps, count, .{ .parent_link = .{ .child = entities[i], .parent = parent, .previous = previous } });
        }
    }

    // Managed writes are stored here as plain bytes. Their leases are adopted by the commit of the lease plans, and
    // until then the previous bytes (which carry the previous tokens) restore the World on rollback.
    for (plan.writes) |write| {
        const entity = entities[write.node];
        try ctx.world.setRaw(entity, write.type_id, write.bytes);
        if (write.fresh) continue;
        if (write.previous) |previous| {
            push(steps, count, .{ .restored = .{ .entity = entity, .type_id = write.type_id, .bytes = previous } });
        } else {
            push(steps, count, .{ .added = .{ .entity = entity, .type_id = write.type_id } });
        }
    }

    for (plan.disconnects) |edge| {
        if (try edge.bound.disconnect(ctx.relations, edge.source, edge.target)) {
            push(steps, count, .{ .disconnected = .{ .bound = edge.bound, .source = edge.source, .target = edge.target } });
        }
    }
    for (plan.connects) |edge| {
        const source = entities[edge.source];
        const target = entities[edge.target];
        var replaced: engine.relationships.Replaced = .{};
        if (try edge.bound.connect(ctx.relations, source, target, &replaced)) {
            push(steps, count, .{ .connected = .{ .bound = edge.bound, .source = source, .target = target } });
            // Journal each edge the replacement removed, after the new edge. Rollback is newest first, so the old edge
            // comes back before the new one is removed.
            if (replaced.source_end) |old| push(steps, count, .{ .disconnected = .{ .bound = edge.bound, .source = old.source, .target = old.target } });
            if (replaced.target_end) |old| push(steps, count, .{ .disconnected = .{ .bound = edge.bound, .source = old.source, .target = old.target } });
        }
    }
}

/// Undoes the journaled steps, newest first. Uses only memory reserved by `reserveWorld`: a spawned node is
/// unlinked from its parent and despawned, a component is written back to its previous bytes, and a removed
/// edge is restored. Returns the first failed undo; the caller reports `error.RollbackFailed`, and the World state
/// is then unknown.
fn rollback(ctx: LoadContext, steps: []const Step) !void {
    var index = steps.len;
    while (index > 0) {
        index -= 1;
        if (builtin.is_test) {
            if (test_rollback_seam.fail_step) |fail| {
                if (fail == index) return error.InjectedRollbackFault;
            }
        }
        switch (steps[index]) {
            .spawned => |entity| {
                try detachFromParent(ctx.world, entity);
                _ = try ctx.world.despawn(entity);
            },
            .restored => |restore| try ctx.world.setRaw(restore.entity, restore.type_id, restore.bytes),
            .added => |added| _ = try ctx.world.removeRaw(added.entity, added.type_id),
            .parent_link => |link| {
                _ = try ctx.world.relations.disconnect(graph.ChildOf, link.child, link.parent);
                if (link.previous) |previous| try graph.restoreParent(ctx.world, link.child, previous);
            },
            .connected => |edge| _ = try edge.bound.disconnect(ctx.relations, edge.source, edge.target),
            .disconnected => |edge| _ = try edge.bound.restore(ctx.relations, edge.source, edge.target),
        }
    }
}

/// Removal step, after the commit: drops the components of kept nodes that the target lacks, then despawns the
/// dropped nodes with their subtrees, in the order `collectDoomed` took. Every allocation it needs is reserved.
fn removeDropped(ctx: LoadContext, live: Live, plan: Plan, doomed: []const EntityHandle) !void {
    for (plan.removals) |removal| {
        _ = try ctx.world.removeRaw(removal.entity, removal.type_id);
    }
    for (plan.dropped) |j| {
        const root = live.entities[j];
        if (ctx.world.isAlive(root)) try detachFromParent(ctx.world, root);
    }
    var index = doomed.len;
    while (index > 0) {
        index -= 1;
        _ = try ctx.world.despawn(doomed[index]);
    }
}

/// Instances the template of `use` as one entity, binding its slots from the catalog and asset scope.
/// Errors: `UnknownTemplate`, `UnresolvedTemplate`, and the errors of `AssetTemplate.instantiate`.
fn instanceTemplate(ctx: LoadContext, use: TemplateUse) !EntityHandle {
    const template = ctx.catalog.template(use.uri) orelse return error.UnknownTemplate;
    const scope = ctx.asset_scope orelse return error.UnresolvedTemplate;
    return template.instantiate(template.context, scope, .{ .entries = use.slots });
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
    return same_parent and definition.sameTemplateUse(a.template, b.template);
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
