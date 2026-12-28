//! Optional 2D Scene & Transform Graph Package (`official.scene`).
//!
//! Provides 2D spatial hierarchy (`Transform2D`, `Parent`), automatic transform
//! propagation during `.post_update`, and headless scene snapshot/restore
//! (`SceneSnapshot`) without any dependency on editor or GPU modules.

const std = @import("std");
const engine = @import("engine");

/// Stable module owner identifier used when registering scene services and systems.
pub const MODULE_OWNER_ID: u64 = 2007;

/// Parent/child index and reparenting operations (see `graph.zig`).
pub const graph = @import("graph.zig");

/// `LocalTransform2D/3D` + `GlobalTransform2D/3D` with incremental propagation (see `incremental.zig`).
pub const incremental = @import("incremental.zig");

/// glTF metadata, editable placement documents, reimport reports, and placement undo/redo.
pub const authoring = @import("authoring.zig");

/// Scene composition IR (A06): builder, patches, validation, fingerprint and lowering into a World.
pub const composition = @import("composition/composition.zig");

/// Reports the entities of a spawned scene as ready, children first (see `ready.zig`).
pub const ready = @import("ready.zig");

/// Skeletal skinning components and joint matrix palette computation (see `skin.zig`).
pub const skin = @import("skin.zig");

/// Local and computed world-space 2D transform component.
pub const Transform2D = struct {
    x: f32 = 0,
    y: f32 = 0,
    rotation_rad: f32 = 0,
    scale_x: f32 = 1,
    scale_y: f32 = 1,
    world_x: f32 = 0,
    world_y: f32 = 0,
    world_rotation_rad: f32 = 0,
    world_scale_x: f32 = 1,
    world_scale_y: f32 = 1,
};

/// Read-only view of a scene parent link (`graph.parentView`). It is not a component: the link is the `graph.ChildOf`
/// edge of the World's relation registry, so it is changed only through `graph.reparent` and removed with its endpoints.
pub const Parent = struct {
    entity: engine.EntityHandle,
};

/// Optional human-readable entity name used by scene/glTF hierarchies and animation target binding.
pub const Name = struct {
    value: []const u8,
};

/// Serializable snapshot of a single entity's 2D transform and optional parent GUID.
pub const SceneEntityRecord = struct {
    guid: engine.EntityGuid,
    transform: Transform2D,
    parent_guid: ?engine.EntityGuid = null,
};

