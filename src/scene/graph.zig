//! Scene graph v1: parent/child index, reparenting, and destruction policies.
//!
//! The parent link is the relation `ChildOf` of the World's relation registry (`World.relations`, see
//! `core/relationships.zig`). A child is the source of one edge that ends at its parent, so the children of a node are
//! the sources of the edges that end at it. The scene keeps no second copy of the links. A raw `World.despawn` of a node
//! detaches its neighbours through the registry's despawn observer, which mutates only the registry: the children of the
//! despawned node become roots, and no edge to it survives. The next incremental propagation recomputes those children's
//! global transforms from their local transforms (see `incremental.zig`).
//!
//! Transform parenting is a forest: self-parenting and cycles are rejected. Hierarchy edits go through this module.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene.zig");
const incremental = @import("incremental.zig");

const EntityHandle = engine.EntityHandle;
const World = engine.World;
const entity_clone = engine.entity_clone;
const relationships = engine.relationships;

/// Scene hierarchy relation: `child -> parent`. A child has at most one parent (`source = .one`, so a new parent replaces
/// the previous edge), a parent has any number of children, and cycles are rejected. Edges are removed when either end is
/// despawned. The relation is registered in `World.relations` on first use; it is the only storage of the links.
pub const ChildOf = struct {
    pub const relationship = .{
        .source = .one,
        .target = .many,
        .allow_cycles = false,
    };
};

pub const ReparentOptions = struct {
    /// Keep the child's current world transform by recomputing its local transform.
    /// Requires up-to-date `world_*` fields (run transform propagation first).
    preserve_world: bool = false,
};

/// What to do with children when a node is destroyed.
pub const DespawnPolicy = enum {
    /// Destroy the whole subtree.
    cascade,
    /// Children become roots, keeping their world transform.
    orphan,
    /// Children are reparented to the destroyed node's parent (or become roots).
    reparent_to_parent,
};

/// Registers `ChildOf` in the World's relation registry, so the hierarchy can be read and edited. Idempotent. Errors: `OutOfMemory`.
pub fn registerHierarchy(world: *World) !void {
    try world.relations.register(ChildOf, world);
}

/// Returns `entity`'s parent, or null for roots. A handle that is not alive has no edges, so it has no parent either.
pub fn parentOf(world: *const World, entity: EntityHandle) ?EntityHandle {
    if (!world.relations.isRegistered(ChildOf)) return null;
    var it = world.relations.relatedTo(ChildOf, entity);
    return it.next();
}

/// Read-only view of `entity`'s parent link, or null for roots. It is the same lookup as `parentOf`, shaped as
/// `scene.Parent`. The view is a copy: it is not kept up to date when the hierarchy changes.
pub fn parentView(world: *const World, entity: EntityHandle) ?scene.Parent {
    const parent = parentOf(world, entity) orelse return null;
    return .{ .entity = parent };
}

/// True when `ancestor` is a strict ancestor of `node`. Bounded by the entity count so
/// corrupt (cyclic) data cannot loop forever.
pub fn isAncestor(world: *const World, ancestor: EntityHandle, node: EntityHandle) bool {
    var cur = node;
    var steps: usize = 0;
    while (steps <= world.entity_count) : (steps += 1) {
        const p = parentOf(world, cur) orelse return false;
        if (std.meta.eql(p, ancestor)) return true;
        cur = p;
    }
    return true; // chain longer than the world: treat as a cycle
}

/// Iterates the direct children of a node, oldest attached first. Detaching a child moves the last child of the
/// same parent into its slot, so the order of the remaining siblings can change on a detach. The iterator borrows
/// the World's relation registry: a structural change (`reparent`, a despawn) invalidates it.
pub const ChildIterator = struct {
    inner: ?relationships.RelationshipSet(ChildOf).Iterator,

    /// Returns the next direct child, or null when there are no more.
    pub fn next(self: *ChildIterator) ?EntityHandle {
        if (self.inner) |*it| return it.next();
        return null;
    }
};

/// Returns an iterator over the direct children of `parent`. A World without any scene hierarchy yields none.
pub fn children(world: *const World, parent: EntityHandle) ChildIterator {
    if (!world.relations.isRegistered(ChildOf)) return .{ .inner = null };
    return .{ .inner = world.relations.relatedFrom(ChildOf, parent) };
}

