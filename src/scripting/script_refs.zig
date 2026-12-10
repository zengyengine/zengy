//! Script handles for assets and scene nodes (`scripting/script_refs`, A09 references and handles).
//!
//! Neither handle carries a pointer. Each call revalidates the handle against the service that owns it,
//! so a stale handle fails with `stale_reference` instead of reaching freed memory:
//! - `engine.AssetRef` is a record with one field, `id`: the generational `AssetHandle` of a loaded asset.
//!   It is volatile, like `TypedAssetHandle`. It stops resolving once its asset is unloaded or reloaded, and
//!   the script then loads the URI again. Assets have no GUID; their identity is the normalized URI.
//!   Holding the value does not retain the asset.
//! - `engine.SceneNode` is a record with one field, `guid`: the persistent `EntityGuid` of a world entity,
//!   written as 32 lowercase hex digits. A GUID survives save and restore, so a script can keep the node and
//!   resolve it later. Resolving a node whose entity is no longer alive fails with `stale_reference`.
//!
//! Every function here is registered by the built-in `engine` owner (see `script_api_builtin.zig`). Adding
//! a handle type never changes an existing registry call.

const std = @import("std");
const engine = @import("engine");
const assets = @import("assets");
const api = @import("script_api.zig");

const AssetHandle = assets.AssetHandle;

pub const asset_ref_record: api.RecordDesc = .{
    .namespace = "engine",
    .name = "AssetRef",
    .fields = &.{.{ .name = "id", .type = .int, .doc = "Packed generational handle of a loaded asset." }},
    .doc = "Volatile reference to a loaded asset. Stale after the asset is unloaded or reloaded.",
};

pub const scene_node_record: api.RecordDesc = .{
    .namespace = "engine",
    .name = "SceneNode",
    .fields = &.{.{ .name = "guid", .type = .string, .doc = "Persistent entity GUID as 32 lowercase hex digits." }},
    .doc = "Stable reference to an entity by its persistent GUID.",
};

const asset_ref_type: api.TypeDesc = .{ .record = &asset_ref_record };
const scene_node_type: api.TypeDesc = .{ .record = &scene_node_record };
const optional_asset_ref: api.TypeDesc = .{ .optional = &asset_ref_type };

fn p(name: []const u8, t: api.TypeDesc) api.ParamDesc {
    return .{ .name = name, .type = t };
}

// ------------------------------------------------------------------ asset references

/// Packs a handle into the `id` field. The bits are opaque to scripts.
fn assetRefValue(ctx: *api.CallContext, handle: AssetHandle) api.HandlerError!api.Value {
    const fields = ctx.arena.alloc(api.Value, 1) catch return error.OutOfMemory;
    const raw: u64 = @bitCast(handle);
    fields[0] = .{ .int = @bitCast(raw) };
    return .{ .record = fields };
}

fn handleOf(ref: api.Value) AssetHandle {
    const raw: u64 = @bitCast(ref.record[0].int);
    return @bitCast(raw);
}

fn assetService(ctx: *api.CallContext) api.HandlerError!*assets.AssetService {
    return ctx.app.resources.get(assets.AssetService) orelse
        return ctx.fail(.capability_unavailable, "the asset service is not installed", .{});
}

/// Returns the handle of a reference that still names a loaded asset, or `stale_reference`.
fn liveAsset(ctx: *api.CallContext, service: *const assets.AssetService, ref: api.Value) api.HandlerError!AssetHandle {
    const handle = handleOf(ref);
    if (service.getLoadState(handle) == null) {
        return ctx.fail(.stale_reference, "asset reference is stale: its asset was unloaded or reloaded", .{});
    }
    return handle;
}

/// Maps a URI failure to the reference error scripts receive. Loader failures keep their name.
fn uriFailure(ctx: *api.CallContext, uri: []const u8, err: anyerror) api.HandlerError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.AssetNotFound, error.AssetSourceNotFound, error.SubAssetNotFound, error.InvalidAssetUri, error.PathTraversalRejected => ctx.fail(.unknown_reference, "no asset at '{s}': {s}", .{ uri, @errorName(err) }),
        else => ctx.fail(.handler_failed, "asset '{s}' failed to load: {s}", .{ uri, @errorName(err) }),
    };
}

fn assetLoad(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const service = try assetService(ctx);
    const uri = args[0].string;
    const handle = service.loadUri(uri) catch |err| return uriFailure(ctx, uri, err);
    return assetRefValue(ctx, handle);
}

