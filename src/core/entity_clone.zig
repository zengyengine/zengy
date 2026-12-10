//! Generic entity cloning (`core/entity_clone`, milestone A03.3).
//!
//! `World.cloneEntities` copies root entities, optionally with their descendants. It copies the components
//! selected by explicit rules and, when a `relationships.Registry` is supplied, the edges of every relation
//! registered there. Every copied reference is remapped from source handles to clone handles. References to
//! entities outside the clone set follow the `ExternalRefPolicy` chosen by the caller.
//!
//! Components are never copied implicitly. A component without a rule fails the clone with
//! `error.UnclonableComponent` before anything is spawned, so a managed handle cannot be copied by accident.
//! Clones get fresh GUIDs, keep no link to their sources, and inherit the source visibility gate.
//!
//! Visibility gates do not filter the clone. Hidden roots and hidden descendants are cloned, their edges are
//! cloned, and every copy shares its source's gate, so it stays hidden until that gate opens. The hierarchy walk
//! (`childrenOf`) and the edge planner see hidden entities too. Gates only filter ECS queries.
//!
//! Stale references: a stored handle whose target is no longer alive is never copied. It is not a live external
//! target, so it becomes `EntityHandle.invalid` (the no-reference value that `.clear` writes) under `.keep_external`
//! and `.clear`. Under `.error` it fails the clone with `error.StaleExternalReference`. A clone therefore never holds a
//! dangling handle. See `relationships.ExternalRefPolicy`.
//!
//! Atomicity: a successful clone creates every entity, component and edge of the plan; a failed clone creates
//! none of them. Every allocation the component writes need is reserved before the first spawn. Failures after
//! that point despawn the clones, which removes their components and edges. Despawn observers and component
//! hooks may therefore run for clone entities during a rollback.
//!
//! Source entities are only read: no source component, edge, tick or GUID changes.

const std = @import("std");
const world_mod = @import("world.zig");
const relationships = @import("relationships.zig");

const World = world_mod.World;
const EntityHandle = world_mod.EntityHandle;
const ComponentTypeId = world_mod.ComponentTypeId;

/// Old -> new entity map of a clone; see `relationships.EntityRemap`.
pub const EntityRemap = relationships.EntityRemap;
/// Treatment of references whose target lies outside the clone set; see `relationships.ExternalRefPolicy`.
pub const ExternalRefPolicy = relationships.ExternalRefPolicy;

/// Context handed to a custom component clone callback.
pub const CustomCloneContext = struct {
    /// Live bytes of the source component, `elem_size` long. Valid only during the callback; copy what must outlive it.
    source: []const u8,
    /// Destination bytes, zero-filled and `elem_size` long. The callback must write the complete value.
    dest: []u8,
    /// Read-only view of the source world. Used to tell live external targets from stale ones; it cannot be mutated here.
    world: *const World,
    /// Old -> new mapping of the clone, complete when the callback runs.
    remap: *const EntityRemap,
    /// Policy applied to references outside the clone set.
    external_refs: ExternalRefPolicy,

    /// Maps one handle stored in the component through the clone mapping and the external-reference policy, with the
    /// stale rule of `ExternalRefPolicy`. Returns `EntityHandle.invalid` for a live external reference that the policy
    /// clears, and for a stale reference under `.keep_external` or `.clear`. Fails with `error.ExternalReference`
    /// (live target) or `error.StaleExternalReference` (stale target) for policy `.error`. Allocates nothing. The
    /// returned handle is a plain value that the callback writes into `dest`.
    pub fn mapEntity(self: *const CustomCloneContext, handle: EntityHandle) relationships.RemapError!EntityHandle {
        return mapStoredHandle(self.world, self.remap, handle, self.external_refs);
    }
};

/// Custom component clone callback. It runs after the clone entities exist and before anything is written. An error
/// rolls the whole clone back, and the error is returned from `World.cloneEntities`.
pub const CustomCloneFn = *const fn (ctx: *CustomCloneContext) anyerror!void;