/// Number of direct children.
pub fn childCount(world: *const World, parent: EntityHandle) usize {
    var it = children(world, parent);
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

/// Moves `child` under `new_parent` (or makes it a root when null). See `reparentRecorded` for the errors and the
/// journal-friendly variant.
pub fn reparent(world: *World, child: EntityHandle, new_parent: ?EntityHandle, opts: ReparentOptions) !void {
    _ = try reparentRecorded(world, child, new_parent, opts);
}

/// Same as `reparent`, and returns the parent `child` had before the call (null for a root). A caller that journals the
/// edit records that value to undo it: remove the new edge with `World.relations.disconnect(ChildOf, child, new_parent)`,
/// then restore the previous edge with `restoreParent` after `reserveParentRestore` covered it.
///
/// Rejects dead handles, self-parenting, and cycles (`error.HierarchyCycle`) and, with
/// `preserve_world`, singular parent transforms (`error.SingularTransform`). All fallible work
/// happens before the registry changes, so an error leaves the hierarchy untouched. The children of `child` keep
/// their subtree. The child's local transform components are marked changed, so transform propagation recomputes it.
pub fn reparentRecorded(world: *World, child: EntityHandle, new_parent: ?EntityHandle, opts: ReparentOptions) !?EntityHandle {
    try world.checkMutable();
    if (!world.isAlive(child)) return error.InvalidEntity;
    if (new_parent) |np| {
        if (!world.isAlive(np)) return error.InvalidEntity;
        if (std.meta.eql(np, child) or isAncestor(world, child, np)) return error.HierarchyCycle;
    }

    // Compute the preserved local transform up front (pure).
    var new_local: ?scene.Transform2D = null;
    if (opts.preserve_world) {
        if (world.getConst(child, scene.Transform2D)) |ct| {
            const child_world = scene.Mat2D.fromWorld(ct.*);
            var parent_inv = scene.Mat2D.identity;
            if (new_parent) |np| {
                if (world.getConst(np, scene.Transform2D)) |pt| {
                    parent_inv = scene.Mat2D.fromWorld(pt.*).inverse() orelse return error.SingularTransform;
                }
            }
            var local = scene.Mat2D.decompose(scene.Mat2D.mul(parent_inv, child_world));
            local.world_x = ct.world_x;
            local.world_y = ct.world_y;
            local.world_rotation_rad = ct.world_rotation_rad;
            local.world_scale_x = ct.world_scale_x;
            local.world_scale_y = ct.world_scale_y;
            new_local = local;
        }
    }

    // The same for the derived-global model: local = inverse(parent_global) * child_global.
    var new_local_v2: ?incremental.LocalTransform2D = null;
    if (opts.preserve_world) {
        if (world.getConst(child, incremental.GlobalTransform2D)) |cg| {
            if (world.has(child, incremental.LocalTransform2D)) {
                var parent_inv = scene.Mat2D.identity;
                if (new_parent) |np| {
                    if (world.getConst(np, incremental.GlobalTransform2D)) |pg| {
                        parent_inv = pg.toMat().inverse() orelse return error.SingularTransform;
                    }
                }
                const t = scene.Mat2D.decompose(scene.Mat2D.mul(parent_inv, cg.toMat()));
                new_local_v2 = .{ .x = t.x, .y = t.y, .rotation_rad = t.rotation_rad, .scale_x = t.scale_x, .scale_y = t.scale_y };
            }
        }
    }

    // Fallible phase: the registration, the change mark and the edge. The registry reserves what it needs before its
    // first mutation, so a failure here leaves the edges unchanged.
    const old_parent = parentOf(world, child);
    try registerHierarchy(world);
    try markLocalChanged(world, child);
    if (new_parent) |np| {
        var replaced: relationships.Replaced = .{};
        _ = world.relations.connectReplacing(ChildOf, child, np, &replaced) catch |err| return switch (err) {
            error.RelationshipCycle => error.HierarchyCycle,
            else => err,
        };
    } else if (old_parent) |op| {
        _ = try world.relations.disconnect(ChildOf, child, op);
    }

    // Infallible phase: the edge is final; write the preserved local transforms.
    if (new_local) |l| world.get(child, scene.Transform2D).?.* = l;
    if (new_local_v2) |l| world.get(child, incremental.LocalTransform2D).?.* = l;
    return old_parent;
}

/// Marks the local transforms of `child` as changed, so that transform propagation recomputes it under its new parent.
/// Only the components the child has are touched. Errors: `World.set` failures.
fn markLocalChanged(world: *World, child: EntityHandle) !void {
    if (world.getConst(child, incremental.LocalTransform2D)) |local| try world.set(child, incremental.LocalTransform2D, local.*);
    if (world.getConst(child, incremental.LocalTransform3D)) |local| try world.set(child, incremental.LocalTransform3D, local.*);
}

/// Re-adds the edge `child -> parent` that a journaled `reparentRecorded` removed. The cycle check is the caller's
/// business: an edge that existed before cannot close a cycle when the journal is undone in reverse order. Allocation-free
/// after `reserveParentRestore` covered it. Errors: `InvalidEntity`, `RelationshipNotRegistered`.
pub fn restoreParent(world: *World, child: EntityHandle, parent: EntityHandle) !void {
    _ = try world.relations.restoreEdge(ChildOf, child, parent);
}

/// Reserves the storage that `restoreParent(child, parent)` needs for up to `extra` restores. Errors: `OutOfMemory`,
/// `InvalidEntity`.
pub fn reserveParentRestore(world: *World, child: EntityHandle, parent: EntityHandle, extra: usize) !void {
    try registerHierarchy(world);
    try world.relations.reserveRestore(ChildOf, child, parent, extra);
}

/// Destroys `entity` and applies `policy` to its children.
///
/// `cascade` despawns the subtree. `orphan` and `reparent_to_parent` first move each child with `preserve_world`, to
/// the destroyed node's parent for `reparent_to_parent` and to a root for `orphan`, and then despawn the node. Those
/// moves are ordinary `reparentRecorded` calls, and the final despawn is `World.despawn`: its observer removes the
/// edges that remain, so the scene API and a raw despawn share one implementation. Errors: those of `reparent` for a
/// moved child, `OutOfMemory` for the child list buffer (checked before anything changes), and the `World.despawn` errors.
pub fn despawnNode(world: *World, entity: EntityHandle, policy: DespawnPolicy) !void {
    if (!world.isAlive(entity)) return;
    const allocator = world.allocator;

    switch (policy) {
        .cascade => {
            var order: std.ArrayList(EntityHandle) = .empty;
            defer order.deinit(allocator);
            try order.append(allocator, entity);
            var i: usize = 0;
            while (i < order.items.len) : (i += 1) {
                var it = children(world, order.items[i]);
                while (it.next()) |c| try order.append(allocator, c);
            }
            var j = order.items.len;
            while (j > 0) {
                j -= 1;
                _ = try world.despawn(order.items[j]);
            }
        },
        .orphan, .reparent_to_parent => {
            const target: ?EntityHandle = if (policy == .reparent_to_parent) parentOf(world, entity) else null;
            // Copy the child list first: moving a child changes the registry's list under an iterator.
            var kids: std.ArrayList(EntityHandle) = .empty;
            defer kids.deinit(allocator);
            var it = children(world, entity);
            while (it.next()) |c| try kids.append(allocator, c);
            for (kids.items) |c| try reparent(world, c, target, .{ .preserve_world = true });
            _ = try world.despawn(entity);
        },
    }
}

/// Child lookup over the `ChildOf` relation for `entity_clone.EntityClonePlan.hierarchy`. It yields the same children
/// as `children`. The returned value borrows `world`, which must outlive every clone that uses it.
pub fn hierarchy(world: *const World) entity_clone.Hierarchy {
    return .{
        .context = world,
        .children = struct {
            fn appendChildren(context: ?*const anyopaque, parent: EntityHandle, allocator: std.mem.Allocator, out: *std.ArrayList(EntityHandle)) std.mem.Allocator.Error!void {
                const w: *const World = @ptrCast(@alignCast(context.?));
                var it = children(w, parent);
                while (it.next()) |child| try out.append(allocator, child);
            }
        }.appendChildren,
    };
}

/// Clones the subtrees of `roots` (each root and all its descendants) through `World.cloneEntities`. The plan's
/// relations are the whole relation registry of the World (`World.relations`), so the hierarchy is cloned as the
/// `ChildOf` edges with the same remap policy as every other relation of the subtree:
///
/// - A parent inside the cloned subtree is remapped to its clone.
/// - A live parent outside it follows `external_refs`: `keep_external` links the clone under that parent, `clear`
///   makes the clone a root, and `error` fails with `error.ExternalReference` before anything is spawned.
/// - Edges of the other relations of the registry follow the same policy.
///
/// `components` holds the rules of the components of the subtree. The hierarchy has no component, so it needs no rule.
/// The returned `CloneResult` owns only its remap table; the clones belong to `world`. Errors: `InvalidEntity` for a dead
/// root, `OutOfMemory`, `UnclonableComponent`, and the other errors of `World.cloneEntities`. A failed call creates no entity.
pub fn cloneSubtree(
    world: *World,
    allocator: std.mem.Allocator,
    roots: []const EntityHandle,
    external_refs: entity_clone.ExternalRefPolicy,
    components: []const entity_clone.ComponentRule,
) !entity_clone.CloneResult {
    try world.checkMutable();
    try registerHierarchy(world);
    return world.cloneEntities(allocator, .{
        .roots = roots,
        .include_descendants = true,
        .hierarchy = hierarchy(world),
        .relations = &world.relations,
        .external_refs = external_refs,
        .components = components,
    });
}
