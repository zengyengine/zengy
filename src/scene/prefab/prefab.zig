//! Optional Prefab Package (`official.prefab`).
//!
//! A `Prefab` is an engine-independent description of a small entity tree: local ids, a parent
//! relation, and components stored as portable encoded blobs (`TypeRegistry.encodeComponent`),
//! so it never depends on host memory layout or Zig type names. Overrides address
//! `(local entity id, stable type id, field name)`, never memory offsets.
//!
//! `instantiate` is batched and atomic: everything is decoded, migrated, and overridden first;
//! entities are then spawned and filled, and any failure despawns what was created. A prefab hierarchy
//! is linked through the World's single hierarchy owner, the `ChildOf` relation of `scene.graph`
//! (`graph.reparent`), so an instance is detached, cleaned up and cloned under the same rules as any
//! scene subtree. A caller may replace that link with `InstantiateOptions.link`.
//!
//! Scene representations. Three forms describe a scene, and none replaces another:
//! - `Prefab` (this module) is a reusable template. It names what to spawn: local entity IDs, encoded component
//!   blobs, nested prefabs and asset dependencies. It holds no runtime handles, and instantiation takes it by const pointer.
//! - `authoring.SceneDocument` (`scene/authoring.zig`) is the editor's placement list. Each placement has a durable
//!   stable ID, names a glTF node, asset or prefab URI, and stores a local transform. It carries no component data.
//! - A world snapshot (`TypeRegistry.serializeWorld`) records the live state of entities and components, keyed by
//!   persistent GUIDs. It stores state, so it does not duplicate the template it was spawned from.
//!
//! Nested prefabs. `Prefab.addNested` adds an anchor entity that instantiates another prefab, found by name through
//! `InstantiateOptions.resolver`, beneath it. The nested prefab's asset dependencies must resolve through
//! `asset_resolver`, and its overrides address its own local IDs; each must hit a component that entity carries. The
//! nesting path is checked by identity, so a prefab that nests itself, directly or through others, fails with
//! `error.NestedPrefabCycle`. Nesting deeper than `max_nesting_depth` fails with `error.NestingTooDeep`. The same prefab
//! under two anchors is not a cycle. The JSON format cannot express nesting yet.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
const scene = @import("scene");

const graph = scene.graph;

pub const MODULE_OWNER_ID: u64 = 2030;

/// JSON authoring loader (`parsePrefab`, `parseOverrides`).
pub const json = @import("json_loader.zig");

/// Cooked binary format (`cooked.cook` / `cooked.load`).
pub const cooked = @import("cooked.zig");

/// Cell streaming (`CellStreamer`).
pub const streaming = @import("streaming.zig");

/// Errors returned by `Prefab` construction.
pub const PrefabError = error{
    DuplicateLocalId,
    UnknownParent,
    UnknownEntity,
    ParentCycle,
    InvalidAssetDependencyUri,
    DuplicateAssetDependency,
};

/// Overrides one field of one component on one prefab entity at instantiation time.
pub const Override = struct {
    local_id: []const u8,
    stable_id: engine.reflection.StableTypeId,
    field: []const u8,
    value: engine.reflection.FieldValue,
};