/// How one component type is cloned when a cloned entity holds it. Every component present on a cloned entity needs
/// a rule; otherwise the clone fails with `error.UnclonableComponent`.
pub const ComponentClone = union(enum) {
    /// Copies the bytes verbatim, then remaps the `EntityHandle` stored at each byte offset in the slice
    /// (use `@offsetOf`) through the clone mapping and the external-reference policy. A stored handle to an entity that
    /// is no longer alive is never copied (see `ExternalRefPolicy`). Use only for plain data:
    /// every other byte must be value data, with no pointers, slices, allocator-owned memory, or OS/GPU handles.
    copy: []const usize,
    /// The clone does not receive this component.
    skip,
    /// The callback writes the clone's bytes from the source bytes and may remap handles through `CustomCloneContext`.
    custom: CustomCloneFn,
};

/// Clone rule for one component type.
pub const ComponentRule = struct {
    type_id: ComponentTypeId,
    clone: ComponentClone,
};

/// Builds the rule for component `T`, for use in `EntityClonePlan.components`.
pub fn rule(comptime T: type, behavior: ComponentClone) ComponentRule {
    return .{ .type_id = World.comptimeTypeId(T), .clone = behavior };
}

/// Child lookup used by `include_descendants`. `children` appends the direct children of `parent` to `out`; it must
/// not modify the world. Children reached from several parents are cloned once.
pub const Hierarchy = struct {
    /// Opaque state passed back to `children`, for example a pointer to a relationship registry.
    context: ?*const anyopaque,
    /// Optional world identity for hierarchies backed by world-local entity handles.
    world: ?*const World = null,
    /// Appends the direct children of `parent` to `out`, allocating with `allocator`.
    children: *const fn (context: ?*const anyopaque, parent: EntityHandle, allocator: std.mem.Allocator, out: *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void,
};

/// Hierarchy defined by relation `Relation` in `registry`. A child is the source of an edge that ends at its parent,
/// so the children of `parent` are `relatedFrom(Relation, parent)`. Hidden children are returned too: the visibility
/// gate does not filter the hierarchy, so `include_descendants` clones them. Fails with
/// `error.RelationshipNotRegistered` when `Relation` is not registered. The registry must outlive every clone that
/// uses the returned hierarchy.
pub fn childrenOf(comptime Relation: type, registry: *const relationships.Registry) error{RelationshipNotRegistered}!Hierarchy {
    if (!registry.isRegistered(Relation)) return error.RelationshipNotRegistered;
    return .{
        .context = registry,
        .world = registry.boundWorld(),
        .children = struct {
            fn children(context: ?*const anyopaque, parent: EntityHandle, allocator: std.mem.Allocator, out: *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void {
                const reg: *const relationships.Registry = @ptrCast(@alignCast(context.?));
                var it = reg.relatedFrom(Relation, parent);
                while (it.next()) |child| try out.append(allocator, child);
            }
        }.children,
    };
}

/// What `World.cloneEntities` copies and how references are treated.
pub const EntityClonePlan = struct {
    /// Entities to clone. Each must be alive (`error.InvalidEntity` otherwise). Duplicates are cloned once.
    roots: []const EntityHandle,
    /// Also clones the descendants of `roots`, found through `hierarchy`.
    include_descendants: bool = false,
    /// Required when `include_descendants` is true (`error.HierarchyRequired` otherwise).
    hierarchy: ?Hierarchy = null,
    /// Treatment of references whose target is a live entity outside the clone set. A stale reference, whose target is
    /// no longer alive, is never copied under any policy (see `ExternalRefPolicy`). Required, so the caller always chooses it.
    /// `.defer_resolution` is refused with `error.DeferredResolutionUnsupported`: a clone has no loader to hold the pending reference.
    external_refs: ExternalRefPolicy,
    /// Component rules. A cloned entity holding a component without a rule fails the clone.
    components: []const ComponentRule = &.{},
    /// When set, every relation registered here is cloned for the cloned entities. Null clones no relationships.
    /// The registry must belong to the same world as the entities.
    relations: ?*relationships.Registry = null,
};

/// Outcome of a successful clone.
pub const CloneResult = struct {
    /// Maps every source entity to its clone.
    remap: EntityRemap,

    /// Frees the mapping only. The cloned entities stay alive in the world and belong to the caller.
    pub fn deinit(self: *CloneResult, allocator: std.mem.Allocator) void {
        self.remap.deinit(allocator);
    }
};

/// Staged write of one component onto one clone. Only `copy` and `custom` components produce records.
const Record = struct {
    /// Index into the source list of the entity that owns the component.
    source: usize,
    type_id: ComponentTypeId,
    clone: ComponentClone,
    /// Byte range of this record in the staging buffer.
    offset: usize,
    size: usize,
};

/// Implements `World.cloneEntities`. See the file comment for the contract.
pub fn clone(world: *World, allocator: std.mem.Allocator, plan: EntityClonePlan) !CloneResult {
    try world.checkMutable();
    if (plan.relations) |registry| {
        if (!registry.belongsTo(world)) return error.RelationshipWorldMismatch;
    }
    if (plan.include_descendants) {
        if (plan.hierarchy) |hierarchy| {
            if (hierarchy.world) |hierarchy_world| {
                if (hierarchy_world != world) return error.HierarchyWorldMismatch;
            }
        }
    }
    // Refused before any allocation or spawn: only a load owns a pending list for deferred references.
    if (plan.external_refs == .defer_resolution) return error.DeferredResolutionUnsupported;
    try validateRules(plan.components);

    var remap: EntityRemap = .{};
    errdefer remap.deinit(allocator);
    var sources: std.ArrayList(EntityHandle) = .empty;
    defer sources.deinit(allocator);
    try collectSources(world, allocator, plan, &remap, &sources);

    // Pass one validates every component and sizes the staging buffer. It reads the world only.
    var record_count: usize = 0;
    var staged_bytes: usize = 0;
    for (sources.items) |entity| {
        var types = world.componentTypesOf(entity);
        while (types.next()) |type_id| {
            const component_clone = findRule(plan.components, type_id) orelse return error.UnclonableComponent;
            const size = world.getRawConst(entity, type_id).?.len;
            switch (component_clone) {
                .skip => continue,
                .copy => |offsets| {
                    for (offsets) |offset| {
                        if (offset > size or size - offset < @sizeOf(EntityHandle)) return error.InvalidEntityRefOffset;
                    }
                },
                .custom => {},
            }
            record_count += 1;
            staged_bytes += size;
        }
    }

    const records = try allocator.alloc(Record, record_count);
    defer allocator.free(records);
    const staged = try allocator.alloc(u8, staged_bytes);
    defer allocator.free(staged);
    @memset(staged, 0);

    // Counts per component type, so the writes below need no growth. Reserved before the first spawn.
    var per_type: std.AutoHashMapUnmanaged(ComponentTypeId, usize) = .empty;
    defer per_type.deinit(allocator);
    var next_record: usize = 0;
    var cursor: usize = 0;
    for (sources.items, 0..) |entity, source_index| {
        var types = world.componentTypesOf(entity);
        while (types.next()) |type_id| {
            const component_clone = findRule(plan.components, type_id).?;
            if (std.meta.activeTag(component_clone) == .skip) continue;
            const size = world.getRawConst(entity, type_id).?.len;
            records[next_record] = .{
                .source = source_index,
                .type_id = type_id,
                .clone = component_clone,
                .offset = cursor,
                .size = size,
            };
            next_record += 1;
            cursor += size;
            const counted = try per_type.getOrPut(allocator, type_id);
            if (!counted.found_existing) counted.value_ptr.* = 0;
            counted.value_ptr.* += 1;
        }
    }
    if (sources.items.len > 0) {
        // Clone slots are either reused free slots or appended ones, so this bounds every index the spawns return.
        const bound: u32 = @intCast(world.generations.items.len + sources.items.len - 1);
        var counts = per_type.iterator();
        while (counts.next()) |entry| try world.reserveComponentSlots(entry.key_ptr.*, entry.value_ptr.*, bound);
    }
    // Makes the rollback below infallible: every despawn finds its bookkeeping already reserved.
    try world.reserveDespawns(sources.items.len);

    const new_handles = try allocator.alloc(EntityHandle, sources.items.len);
    defer allocator.free(new_handles);
    var spawned: usize = 0;
    errdefer despawnAll(world, new_handles[0..spawned]);
    for (sources.items, 0..) |source, index| {
        new_handles[index] = try world.spawn();
        spawned += 1;
        try remap.put(allocator, source, new_handles[index]);
    }

    for (sources.items, new_handles) |source, new_handle| {
        if (world.visibilityGateOf(source)) |gate| try world.setVisibilityGate(new_handle, gate);
    }

    // Stage every component value. Source bytes are read from the pools, which nothing mutates in this phase.
    for (records) |record| {
        const source_bytes = world.getRawConst(sources.items[record.source], record.type_id).?;
        const dest = staged[record.offset..][0..record.size];
        switch (record.clone) {
            .skip => unreachable,
            .copy => |offsets| {
                @memcpy(dest, source_bytes);
                for (offsets) |offset| {
                    const handle = std.mem.bytesToValue(EntityHandle, dest[offset..][0..@sizeOf(EntityHandle)]);
                    const mapped = try mapStoredHandle(world, &remap, handle, plan.external_refs);
                    @memcpy(dest[offset..][0..@sizeOf(EntityHandle)], std.mem.asBytes(&mapped));
                }
            },
            .custom => |build| {
                var ctx: CustomCloneContext = .{
                    .source = source_bytes,
                    .dest = dest,
                    .world = world,
                    .remap = &remap,
                    .external_refs = plan.external_refs,
                };
                try build(&ctx);
            },
        }
    }

    // Edges get no stale check: an attached relation set removes the edges of a despawned entity, so every stored
    // endpoint is alive, and only component handles can be stale.
    var planned: std.ArrayList(relationships.PlannedEdge) = .empty;
    defer planned.deinit(allocator);
    if (plan.relations) |registry| try registry.planRemap(allocator, &remap, plan.external_refs, &planned);

    for (records) |record| {
        try world.setRawPrepared(new_handles[record.source], record.type_id, staged[record.offset..][0..record.size]);
    }
    try relationships.connectPlanned(planned.items);
    return .{ .remap = remap };
}

/// Collects the clone sources: the roots in order, then (when requested) their descendants breadth-first.
/// Each source gets a placeholder entry in `remap`, which `clone` replaces with the clone handle.
fn collectSources(
    world: *const World,
    allocator: std.mem.Allocator,
    plan: EntityClonePlan,
    remap: *EntityRemap,
    sources: *std.ArrayList(EntityHandle),
) !void {
    for (plan.roots) |root| {
        if (!world.isAlive(root)) return error.InvalidEntity;
        if (remap.contains(root)) continue;
        try remap.put(allocator, root, EntityHandle.invalid);
        try sources.append(allocator, root);
    }
    if (!plan.include_descendants) return;
    const hierarchy = plan.hierarchy orelse return error.HierarchyRequired;

    var children: std.ArrayList(EntityHandle) = .empty;
    defer children.deinit(allocator);
    var index: usize = 0;
    while (index < sources.items.len) : (index += 1) {
        children.clearRetainingCapacity();
        try hierarchy.children(hierarchy.context, sources.items[index], allocator, &children);
        for (children.items) |child| {
            if (!world.isAlive(child)) return error.InvalidEntity;
            if (remap.contains(child)) continue;
            try remap.put(allocator, child, EntityHandle.invalid);
            try sources.append(allocator, child);
        }
    }
}

/// Maps one handle stored in a cloned component. A stale handle is valid, is not in the clone set, and names an entity
/// that is no longer alive. It is never copied: `.keep_external` and `.clear` write `EntityHandle.invalid`, and `.error`
/// fails with `error.StaleExternalReference`. Every other handle goes through `relationships.remapHandle`, so a live
/// external target keeps the usual policy behaviour. Reads the world only; allocates nothing.
fn mapStoredHandle(world: *const World, remap: *const EntityRemap, handle: EntityHandle, policy: ExternalRefPolicy) relationships.RemapError!EntityHandle {
    if (policy == .defer_resolution) return error.DeferredResolutionUnsupported;
    if (handle.isValid() and !remap.contains(handle) and !world.isAlive(handle)) {
        return switch (policy) {
            .keep_external, .clear => EntityHandle.invalid,
            .@"error" => error.StaleExternalReference,
            .defer_resolution => unreachable,
        };
    }
    return relationships.remapHandle(remap, handle, policy);
}

fn findRule(rules: []const ComponentRule, type_id: ComponentTypeId) ?ComponentClone {
    for (rules) |entry| {
        if (entry.type_id == type_id) return entry.clone;
    }
    return null;
}

fn validateRules(rules: []const ComponentRule) error{DuplicateComponentRule}!void {
    for (rules, 0..) |entry, index| {
        for (rules[index + 1 ..]) |other| {
            if (other.type_id == entry.type_id) return error.DuplicateComponentRule;
        }
    }
}

/// Despawns clones created by a failed clone. `reserveDespawns` reserved their bookkeeping, so this cannot fail.
fn despawnAll(world: *World, entities: []const EntityHandle) void {
    for (entities) |entity| _ = world.despawn(entity) catch unreachable;
}