/// Portable scene snapshot that can be saved/restored across Worlds.
pub const SceneSnapshot = struct {
    allocator: std.mem.Allocator,
    records: std.ArrayList(SceneEntityRecord),

    /// Initializes an empty `SceneSnapshot` backed by `allocator`.
    pub fn init(allocator: std.mem.Allocator) SceneSnapshot {
        return .{
            .allocator = allocator,
            .records = .empty,
        };
    }

    /// Releases the snapshot's entity record buffer.
    pub fn deinit(self: *SceneSnapshot) void {
        self.records.deinit(self.allocator);
    }

    /// Captures all entities carrying `Transform2D` and their `Parent` relationships from `world`.
    pub fn capture(allocator: std.mem.Allocator, world: *engine.World) !SceneSnapshot {
        var snap = SceneSnapshot.init(allocator);
        errdefer snap.deinit();

        var q = try world.query(.{ .read = .{Transform2D} });
        defer q.deinit();

        while (q.next()) |row| {
            const guid = world.getGuid(row.entity) orelse 0;
            const parent_guid: ?engine.EntityGuid = if (graph.parentView(world, row.entity)) |p|
                world.getGuid(p.entity)
            else
                null;
            try snap.records.append(allocator, .{
                .guid = guid,
                .transform = row.read(Transform2D).*,
                .parent_guid = parent_guid,
            });
        }
        return snap;
    }

    /// Restores captured entities, persistent GUIDs, transforms, and the parent hierarchy into `target_world`, which
    /// must be a world whose entities this call may create. Parent links are made with `graph.reparent`.
    /// A parent outside the snapshot is dropped, as `ExternalRefPolicy.clear` does; `restoreWithPolicy` chooses another
    /// treatment. Returns the number of restored entities.
    pub fn restore(self: *const SceneSnapshot, target_world: *engine.World) !usize {
        var load = try self.restoreWithPolicy(target_world, .{ .external_refs = .clear });
        defer load.deinit();
        return load.restored;
    }

    /// Restores like `restore`, with `opts.external_refs` deciding every parent link whose parent GUID is not in the
    /// snapshot. Links inside the snapshot always resolve through the snapshot's GUIDs. Every policy decision and every
    /// validation is made before any entity is created, so those failures leave `target_world` unchanged. An allocation
    /// failure while the entities are created or linked despawns the entities it made:
    ///
    /// - `.keep_external`: the parent must already be alive in `target_world` under that GUID, and the link is kept.
    ///   Otherwise the call fails with `error.UnresolvedExternalReference`.
    /// - `.clear`: the link is dropped and counted in `RestoreLoad.cleared`.
    /// - `.error`: the call fails with `error.ExternalReference`, even when the parent is alive in `target_world`.
    /// - `.defer_resolution`: a parent that is alive is linked at once. Otherwise the link is recorded in the returned
    ///   `RestoreLoad`, and `RestoreLoad.resolvePending` connects it once an entity with that GUID exists.
    ///
    /// Before any change the call also fails with `error.InvalidEntityGuid` (a zero GUID), `error.DuplicateEntityGuid`
    /// (a GUID repeated in the snapshot or already alive in `target_world`) and `error.HierarchyCycle` (a parent chain
    /// that loops, or a self-parent). The caller finishes the returned `RestoreLoad` with `finish` and frees it with `deinit`.
    pub fn restoreWithPolicy(self: *const SceneSnapshot, target_world: *engine.World, opts: RestoreOptions) !RestoreLoad {
        const records = self.records.items;
        var load = RestoreLoad{ .allocator = self.allocator, .restored = 0, .cleared = 0, .pending = .empty };
        errdefer load.deinit();

        // Pass 1 reads the snapshot and the target world. Nothing in the target world changes yet.
        var index_of = std.AutoHashMapUnmanaged(engine.EntityGuid, usize).empty;
        defer index_of.deinit(self.allocator);
        try index_of.ensureTotalCapacity(self.allocator, @intCast(records.len));
        for (records, 0..) |rec, index| {
            if (rec.guid == 0) return error.InvalidEntityGuid;
            const entry = index_of.getOrPutAssumeCapacity(rec.guid);
            if (entry.found_existing) return error.DuplicateEntityGuid;
            entry.value_ptr.* = index;
        }
        var resident = std.AutoHashMapUnmanaged(engine.EntityGuid, engine.EntityHandle).empty;
        defer resident.deinit(self.allocator);
        try collectResident(target_world, self.allocator, &resident);
        for (records) |rec| {
            if (resident.contains(rec.guid)) return error.DuplicateEntityGuid;
        }

        // Pass 2 decides every parent link. Only the loader's own pending list can change here, and only by allocation.
        const internal_parent = try self.allocator.alloc(?usize, records.len);
        defer self.allocator.free(internal_parent);
        const resident_parent = try self.allocator.alloc(?engine.EntityHandle, records.len);
        defer self.allocator.free(resident_parent);
        @memset(internal_parent, null);
        @memset(resident_parent, null);
        for (records, 0..) |rec, index| {
            const p_guid = rec.parent_guid orelse continue;
            if (p_guid == 0) return error.InvalidEntityGuid;
            if (index_of.get(p_guid)) |parent_index| {
                if (parent_index == index) return error.HierarchyCycle;
                internal_parent[index] = parent_index;
            } else if (resident.get(p_guid)) |alive_parent| {
                switch (opts.external_refs) {
                    .keep_external, .defer_resolution => resident_parent[index] = alive_parent,
                    .clear => load.cleared += 1,
                    .@"error" => return error.ExternalReference,
                }
            } else {
                switch (opts.external_refs) {
                    .keep_external => return error.UnresolvedExternalReference,
                    .clear => load.cleared += 1,
                    .@"error" => return error.ExternalReference,
                    .defer_resolution => try load.pending.append(self.allocator, .{ .child = rec.guid, .parent = p_guid }),
                }
            }
        }

        // A parent chain inside the snapshot must end at a root. Each record is walked once: `state` is 1 while a chain
        // is being walked and 2 once it is known to reach a root.
        const state = try self.allocator.alloc(u8, records.len);
        defer self.allocator.free(state);
        @memset(state, 0);
        for (0..records.len) |start| {
            var current: ?usize = start;
            while (current) |node| {
                if (state[node] == 2) break;
                if (state[node] == 1) return error.HierarchyCycle;
                state[node] = 1;
                current = internal_parent[node];
            }
            var done: ?usize = start;
            while (done) |node| {
                if (state[node] == 2) break;
                state[node] = 2;
                done = internal_parent[node];
            }
        }

        // Pass 3 creates the entities, then their GUIDs and links. A failure after the first spawn despawns them all,
        // and despawning an entity removes the links that were already made.
        _ = try target_world.registerComponent(Transform2D);
        const handles = try self.allocator.alloc(engine.EntityHandle, records.len);
        defer self.allocator.free(handles);
        var spawned: usize = 0;
        errdefer for (handles[0..spawned]) |h| {
            _ = target_world.despawn(h) catch {};
        };
        for (records, 0..) |rec, index| {
            handles[index] = try target_world.spawn();
            spawned += 1;
            try target_world.set(handles[index], Transform2D, rec.transform);
        }

        const guid_records = try self.allocator.alloc(engine.World.GuidRestoreRecord, records.len);
        defer self.allocator.free(guid_records);
        for (records, 0..) |rec, index| guid_records[index] = .{ .entity = handles[index], .guid = rec.guid };
        try target_world.restoreGuids(guid_records, null);

        for (0..records.len) |index| {
            const parent: ?engine.EntityHandle = if (internal_parent[index]) |p| handles[p] else resident_parent[index];
            if (parent) |p| try graph.reparent(target_world, handles[index], p, .{});
        }
        load.restored = records.len;
        return load;
    }
};