/// Callback that attaches `child` under `parent`. The default is `graphLink`, which uses the World's hierarchy owner.
pub const LinkFn = *const fn (ctx: ?*anyopaque, world: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void;

/// Default `LinkFn`: attaches `child` under `parent` through `scene.graph.reparent`, which writes the `ChildOf` edge
/// into the World's relation registry. Errors are those of `graph.reparent`, such as `error.InvalidEntity`.
pub fn graphLink(_: ?*anyopaque, world: *engine.World, child: engine.EntityHandle, parent: engine.EntityHandle) anyerror!void {
    try graph.reparent(world, child, parent, .{});
}

/// Looks up prefabs by name for nested instantiation (see `PrefabLibrary.resolver`).
pub const Resolver = struct {
    ctx: ?*anyopaque = null,
    lookup: *const fn (ctx: ?*anyopaque, name: []const u8) ?*const Prefab,
};

/// Checks whether an authored asset URI is available before a prefab is instantiated.
pub const AssetDependencyResolver = struct {
    context: ?*anyopaque = null,
    contains: *const fn (context: ?*anyopaque, uri: []const u8) bool,
};

/// Maximum depth of nested prefabs; deeper (or cyclic) nesting is an error.
pub const max_nesting_depth: usize = 16;

/// Options of `instantiate`, `prepare` and `commit`.
pub const InstantiateOptions = struct {
    /// Needed only when the prefab contains nested prefabs.
    resolver: ?Resolver = null,
    overrides: []const Override = &.{},
    /// Parent for prefab roots (entities without a prefab-internal parent), or null for none. It names an entity
    /// outside the prefab, so `external_refs` decides how it is linked.
    root_parent: ?engine.EntityHandle = null,
    /// Treatment of `root_parent`, named with the policies of `World.cloneEntities`. `keep_external` links the roots
    /// under it, and a dead parent fails with `error.InvalidEntity`: unlike a clone, which drops stale references, the
    /// caller named this parent. `clear` leaves the roots unlinked. `error` fails with `error.ExternalReference`, or
    /// `error.StaleExternalReference` for a dead parent. `.defer_resolution` is refused with `error.DeferredResolutionUnsupported`,
    /// because a prefab instance has no loader to hold the pending link. `instantiate` decides all of this before the
    /// first spawn; streamed activation reports it while linking and rolls back.
    external_refs: engine.relationships.ExternalRefPolicy = .keep_external,
    /// Creates each prefab link. Null (the default) links through the World's hierarchy owner (`graphLink`). A custom
    /// function replaces that owner for this instance, so the caller then owns the hierarchy.
    link: ?LinkFn = null,
    /// Context passed to `link`.
    link_ctx: ?*anyopaque = null,
    /// Required when any prefab in the nested tree declares asset dependencies.
    asset_resolver: ?AssetDependencyResolver = null,
};

/// Reusable entity-tree template. Owns all of its strings and blobs.
pub const Prefab = struct {
    arena: std.heap.ArenaAllocator,
    entities: std.ArrayList(Entity) = .empty,
    asset_dependencies: std.ArrayList([]const u8) = .empty,

    pub const Entity = struct {
        local_id: []const u8,
        parent: ?[]const u8,
        /// Blobs produced by `TypeRegistry.encodeComponent`.
        components: std.ArrayList([]const u8) = .empty,
        /// When set, instantiating this entity also instantiates another prefab beneath it.
        nested: ?Nested = null,
    };

    /// Reference to another prefab instantiated under an anchor entity, with overrides addressed by
    /// the nested prefab's own `local_id`s.
    pub const Nested = struct {
        prefab_name: []const u8,
        overrides: []const Override,
    };

    /// Entity-level prefab change summary. IDs are owned by this value and freed by `deinit`.
    pub const Diff = struct {
        allocator: std.mem.Allocator,
        added: [][]u8,
        removed: [][]u8,
        changed: [][]u8,
        /// True when the target prefab's declared asset URI set differs from the base.
        asset_dependencies_changed: bool = false,

        pub fn deinit(self: *Diff) void {
            for (self.added) |id| self.allocator.free(id);
            for (self.removed) |id| self.allocator.free(id);
            for (self.changed) |id| self.allocator.free(id);
            self.allocator.free(self.added);
            self.allocator.free(self.removed);
            self.allocator.free(self.changed);
        }
    };

    /// Makes an independent copy suitable for editing or merging.
    pub fn clone(self: *const Prefab, allocator: std.mem.Allocator) !Prefab {
        var copy = Prefab.init(allocator);
        errdefer copy.deinit();
        const a = copy.arena.allocator();
        for (self.asset_dependencies.items) |uri| try copy.addAssetDependency(uri);
        for (self.entities.items) |entity| {
            // Register every ID before wiring parents so valid hierarchies do not depend on
            // storage order (for example, after a merge reparents an earlier row under a later one).
            try copy.addEntity(entity.local_id, null);
        }
        for (self.entities.items, 0..) |entity, index| {
            const target = &copy.entities.items[index];
            if (entity.parent) |parent| {
                if (copy.indexOf(parent) == null) return error.UnknownParent;
                target.parent = try a.dupe(u8, parent);
            }
            for (entity.components.items) |blob| try target.components.append(a, try a.dupe(u8, blob));
            if (entity.nested) |nested| {
                const overrides = try a.dupe(Override, nested.overrides);
                for (overrides, 0..) |*ov, i| {
                    ov.local_id = try a.dupe(u8, nested.overrides[i].local_id);
                    ov.field = try a.dupe(u8, nested.overrides[i].field);
                }
                target.nested = .{ .prefab_name = try a.dupe(u8, nested.prefab_name), .overrides = overrides };
            }
        }
        return copy;
    }

    /// Computes entity-level additions, removals, and modifications against `base`.
    pub fn diff(allocator: std.mem.Allocator, base: *const Prefab, target: *const Prefab) !Diff {
        var added: std.ArrayList([]u8) = .empty;
        errdefer {
            for (added.items) |v| allocator.free(v);
            added.deinit(allocator);
        }
        var removed: std.ArrayList([]u8) = .empty;
        errdefer {
            for (removed.items) |v| allocator.free(v);
            removed.deinit(allocator);
        }
        var changed: std.ArrayList([]u8) = .empty;
        errdefer {
            for (changed.items) |v| allocator.free(v);
            changed.deinit(allocator);
        }
        for (target.entities.items) |entity| {
            if (base.indexOf(entity.local_id)) |idx| {
                if (!entityEqual(base.entities.items[idx], entity)) try appendOwnedId(allocator, &changed, entity.local_id);
            } else try appendOwnedId(allocator, &added, entity.local_id);
        }
        for (base.entities.items) |entity| if (target.indexOf(entity.local_id) == null) {
            try appendOwnedId(allocator, &removed, entity.local_id);
        };
        const added_slice = try added.toOwnedSlice(allocator);
        errdefer {
            for (added_slice) |v| allocator.free(v);
            allocator.free(added_slice);
        }
        const removed_slice = try removed.toOwnedSlice(allocator);
        errdefer {
            for (removed_slice) |v| allocator.free(v);
            allocator.free(removed_slice);
        }
        const changed_slice = try changed.toOwnedSlice(allocator);
        return .{
            .allocator = allocator,
            .added = added_slice,
            .removed = removed_slice,
            .changed = changed_slice,
            .asset_dependencies_changed = !dependenciesEqual(base, target),
        };
    }

    /// Three-way entity merge. Remote edits apply only where local still matches base; local wins
    /// conflicts. Remote additions are included, and remote deletions remove unchanged local rows.
    pub fn mergeThreeWay(allocator: std.mem.Allocator, base: *const Prefab, local: *const Prefab, remote: *const Prefab) !Prefab {
        var merged = try local.clone(allocator);
        errdefer merged.deinit();
        for (remote.entities.items) |remote_entity| {
            const base_idx = base.indexOf(remote_entity.local_id);
            const local_idx = merged.indexOf(remote_entity.local_id);
            if (base_idx == null) {
                if (local_idx == null) try merged.copyEntityFrom(remote_entity);
            } else if (local_idx) |li| {
                if (entityEqual(base.entities.items[base_idx.?], merged.entities.items[li]) and
                    !entityEqual(base.entities.items[base_idx.?], remote_entity))
                    try merged.replaceEntity(li, remote_entity);
            }
        }
        var base_index = base.entities.items.len;
        while (base_index > 0) {
            base_index -= 1;
            const base_entity = base.entities.items[base_index];
            if (remote.indexOf(base_entity.local_id) != null) continue;
            if (merged.indexOf(base_entity.local_id)) |li| {
                if (entityEqual(base_entity, merged.entities.items[li])) try merged.removeEntity(li);
            }
        }
        for (remote.asset_dependencies.items) |uri| {
            if (!containsDependency(base, uri) and !containsDependency(&merged, uri)) try merged.addAssetDependency(uri);
        }
        for (base.asset_dependencies.items) |uri| {
            if (!containsDependency(remote, uri) and containsDependency(&merged, uri)) removeDependency(&merged, uri);
        }
        try merged.validateHierarchy();
        return merged;
    }

    fn containsDependency(self: *const Prefab, uri: []const u8) bool {
        for (self.asset_dependencies.items) |existing| if (std.mem.eql(u8, existing, uri)) return true;
        return false;
    }

    fn dependenciesEqual(a: *const Prefab, b: *const Prefab) bool {
        if (a.asset_dependencies.items.len != b.asset_dependencies.items.len) return false;
        for (a.asset_dependencies.items) |uri| if (!containsDependency(b, uri)) return false;
        return true;
    }

    fn removeDependency(self: *Prefab, uri: []const u8) void {
        for (self.asset_dependencies.items, 0..) |existing, index| {
            if (std.mem.eql(u8, existing, uri)) {
                _ = self.asset_dependencies.orderedRemove(index);
                return;
            }
        }
    }

    fn appendOwnedId(allocator: std.mem.Allocator, list: *std.ArrayList([]u8), id: []const u8) !void {
        const owned_id = try allocator.dupe(u8, id);
        errdefer allocator.free(owned_id);
        try list.append(allocator, owned_id);
    }

    /// Validates that local IDs are unique and every parent reference resolves without cycles.
    pub fn validateHierarchy(self: *Prefab) !void {
        const allocator = self.arena.allocator();
        var indices = std.StringHashMap(usize).init(allocator);
        defer indices.deinit();
        try indices.ensureTotalCapacity(@intCast(self.entities.items.len));
        for (self.entities.items, 0..) |entity, index| {
            const entry = try indices.getOrPut(entity.local_id);
            if (entry.found_existing) return error.DuplicateLocalId;
            entry.value_ptr.* = index;
        }

        const marks = try allocator.alloc(u8, self.entities.items.len);
        defer allocator.free(marks);
        @memset(marks, 0);
        for (self.entities.items, 0..) |_, start| {
            var current: ?usize = start;
            while (current) |index| {
                if (marks[index] == 1) return error.ParentCycle;
                if (marks[index] == 2) break;
                marks[index] = 1;
                const parent = self.entities.items[index].parent orelse {
                    current = null;
                    continue;
                };
                current = indices.get(parent) orelse return error.UnknownParent;
            }
            current = start;
            while (current) |index| {
                if (marks[index] == 2) break;
                marks[index] = 2;
                current = if (self.entities.items[index].parent) |parent| indices.get(parent) else null;
            }
        }
    }

    fn copyEntityFrom(self: *Prefab, source: Entity) !void {
        try self.addEntity(source.local_id, null);
        const a = self.arena.allocator();
        const target = &self.entities.items[self.entities.items.len - 1];
        if (source.parent) |parent| target.parent = try a.dupe(u8, parent);
        for (source.components.items) |blob| try target.components.append(a, try a.dupe(u8, blob));
        if (source.nested) |nested| {
            const overrides = try a.dupe(Override, nested.overrides);
            for (overrides, 0..) |*ov, i| {
                ov.local_id = try a.dupe(u8, nested.overrides[i].local_id);
                ov.field = try a.dupe(u8, nested.overrides[i].field);
            }
            target.nested = .{ .prefab_name = try a.dupe(u8, nested.prefab_name), .overrides = overrides };
        }
    }

    fn replaceEntity(self: *Prefab, index: usize, source: Entity) !void {
        if (source.parent) |parent| if (self.indexOf(parent) == null) return error.UnknownParent;
        const temp_id = try self.arena.allocator().dupe(u8, source.local_id);
        const temp_parent = if (source.parent) |p| try self.arena.allocator().dupe(u8, p) else null;
        var replacement = Entity{ .local_id = temp_id, .parent = temp_parent };
        const a = self.arena.allocator();
        for (source.components.items) |blob| try replacement.components.append(a, try a.dupe(u8, blob));
        if (source.nested) |nested| {
            const overrides = try a.dupe(Override, nested.overrides);
            for (overrides, 0..) |*ov, i| {
                ov.local_id = try a.dupe(u8, nested.overrides[i].local_id);
                ov.field = try a.dupe(u8, nested.overrides[i].field);
            }
            replacement.nested = .{ .prefab_name = try a.dupe(u8, nested.prefab_name), .overrides = overrides };
        }
        self.entities.items[index] = replacement;
    }

    fn removeEntity(self: *Prefab, index: usize) !void {
        const id = self.entities.items[index].local_id;
        for (self.entities.items) |entity| if (entity.parent) |parent| {
            if (std.mem.eql(u8, parent, id)) return error.MergeWouldOrphanChild;
        };
        _ = self.entities.orderedRemove(index);
    }

    pub fn init(allocator: std.mem.Allocator) Prefab {
        return .{ .arena = std.heap.ArenaAllocator.init(allocator) };
    }

    pub fn deinit(self: *Prefab) void {
        self.arena.deinit();
    }

    fn indexOf(self: *const Prefab, local_id: []const u8) ?usize {
        for (self.entities.items, 0..) |e, i| {
            if (std.mem.eql(u8, e.local_id, local_id)) return i;
        }
        return null;
    }

    /// Declares a URI dependency required by this prefab. URIs are validated and deduplicated.
    pub fn addAssetDependency(self: *Prefab, uri: []const u8) !void {
        _ = assets.AssetUri.parse(uri) catch return error.InvalidAssetDependencyUri;
        if (self.containsDependency(uri)) return error.DuplicateAssetDependency;
        const owned = try self.arena.allocator().dupe(u8, uri);
        try self.asset_dependencies.append(self.arena.allocator(), owned);
    }

    /// Validates every declared asset dependency URI and rejects duplicates.
    pub fn validateAssetDependencies(self: *const Prefab) !void {
        for (self.asset_dependencies.items, 0..) |uri, index| {
            _ = assets.AssetUri.parse(uri) catch return error.InvalidAssetDependencyUri;
            for (self.asset_dependencies.items[0..index]) |previous| {
                if (std.mem.eql(u8, previous, uri)) return error.DuplicateAssetDependency;
            }
        }
    }

    /// Adds an entity. `parent` must name an entity that was added earlier, which makes the
    /// hierarchy acyclic by construction (`error.UnknownParent`, `error.DuplicateLocalId`).
    pub fn addEntity(self: *Prefab, local_id: []const u8, parent: ?[]const u8) !void {
        if (self.indexOf(local_id) != null) return error.DuplicateLocalId;
        if (parent) |p| {
            if (self.indexOf(p) == null) return error.UnknownParent;
        }
        const a = self.arena.allocator();
        try self.entities.append(a, .{
            .local_id = try a.dupe(u8, local_id),
            .parent = if (parent) |p| try a.dupe(u8, p) else null,
        });
    }

    /// Adds an anchor entity that instantiates the prefab `prefab_name` (resolved at instantiate time
    /// through a `Resolver`) as its children. `overrides` address local IDs of the nested prefab and must each
    /// match a component of that entity. Instantiation rejects a missing name, a cycle, or a dependency the
    /// `asset_resolver` cannot resolve. Nested prefabs are not part of the JSON format.
    pub fn addNested(self: *Prefab, local_id: []const u8, parent: ?[]const u8, prefab_name: []const u8, overrides: []const Override) !void {
        try self.addEntity(local_id, parent);
        const a = self.arena.allocator();
        const owned = try a.alloc(Override, overrides.len);
        for (overrides, 0..) |ov, i| {
            owned[i] = .{ .local_id = try a.dupe(u8, ov.local_id), .stable_id = ov.stable_id, .field = try a.dupe(u8, ov.field), .value = ov.value };
        }
        self.entities.items[self.entities.items.len - 1].nested = .{ .prefab_name = try a.dupe(u8, prefab_name), .overrides = owned };
    }

    /// Encodes `bytes` (laid out per `schema`) and attaches it to the entity `local_id`.
    pub fn addComponent(self: *Prefab, local_id: []const u8, schema: engine.ComponentSchema, bytes: []const u8) !void {
        const idx = self.indexOf(local_id) orelse return error.UnknownEntity;
        const a = self.arena.allocator();
        var blob: std.ArrayList(u8) = .empty;
        try engine.TypeRegistry.encodeComponent(a, schema, bytes, &blob);
        try self.entities.items[idx].components.append(a, blob.items);
    }
};

fn entityEqual(a: Prefab.Entity, b: Prefab.Entity) bool {
    if (!std.mem.eql(u8, a.local_id, b.local_id) or a.components.items.len != b.components.items.len or
        (a.parent == null) != (b.parent == null)) return false;
    if (a.parent) |parent| if (!std.mem.eql(u8, parent, b.parent.?)) return false;
    for (a.components.items, b.components.items) |left, right| if (!std.mem.eql(u8, left, right)) return false;
    if ((a.nested == null) != (b.nested == null)) return false;
    if (a.nested) |left| {
        const right = b.nested.?;
        if (!std.mem.eql(u8, left.prefab_name, right.prefab_name) or left.overrides.len != right.overrides.len) return false;
        for (left.overrides, right.overrides) |lo, ro| {
            if (!std.mem.eql(u8, lo.local_id, ro.local_id) or !std.mem.eql(u8, lo.field, ro.field) or lo.stable_id != ro.stable_id or !std.meta.eql(lo.value, ro.value)) return false;
        }
    }
    return true;
}

test "prefab diff and three way merge preserve local conflicts" {
    const testing = std.testing;
    var base = Prefab.init(testing.allocator);
    defer base.deinit();
    try base.addEntity("root", null);
    try base.addEntity("remote_only", "root");
    try base.entities.items[0].components.append(base.arena.allocator(), try base.arena.allocator().dupe(u8, &.{1}));
    var local = try base.clone(testing.allocator);
    defer local.deinit();
    try local.addEntity("local_only", "root");
    @constCast(local.entities.items[0].components.items[0])[0] = 2;
    var remote = try base.clone(testing.allocator);
    defer remote.deinit();
    try remote.addEntity("remote_new", "root");
    @constCast(remote.entities.items[0].components.items[0])[0] = 3;

    var summary = try Prefab.diff(testing.allocator, &base, &remote);
    defer summary.deinit();
    try testing.expectEqual(@as(usize, 1), summary.added.len);
    try testing.expectEqualStrings("remote_new", summary.added[0]);

    var merged = try Prefab.mergeThreeWay(testing.allocator, &base, &local, &remote);
    defer merged.deinit();
    try testing.expect(merged.indexOf("local_only") != null);
    try testing.expect(merged.indexOf("remote_new") != null);
    try testing.expectEqual(@as(u8, 2), merged.entities.items[0].components.items[0][0]);
}

test "prefab diff frees copied IDs when list growth fails" {
    const testing = std.testing;
    var base = Prefab.init(testing.allocator);
    defer base.deinit();
    var target = Prefab.init(testing.allocator);
    defer target.deinit();
    try base.addEntity("unchanged", null);
    try target.addEntity("added-a", null);
    try target.addEntity("added-b", null);

    var completed = false;
    for (0..16) |fail_index| {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const result = Prefab.diff(failing.allocator(), &base, &target);
        if (result) |diff_value| {
            var diff = diff_value;
            diff.deinit();
            completed = true;
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
        }
    }
    try testing.expect(completed);
}

test "three-way prefab merge rejects a hierarchy cycle introduced by separate edits" {
    const testing = std.testing;
    var base = Prefab.init(testing.allocator);
    defer base.deinit();
    try base.addEntity("a", null);
    try base.addEntity("b", null);

    var local = try base.clone(testing.allocator);
    defer local.deinit();
    local.entities.items[0].parent = try local.arena.allocator().dupe(u8, "b");

    var remote = try base.clone(testing.allocator);
    defer remote.deinit();
    remote.entities.items[1].parent = try remote.arena.allocator().dupe(u8, "a");

    try testing.expectError(error.ParentCycle, Prefab.mergeThreeWay(testing.allocator, &base, &local, &remote));
}

test "merged prefab with a parent stored after its child can be cloned" {
    const testing = std.testing;
    var base = Prefab.init(testing.allocator);
    defer base.deinit();
    try base.addEntity("child", null);
    try base.addEntity("parent", null);

    var local = try base.clone(testing.allocator);
    defer local.deinit();
    var remote = try base.clone(testing.allocator);
    defer remote.deinit();
    remote.entities.items[0].parent = try remote.arena.allocator().dupe(u8, "parent");

    var merged = try Prefab.mergeThreeWay(testing.allocator, &base, &local, &remote);
    defer merged.deinit();
    try testing.expectEqualStrings("parent", merged.entities.items[0].parent.?);

    var cloned = try merged.clone(testing.allocator);
    defer cloned.deinit();
    try testing.expectEqualStrings("parent", cloned.entities.items[0].parent.?);
}

/// Handles created by `instantiate`, parallel to `Prefab.entities`.
pub const Instance = struct {
    allocator: std.mem.Allocator,
    handles: []engine.EntityHandle,

    pub fn deinit(self: *Instance) void {
        self.allocator.free(self.handles);
    }

    /// Returns the runtime handle of the prefab entity `local_id`.
    pub fn find(self: *const Instance, prefab: *const Prefab, local_id: []const u8) ?engine.EntityHandle {
        const i = prefab.indexOf(local_id) orelse return null;
        return self.handles[i];
    }
};

/// One component ready to be written: decoded, migrated, and overridden.
pub const PreparedComponent = struct { name: []const u8, size: usize, bytes: []u8 };

/// One entity of a flattened (nested prefabs expanded) instance plan.
pub const PreparedEntity = struct {
    /// Index of the parent within `Prepared.entities`, or null for a root.
    parent: ?u32,
    components: []PreparedComponent,
};

/// Fully validated instance plan. Producing it only reads the `TypeRegistry` and the prefab, never a
/// `World`, so it can run on a worker thread; `commit` then applies it on the main thread.
/// Top-level prefab entities come first (same order as `Prefab.entities`), nested ones follow.
pub const Prepared = struct {
    arena: std.heap.ArenaAllocator,
    entities: []PreparedEntity,
    top_level: usize,

    pub fn deinit(self: *Prepared) void {
        self.arena.deinit();
    }
};

/// Expands `prefab` into `list`. `path[0..depth + 1]` holds the prefabs from the root down to `prefab`, so the
/// nesting check compares prefab identities: a repeat on the path is a cycle, whatever name it was reached by.
fn prepareInto(
    a: std.mem.Allocator,
    types: *const engine.TypeRegistry,
    prefab: *const Prefab,
    overrides: []const Override,
    resolver: ?Resolver,
    asset_resolver: ?AssetDependencyResolver,
    list: *std.ArrayList(PreparedEntity),
    base_parent: ?u32,
    path: *[max_nesting_depth]*const Prefab,
    depth: usize,
) !void {
    try prefab.validateAssetDependencies();
    for (prefab.asset_dependencies.items) |uri| {
        const dependency_resolver = asset_resolver orelse return error.MissingAssetResolver;
        if (!dependency_resolver.contains(dependency_resolver.context, uri)) return error.MissingAssetDependency;
    }
    for (overrides) |ov| {
        if (prefab.indexOf(ov.local_id) == null) return error.UnknownOverrideTarget;
    }
    // An override that matches no component of its target would be a silent no-op. It is an error instead.
    const applied = try a.alloc(bool, overrides.len);
    @memset(applied, false);
    const base = list.items.len;
    try list.resize(a, base + prefab.entities.items.len);

    for (prefab.entities.items, 0..) |ent, ei| {
        const comps = try a.alloc(PreparedComponent, ent.components.items.len);
        for (ent.components.items, 0..) |blob, ci| {
            const dec = try types.decodeComponent(a, blob);
            for (overrides, 0..) |ov, oi| {
                if (!std.mem.eql(u8, ov.local_id, ent.local_id) or ov.stable_id != dec.schema.stable_id) continue;
                try engine.TypeRegistry.setField(dec.schema, dec.bytes, ov.field, ov.value);
                applied[oi] = true;
            }
            comps[ci] = .{
                .name = try std.fmt.allocPrint(a, "{s}.{s}", .{ dec.schema.namespace, dec.schema.name }),
                .size = dec.schema.byte_size,
                .bytes = dec.bytes,
            };
        }
        const parent: ?u32 = if (ent.parent) |p| @intCast(base + prefab.indexOf(p).?) else base_parent;
        list.items[base + ei] = .{ .parent = parent, .components = comps };
    }
    for (applied) |hit| if (!hit) return error.UnknownOverrideComponent;

    for (prefab.entities.items, 0..) |ent, ei| {
        const n = ent.nested orelse continue;
        const res = resolver orelse return error.UnknownPrefab;
        if (depth + 1 >= max_nesting_depth) return error.NestingTooDeep;
        const sub = res.lookup(res.ctx, n.prefab_name) orelse return error.UnknownPrefab;
        for (path[0 .. depth + 1]) |ancestor| {
            if (ancestor == sub) return error.NestedPrefabCycle;
        }
        path[depth + 1] = sub;
        try prepareInto(a, types, sub, n.overrides, resolver, asset_resolver, list, @intCast(base + ei), path, depth + 1);
    }
}

/// Builds the instance plan for `prefab` (decode, migrate, override, expand nested prefabs).
/// Does not touch any `World`. Declared asset dependencies require `asset_resolver` and must all
/// resolve before a plan is returned, including those of nested prefabs. Errors include
/// `UnknownOverrideTarget` (an override names no entity of its prefab), `UnknownOverrideComponent`
/// (the entity carries no component of the override's type), `UnknownSchema`, `MissingMigration`,
/// `FieldNotFound`, `UnknownPrefab`, `MissingAssetResolver`, `MissingAssetDependency`,
/// `NestedPrefabCycle`, `NestingTooDeep`, and `OutOfMemory`.
pub fn prepare(
    allocator: std.mem.Allocator,
    types: *const engine.TypeRegistry,
    prefab: *const Prefab,
    opts: InstantiateOptions,
) !Prepared {
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var list: std.ArrayList(PreparedEntity) = .empty;
    var path: [max_nesting_depth]*const Prefab = undefined;
    path[0] = prefab;
    try prepareInto(a, types, prefab, opts.overrides, opts.resolver, opts.asset_resolver, &list, null, &path, 0);
    return .{ .arena = arena, .entities = list.items, .top_level = prefab.entities.items.len };
}

/// The link function of `opts`: the caller's `link`, or `graphLink` when none is set.
fn linkOf(opts: InstantiateOptions) LinkFn {
    return opts.link orelse &graphLink;
}

/// True when `entities` has at least one root, that is an entity without a prefab-internal parent. Such a root is
/// the one that `root_parent` applies to. A nested prefab's roots have their anchor as parent, so they are not roots here.
fn hasRoot(entities: []const PreparedEntity) bool {
    for (entities) |pe| if (pe.parent == null) return true;
    return false;
}

/// Decides how prefab roots treat `opts.root_parent` under `opts.external_refs`. Returns true when the roots link to
/// it, false when they stay unlinked (no parent, or `clear`), and the error that rejects the reference otherwise.
/// A dead parent is rejected: a caller that names a parent expects it to exist.
fn linksToRootParent(world: *const engine.World, opts: InstantiateOptions) !bool {
    const root = opts.root_parent orelse return false;
    const alive = world.isAlive(root);
    return switch (opts.external_refs) {
        .keep_external => if (alive) true else error.InvalidEntity,
        .clear => false,
        .@"error" => if (alive) error.ExternalReference else error.StaleExternalReference,
        .defer_resolution => error.DeferredResolutionUnsupported,
    };
}

/// Links an instance entity to its parent in the same instance, or, when `parent` is null, a prefab root to
/// `opts.root_parent` under `opts.external_refs`. The link goes through `linkOf(opts)`, which is `graphLink` by default,
/// so the edge is the World's `ChildOf` relation. Errors are those of the link function and of `linksToRootParent`.
pub fn linkChild(opts: InstantiateOptions, world: *engine.World, child: engine.EntityHandle, parent: ?engine.EntityHandle) anyerror!void {
    if (parent) |p| return linkOf(opts)(opts.link_ctx, world, child, p);
    if (try linksToRootParent(world, opts)) try linkOf(opts)(opts.link_ctx, world, child, opts.root_parent.?);
}

/// True when linking `entities` under `opts` creates any edge: an entity with a parent, or a root under `root_parent`.
/// Streaming uses it to skip the link phase of a plan with nothing to link, when no custom link is set.
pub fn hasLinks(entities: []const PreparedEntity, opts: InstantiateOptions) bool {
    for (entities) |pe| if (pe.parent != null) return true;
    return opts.root_parent != null and hasRoot(entities);
}

/// Applies a plan to `world`: registers component types, spawns and fills every entity, then links
/// the hierarchy through `linkChild`. External references are decided before the first spawn. Any failure despawns what
/// was created, leaving the world unchanged.
pub fn commit(
    allocator: std.mem.Allocator,
    world: *engine.World,
    plan: *const Prepared,
    opts: InstantiateOptions,
) !Instance {
    // A prefab has no loader that owns a pending list, so a deferred external parent is refused before any change.
    if (opts.external_refs == .defer_resolution) return error.DeferredResolutionUnsupported;
    // Register every component type up front: the only step that can add pools.
    for (plan.entities) |pe| {
        for (pe.components) |c| {
            _ = try world.registerComponentDesc(.{ .name = c.name, .size = c.size, .alignment = 16, .schema_version = 1 });
        }
    }
    // A rejected external parent must change nothing, so it is checked before anything is spawned.
    if (hasRoot(plan.entities)) _ = try linksToRootParent(world, opts);

    const handles = try allocator.alloc(engine.EntityHandle, plan.entities.len);
    errdefer allocator.free(handles);
    var spawned: usize = 0;
    errdefer for (handles[0..spawned]) |h| {
        _ = world.despawn(h) catch {};
    };
    for (plan.entities, 0..) |pe, i| {
        handles[i] = try world.spawn();
        spawned += 1;
        for (pe.components) |c| {
            const tid = try world.registerComponentDesc(.{ .name = c.name, .size = c.size, .alignment = 16, .schema_version = 1 });
            try world.setRaw(handles[i], tid, c.bytes);
        }
    }

    for (plan.entities, 0..) |pe, i| {
        const parent: ?engine.EntityHandle = if (pe.parent) |p| handles[p] else null;
        try linkChild(opts, world, handles[i], parent);
    }
    return .{ .allocator = allocator, .handles = handles };
}

/// Instantiates `prefab` into `world` (`prepare` + `commit`). Component types must be registered in
/// `types`; older stored versions are migrated to the latest registered version first. Nested
/// prefabs need `opts.resolver`. On error the world has no entities from this call.
pub fn instantiate(
    allocator: std.mem.Allocator,
    world: *engine.World,
    types: *const engine.TypeRegistry,
    prefab: *const Prefab,
    opts: InstantiateOptions,
) !Instance {
    var plan = try prepare(allocator, types, prefab, opts);
    defer plan.deinit();
    return commit(allocator, world, &plan, opts);
}

/// Replaces a live instance with a freshly instantiated one (hot reload of an edited prefab).
/// The new instance is built and fully validated first; only then are the old entities despawned,
/// so any failure leaves `old` untouched and running. On success `old` is consumed (its handles
/// are freed) and the new `Instance` is returned.
pub fn reinstantiate(
    allocator: std.mem.Allocator,
    world: *engine.World,
    types: *const engine.TypeRegistry,
    prefab: *const Prefab,
    old: *Instance,
    opts: InstantiateOptions,
) !Instance {
    const fresh = try instantiate(allocator, world, types, prefab, opts);
    for (old.handles) |h| _ = world.despawn(h) catch {};
    old.deinit();
    old.handles = &.{};
    return fresh;
}

/// Named prefab store registered as a resource by `module()` (`engine.prefab/1`).
pub const PrefabLibrary = struct {
    allocator: std.mem.Allocator,
    prefabs: std.StringHashMapUnmanaged(*Prefab) = .empty,

    pub fn init(allocator: std.mem.Allocator) PrefabLibrary {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *PrefabLibrary) void {
        var it = self.prefabs.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.*.deinit();
            self.allocator.destroy(e.value_ptr.*);
        }
        self.prefabs.deinit(self.allocator);
    }

    /// Stores `prefab` under `name` (taking ownership); replaces any previous prefab of that name.
    pub fn put(self: *PrefabLibrary, name: []const u8, prefab: Prefab) !void {
        const owned = try self.allocator.create(Prefab);
        errdefer self.allocator.destroy(owned);
        owned.* = prefab;
        const key = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(key);
        try self.prefabs.ensureUnusedCapacity(self.allocator, 1);
        if (self.prefabs.fetchRemove(name)) |old| {
            self.allocator.free(old.key);
            old.value.deinit();
            self.allocator.destroy(old.value);
        }
        self.prefabs.putAssumeCapacity(key, owned);
    }

    pub fn get(self: *const PrefabLibrary, name: []const u8) ?*const Prefab {
        return self.prefabs.get(name);
    }

    fn lookupThunk(ctx: ?*anyopaque, name: []const u8) ?*const Prefab {
        const lib: *const PrefabLibrary = @ptrCast(@alignCast(ctx.?));
        return lib.get(name);
    }

    /// Resolver that looks nested prefabs up in this library (the library must outlive its use).
    pub fn resolver(self: *const PrefabLibrary) Resolver {
        return .{ .ctx = @constCast(self), .lookup = lookupThunk };
    }
};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(PrefabLibrary, PrefabLibrary.init(app.allocator));
    const lib = app.resources.get(PrefabLibrary).?;
    try app.services.register(.{
        .capability = "engine.prefab",
        .major_version = 1,
        .provider_id = "official.prefab.default",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = lib,
        .api_size = @sizeOf(PrefabLibrary),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(PrefabLibrary);
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.prefab",
            .version = "0.2.0",
            .provides_capabilities = &.{"engine.prefab/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