fn assetFind(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const service = try assetService(ctx);
    const uri = args[0].string;
    const found = service.findByUri(uri) catch |err| return uriFailure(ctx, uri, err);
    const handle = found orelse return .nil;
    return assetRefValue(ctx, handle);
}

fn assetUri(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const service = try assetService(ctx);
    const handle = try liveAsset(ctx, service, args[0]);
    const uri = service.assets.items[handle.index].uri;
    return .{ .string = ctx.arena.dupe(u8, uri) catch return error.OutOfMemory };
}

fn assetState(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const service = try assetService(ctx);
    const handle = try liveAsset(ctx, service, args[0]);
    const state = service.getLoadState(handle) orelse
        return ctx.fail(.stale_reference, "asset reference is stale: its asset was unloaded or reloaded", .{});
    return .{ .string = @tagName(state) };
}

// ------------------------------------------------------------------ scene nodes

const guid_hex_digits = 32;

fn sceneNodeValue(ctx: *api.CallContext, text: []const u8) api.HandlerError!api.Value {
    const fields = ctx.arena.alloc(api.Value, 1) catch return error.OutOfMemory;
    fields[0] = .{ .string = text };
    return .{ .record = fields };
}

fn sceneNode(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const entity = engine.EntityHandle.fromU64(args[0].entity);
    const guid = ctx.app.world.getGuid(entity) orelse
        return ctx.fail(.handler_failed, "entity has no persistent GUID", .{});
    const text = std.fmt.allocPrint(ctx.arena, "{x:0>32}", .{guid}) catch return error.OutOfMemory;
    return sceneNodeValue(ctx, text);
}

fn sceneResolve(ctx: *api.CallContext, args: []const api.Value) api.HandlerError!api.Value {
    const text = args[0].record[0].string;
    if (text.len != guid_hex_digits) return ctx.fail(.unknown_reference, "scene node '{s}' is not a 32-digit GUID", .{text});
    const guid = std.fmt.parseInt(engine.EntityGuid, text, 16) catch
        return ctx.fail(.unknown_reference, "scene node '{s}' is not a hexadecimal GUID", .{text});
    if (guid == 0) return ctx.fail(.unknown_reference, "scene node GUID zero is never assigned", .{});

    // A linear scan over the alive slots: the world keeps no GUID index. Entities always carry a GUID.
    const world = &ctx.app.world;
    for (world.alive_flags.items, 0..) |alive, index| {
        if (!alive) continue;
        const handle = engine.EntityHandle{ .index = @intCast(index), .generation = world.generations.items[index] };
        if (world.getGuid(handle) == guid) return .{ .entity = handle.toU64() };
    }
    return ctx.fail(.stale_reference, "scene node {s} is not alive: its entity was destroyed or is not loaded", .{text});
}

// ------------------------------------------------------------------ registration

const functions = [_]api.FunctionDesc{
    .{ .namespace = "engine", .name = "asset_load", .doc = "Loads a URI (or returns the loaded asset) and returns a volatile asset reference.", .params = &.{p("uri", .string)}, .returns = asset_ref_type, .access = .write, .handler = assetLoad },
    .{ .namespace = "engine", .name = "asset_find", .doc = "Returns a reference to an asset that is already loaded, or nil. Does not load.", .params = &.{p("uri", .string)}, .returns = optional_asset_ref, .handler = assetFind },
    .{ .namespace = "engine", .name = "asset_uri", .doc = "Normalized URI of the asset a reference names.", .params = &.{p("asset", asset_ref_type)}, .returns = .string, .handler = assetUri },
    .{ .namespace = "engine", .name = "asset_state", .doc = "Load state of the asset a reference names: requested, loading, ready, failed and so on.", .params = &.{p("asset", asset_ref_type)}, .returns = .string, .handler = assetState },
    .{ .namespace = "engine", .name = "scene_node", .doc = "Stable reference to a live entity, by its persistent GUID.", .params = &.{p("entity", .entity)}, .returns = scene_node_type, .handler = sceneNode },
    .{ .namespace = "engine", .name = "scene_resolve", .doc = "Returns the live entity of a scene node. Fails with stale_reference when that entity is gone.", .params = &.{p("node", scene_node_type)}, .returns = .entity, .handler = sceneResolve },
};

/// Registers the handle records and functions under `owner_id`. Called by the built-in module.
pub fn register(registry: *api.ApiRegistry, owner_id: u64) api.RegisterError!void {
    try registry.register(owner_id, .{
        .records = &.{ &asset_ref_record, &scene_node_record },
        .functions = &functions,
    });
}