/// One parent link that `.defer_resolution` postponed. It names both ends by persistent GUID and holds no handle.
pub const PendingLink = struct {
    /// GUID of the restored child, whose entity the restore created.
    child: engine.EntityGuid,
    /// GUID of the parent, which did not exist when the link was deferred.
    parent: engine.EntityGuid,
};

/// Options of `SceneSnapshot.restoreWithPolicy`. The default `.error` rejects every parent outside the snapshot.
pub const RestoreOptions = struct {
    /// Treatment of a parent link whose parent GUID is outside the snapshot; see `SceneSnapshot.restoreWithPolicy`.
    external_refs: engine.ExternalRefPolicy = .@"error",
};

/// Loader context of one policy-aware scene restore. It owns the links that `.defer_resolution` postponed, so the
/// pending list belongs to the load that needs it, not to the World. Call `resolvePending` after more entities are
/// restored, then `finish` at the end of the load: `finish` fails with `error.UnresolvedDeferredReference` while a link
/// is still pending, so no link is dropped silently. Free the context with `deinit`.
pub const RestoreLoad = struct {
    /// Allocator of the snapshot the load came from; owns `pending`.
    allocator: std.mem.Allocator,
    /// Entities the restore created.
    restored: usize,
    /// Parent links dropped by `.clear` because their parent lies outside the snapshot.
    cleared: usize,
    /// Links that wait for their parent, in snapshot order. Read them through `pendingLinks`.
    pending: std.ArrayList(PendingLink),

    /// Frees the pending list. It does not report pending links: `finish` does.
    pub fn deinit(self: *RestoreLoad) void {
        self.pending.deinit(self.allocator);
    }

    /// The links that still wait for their parent, in snapshot order. Valid until the next `resolvePending` or `deinit`.
    pub fn pendingLinks(self: *const RestoreLoad) []const PendingLink {
        return self.pending.items;
    }

    /// Connects every pending link whose child and parent are both alive in `world`, with `graph.reparent`, and returns
    /// how many were connected. A link whose parent is still missing stays pending. If a connect fails, that link stays
    /// pending, the error is returned, and the links connected before it stay connected.
    pub fn resolvePending(self: *RestoreLoad, world: *engine.World) !usize {
        if (self.pending.items.len == 0) return 0;
        var resident = std.AutoHashMapUnmanaged(engine.EntityGuid, engine.EntityHandle).empty;
        defer resident.deinit(self.allocator);
        try collectResident(world, self.allocator, &resident);

        var resolved: usize = 0;
        var index: usize = 0;
        while (index < self.pending.items.len) {
            const link = self.pending.items[index];
            const child = resident.get(link.child) orelse {
                index += 1;
                continue;
            };
            const parent = resident.get(link.parent) orelse {
                index += 1;
                continue;
            };
            try graph.reparent(world, child, parent, .{});
            _ = self.pending.orderedRemove(index);
            resolved += 1;
        }
        return resolved;
    }

    /// Ends the load. Fails with `error.UnresolvedDeferredReference` while any link is still pending, so the caller sees
    /// the missing parents. The list is kept until `deinit`.
    pub fn finish(self: *const RestoreLoad) error{UnresolvedDeferredReference}!void {
        if (self.pending.items.len != 0) return error.UnresolvedDeferredReference;
    }
};

