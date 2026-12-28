//! Mirrors assets as entities, so systems can query assets and attach components to them.
//!
//! Each live asset of an `AssetService` gets one entity with an `AssetEntity` component. The service keeps owning the
//! asset: handles, leases and events work as before, and despawning the entity does not unload anything. Components that
//! systems add to the entity live until the asset is unloaded.
//!
//! `install(app)` keeps the mirror current at the start of each frame. Without an `App`, call `AssetEntities.sync`.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets.zig");

/// Component of the entity that stands for an asset. `AssetEntities.sync` writes it; treat it as read-only.
///
/// The World tracks its changes, so `.added = AssetEntity` finds new assets, and `.changed = AssetEntity` also finds
/// reloads and changes of state.
pub const AssetEntity = struct {
    handle: assets.AssetHandle,
    /// Goes up with each reload.
    version: u32,
    state: assets.AssetLoadState,
    gpu_state: assets.GpuResidencyState,
    /// Identifies the type of the decoded value. Zero for an asset of raw bytes. Compare it with `is`.
    type_id: u64,

    /// True when the asset holds a decoded `T`, so `AssetService.getTyped(T, handle)` returns it.
    pub fn is(self: *const AssetEntity, comptime T: type) bool {
        return self.type_id == assets.typeIdOf(T);
    }

    fn of(info: assets.AssetInfo) AssetEntity {
        return .{ .handle = info.handle, .version = info.version, .state = info.state, .gpu_state = info.gpu_state, .type_id = info.type_id };
    }
};

/// Links assets to their entities.
pub const AssetEntities = struct {
    allocator: std.mem.Allocator,
    /// Indexed like the slots of the service.
    mirrors: std.ArrayList(?Mirror) = .empty,

    const Mirror = struct { handle: assets.AssetHandle, entity: engine.EntityHandle };

    pub fn init(allocator: std.mem.Allocator) AssetEntities {
        return .{ .allocator = allocator };
    }

    /// Frees the links. The entities stay in the World.
    pub fn deinit(self: *AssetEntities) void {
        self.mirrors.deinit(self.allocator);
        self.* = undefined;
    }

    /// Spawns entities for new assets, updates the ones whose asset changed and despawns those whose asset is gone. An
    /// entity that something else despawned comes back. Visits every asset, and writes only what changed.
    ///
    /// Errors: those of `World.spawn`, `World.set` and `World.despawn`, such as `MutationDuringActiveQuery`. After an
    /// error the links are still valid, and the next call continues.
    pub fn sync(self: *AssetEntities, world: *engine.World, service: *const assets.AssetService) !void {
        try world.enableChangeTracking(AssetEntity);
        var next: usize = 0;
        var live = service.iterator();
        while (live.next()) |info| {
            const index: usize = info.handle.index;
            while (next < index and next < self.mirrors.items.len) : (next += 1) try self.drop(world, next);
            next = index + 1;
            if (index >= self.mirrors.items.len) try self.mirrors.appendNTimes(self.allocator, null, index + 1 - self.mirrors.items.len);

            const wanted: AssetEntity = .of(info);
            if (self.mirrors.items[index]) |mirror| {
                if (std.meta.eql(mirror.handle, info.handle)) {
                    if (world.getConst(mirror.entity, AssetEntity)) |current| {
                        if (!std.meta.eql(current.*, wanted)) try world.set(mirror.entity, AssetEntity, wanted);
                        continue;
                    }
                }
                // The slot holds another asset now, or the entity lost its component.
                try self.drop(world, index);
            }
            const entity = try world.spawn();
            errdefer _ = world.despawn(entity) catch false;
            try world.set(entity, AssetEntity, wanted);
            self.mirrors.items[index] = .{ .handle = info.handle, .entity = entity };
        }
        while (next < self.mirrors.items.len) : (next += 1) try self.drop(world, next);
    }

    fn drop(self: *AssetEntities, world: *engine.World, index: usize) !void {
        const mirror = self.mirrors.items[index] orelse return;
        if (world.isAlive(mirror.entity)) _ = try world.despawn(mirror.entity);
        self.mirrors.items[index] = null;
    }

    /// Entity of an asset, or null before the `sync` that follows its load.
    pub fn entityOf(self: *const AssetEntities, handle: assets.AssetHandle) ?engine.EntityHandle {
        if (handle.index >= self.mirrors.items.len) return null;
        const mirror = self.mirrors.items[handle.index] orelse return null;
        return if (std.meta.eql(mirror.handle, handle)) mirror.entity else null;
    }
};

/// Adds the `AssetEntities` resource and the `assets.sync_entities` system, which runs in `pre_update`. Call it
/// before `App.initialize`, or from the `build` of a plugin. A frame without an `AssetService` changes nothing.
pub fn install(app: *engine.App) !void {
    _ = try app.registerComponent(AssetEntity);
    try app.world.enableChangeTracking(AssetEntity);
    try app.resources.insert(AssetEntities, .init(app.allocator));
    try app.addSystem(.{
        .name = "assets.sync_entities",
        .stage = .pre_update,
        .thread_affinity = .main,
        .run = syncSystem,
    });
}

fn syncSystem(ctx: *engine.SystemContext) !void {
    const service = ctx.resources.get(assets.AssetService) orelse return;
    const mirror = ctx.resources.get(AssetEntities) orelse return;
    try mirror.sync(ctx.world, service);
}