/// Maps the persistent GUID of every alive entity of `world` to its handle. Alive entities carry GUIDs, so a duplicate
/// GUID means a corrupt world and fails with `error.DuplicateEntityGuid`.
fn collectResident(
    world: *const engine.World,
    allocator: std.mem.Allocator,
    out: *std.AutoHashMapUnmanaged(engine.EntityGuid, engine.EntityHandle),
) !void {
    try out.ensureTotalCapacity(allocator, @intCast(world.entity_count));
    for (world.alive_flags.items, 0..) |alive, index| {
        if (!alive) continue;
        const handle = engine.EntityHandle{ .index = @intCast(index), .generation = world.generations.items[index] };
        const guid = world.getGuid(handle) orelse return error.MissingEntityGuid;
        const entry = try out.getOrPut(allocator, guid);
        if (entry.found_existing) return error.DuplicateEntityGuid;
        entry.value_ptr.* = handle;
    }
}

/// 2x3 affine matrix used for 2D transform composition, inversion, and decomposition.
pub const Mat2D = struct {
    // 2x3 affine matrix: [ a c tx ; b d ty ]
    a: f32,
    b: f32,
    c: f32,
    d: f32,
    tx: f32,
    ty: f32,

    /// The identity transform.
    pub const identity: Mat2D = .{ .a = 1, .b = 0, .c = 0, .d = 1, .tx = 0, .ty = 0 };

    /// Matrix of the *world-space* fields (`world_x`, `world_rotation_rad`, ...) of `t`.
    pub fn fromWorld(t: Transform2D) Mat2D {
        return fromTransform(.{
            .x = t.world_x,
            .y = t.world_y,
            .rotation_rad = t.world_rotation_rad,
            .scale_x = t.world_scale_x,
            .scale_y = t.world_scale_y,
        });
    }

    /// Returns the inverse, or null when the matrix is (near-)singular.
    pub fn inverse(m: Mat2D) ?Mat2D {
        const det = m.a * m.d - m.b * m.c;
        if (!std.math.isFinite(det) or @abs(det) < 1e-12) return null;
        const inv = 1.0 / det;
        const a = m.d * inv;
        const b = -m.b * inv;
        const c = -m.c * inv;
        const d = m.a * inv;
        return .{
            .a = a,
            .b = b,
            .c = c,
            .d = d,
            .tx = -(a * m.tx + c * m.ty),
            .ty = -(b * m.tx + d * m.ty),
        };
    }

    /// Decomposes into translation, rotation, and scale. Shear cannot be represented by
    /// `Transform2D` and is discarded (scale_y is taken from the determinant).
    pub fn decompose(m: Mat2D) Transform2D {
        const sx = std.math.hypot(m.a, m.b);
        const det = m.a * m.d - m.b * m.c;
        return .{
            .x = m.tx,
            .y = m.ty,
            .rotation_rad = std.math.atan2(m.b, m.a),
            .scale_x = sx,
            .scale_y = if (sx > 0) det / sx else 0,
        };
    }

    /// Matrix of the *local* fields (`x`, `y`, `rotation_rad`, `scale_*`) of `t`.
    pub fn fromTransform(t: Transform2D) Mat2D {
        const cos_r = @cos(t.rotation_rad);
        const sin_r = @sin(t.rotation_rad);
        return .{
            .a = cos_r * t.scale_x,
            .b = sin_r * t.scale_x,
            .c = -sin_r * t.scale_y,
            .d = cos_r * t.scale_y,
            .tx = t.x,
            .ty = t.y,
        };
    }

    /// Returns `parent_m * local_m` (apply `local_m` first, then `parent_m`).
    pub fn mul(parent_m: Mat2D, local_m: Mat2D) Mat2D {
        return .{
            .a = parent_m.a * local_m.a + parent_m.c * local_m.b,
            .b = parent_m.b * local_m.a + parent_m.d * local_m.b,
            .c = parent_m.a * local_m.c + parent_m.c * local_m.d,
            .d = parent_m.b * local_m.c + parent_m.d * local_m.d,
            .tx = parent_m.a * local_m.tx + parent_m.c * local_m.ty + parent_m.tx,
            .ty = parent_m.b * local_m.tx + parent_m.d * local_m.ty + parent_m.ty,
        };
    }
};

/// Resolved world-space state of one node during a propagation pass.
const Resolved = struct {
    m: Mat2D,
    rot: f32,
    sx: f32,
    sy: f32,
    /// True when the node's ancestor chain loops; such nodes fall back to local-only values.
    cyclic: bool,

    fn local(t: Transform2D, cyclic: bool) Resolved {
        return .{ .m = Mat2D.fromTransform(t), .rot = t.rotation_rad, .sx = t.scale_x, .sy = t.scale_y, .cyclic = cyclic };
    }

    fn compose(base: Resolved, t: Transform2D) Resolved {
        if (base.cyclic) return local(t, true);
        return .{
            .m = Mat2D.mul(base.m, Mat2D.fromTransform(t)),
            .rot = base.rot + t.rotation_rad,
            .sx = base.sx * t.scale_x,
            .sy = base.sy * t.scale_y,
            .cyclic = false,
        };
    }
};

const node_unvisited: u8 = 0;
const node_in_progress: u8 = 1;
const node_done: u8 = 2;

/// Propagates local `Transform2D` (translation, rotation, scale) through `Parent` chains.
///
/// Each node is resolved exactly once per pass (parents before children, memoized by entity
/// slot), so cost is O(N) instead of O(N x depth). Entities whose ancestor chain contains a
/// cycle fall back to their local values. Scratch buffers are allocated per pass.
pub fn propagateTransformsSystem(ctx: *engine.SystemContext) !void {
    const allocator = ctx.world.allocator;
    const slots = ctx.world.generations.items.len;

    const state = try allocator.alloc(u8, slots);
    defer allocator.free(state);
    @memset(state, node_unvisited);
    const resolved = try allocator.alloc(Resolved, slots);
    defer allocator.free(resolved);
    var stack: std.ArrayList(engine.EntityHandle) = .empty;
    defer stack.deinit(allocator);

    var q = try ctx.query(.{ .write = .{Transform2D} });
    defer q.deinit();

    while (q.next()) |row| {
        const t = row.write(Transform2D);
        if (state[row.entity.index] != node_done) {
            try resolveChain(ctx.world, row.entity, state, resolved, &stack, allocator);
        }
        const r = resolved[row.entity.index];
        t.world_x = r.m.tx;
        t.world_y = r.m.ty;
        t.world_rotation_rad = r.rot;
        t.world_scale_x = r.sx;
        t.world_scale_y = r.sy;
    }
}

/// Walks up from `start` to the nearest resolved ancestor (or root/cycle), then resolves the
/// walked nodes top-down.
fn resolveChain(
    world: *const engine.World,
    start: engine.EntityHandle,
    state: []u8,
    resolved: []Resolved,
    stack: *std.ArrayList(engine.EntityHandle),
    allocator: std.mem.Allocator,
) !void {
    stack.clearRetainingCapacity();
    var base: ?Resolved = null;
    var cyclic = false;
    var cur = start;
    while (true) {
        const idx = cur.index;
        if (state[idx] == node_done) {
            base = resolved[idx];
            break;
        }
        if (state[idx] == node_in_progress) {
            cyclic = true;
            break;
        }
        state[idx] = node_in_progress;
        try stack.append(allocator, cur);
        const parent = graph.parentView(world, cur) orelse break;
        // A parent without Transform2D acts as a root, matching previous behaviour.
        if (world.getConst(parent.entity, Transform2D) == null) break;
        cur = parent.entity;
    }

    while (stack.pop()) |h| {
        const t = world.getConst(h, Transform2D).?.*;
        const r = if (cyclic or (base != null and base.?.cyclic))
            Resolved.local(t, true)
        else if (base) |b|
            b.compose(t)
        else
            Resolved.local(t, false);
        resolved[h.index] = r;
        state[h.index] = node_done;
        base = r;
    }
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = try app.registerComponent(Transform2D);
    try incremental.install(app);
    _ = try app.registerComponent(skin.SkinnedMesh);
    _ = try app.registerComponent(skin.JointMatrices);
    try app.addSystem(.{
        .name = "scene.update_joint_matrices",
        .stage = .post_update,
        .after = &.{"scene.propagate_local_3d"},
        .reads = engine.access.components(.{ skin.SkinnedMesh, incremental.GlobalTransform3D }),
        .writes = engine.access.components(.{skin.JointMatrices}),
        .run = skin.updateJointMatricesSystem,
    });
    try app.addSystem(.{
        .name = "scene.propagate_transforms_2d",
        .stage = .post_update,
        .run = propagateTransformsSystem,
    });
}

/// Returns the `official.scene` `engine.Module` descriptor providing `"engine.scene.2d/1"`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.scene",
            .version = "0.3.0",
            .provides_capabilities = &.{"engine.scene.2d/1"},
        },
        .build = buildModule,
    };
}
