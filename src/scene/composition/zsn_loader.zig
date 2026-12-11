//! ZSN asset loader (A06.5): makes `.zsn` scene files loadable through an `AssetService`.
//!
//! The loader registers through `AssetService.registerLoader`, not `registerImporter`. An importer receives only the
//! bytes and returns one artifact, so it can reach neither the component catalog that a ZSN parse needs nor report
//! dependencies or sub-assets. The loader receives an `AssetLoadContext`, which provides all three.
//!
//! A `.zsn` asset holds:
//! - the file itself, as the primary bytes of kind `source_kind`;
//! - one typed `Definition` sub-asset per scene, labelled by the scene name, so `project://scenes/enemy.zsn#Enemy`
//!   yields the `Enemy` scene (grammar v1 has exactly one scene per document);
//! - the asset dependencies that the scene names (`@asset("...")`) and source documents named by v2 `include`,
//!   loaded through the host. The service's dependency graph tracks them, and a dependency that cannot load fails
//!   the whole load.
//!
//! A failed load publishes nothing. The service rolls back the sub-assets, the dependency handles and the primary bytes.
//! Template references are not loaded here: the catalog resolves them when the scene is lowered.

const std = @import("std");
const assets = @import("assets");
const definition = @import("definition.zig");
const binding = @import("binding.zig");
const zsn = @import("zsn.zig");

const Definition = definition.Definition;

/// File extension claimed by the loader.
pub const extension = ".zsn";
/// Id of the registered loader, shown in diagnostics.
pub const loader_id = "zengy.zsn";
/// Kind string of the primary asset, which holds the file's bytes.
pub const source_kind = "zengy.zsn.source";
/// Kind string of every named scene sub-asset.
pub const scene_kind = "zengy.scene.composition";

/// One scene that a document includes from another document.
pub const Include = struct {
    /// Asset URI of the included scene, with its `#label`.
    uri: []const u8,
};

/// A parsed document before it is published.
pub const ParsedSource = struct {
    /// The scene of the document. The caller owns it and releases it with `deinit`.
    definition: Definition,
    /// References used by `include` statements, borrowed from the definition arena until `definition` is released.
    includes: []const Include = &.{},
};

/// Parses one ZSN document into its canonical scene. `catalog` decides which component and relation kinds exist and how
/// their values normalize, exactly as `zsn.parse` does. `name` appears in diagnostics. Errors: every error of `zsn.parse`.
pub fn parseSource(
    allocator: std.mem.Allocator,
    source: []const u8,
    catalog: *const binding.Catalog,
    name: []const u8,
) zsn.ParseError!ParsedSource {
    return parseSourceWithResolver(allocator, source, catalog, name, null);
}

/// Parses a ZSN document with an optional resolver. The loader passes a resolver backed by its asset host; callers
/// that provide no resolver retain `zsn.parse`'s `NoIncludeResolver` behavior. Include references are copied into
/// the returned definition's arena. Errors: every error of `zsn.parse`, including `NoIncludeResolver`.
pub fn parseSourceWithResolver(
    allocator: std.mem.Allocator,
    source: []const u8,
    catalog: *const binding.Catalog,
    name: []const u8,
    resolver: ?zsn.Resolver,
) zsn.ParseError!ParsedSource {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var state: ResolveState = .{ .allocator = scratch.allocator(), .inner = resolver };
    var scene = zsn.parse(allocator, source, catalog, .{
        .source_name = name,
        .resolver = if (resolver != null) .{
            .context = &state,
            .resolve = resolveAndRecord,
            .resolve_document = resolveAndRecordDocument,
        } else null,
    }, null) catch |err| {
        if (state.out_of_memory) return error.OutOfMemory;
        return err;
    };
    errdefer scene.deinit();
    const include_arena = scene.arena.allocator();
    const includes = try include_arena.alloc(Include, state.references.items.len);
    for (state.references.items, includes) |reference, *include| {
        include.* = .{ .uri = try include_arena.dupe(u8, reference) };
    }
    return .{ .definition = scene, .includes = includes };
}

const ResolveState = struct {
    allocator: std.mem.Allocator,
    inner: ?zsn.Resolver,
    references: std.ArrayList([]const u8) = .empty,
    out_of_memory: bool = false,
};

fn resolveAndRecord(context: ?*anyopaque, reference: []const u8) zsn.ResolveError![]const u8 {
    return (try resolveAndRecordDocument(context, reference)).text;
}

fn resolveAndRecordDocument(context: ?*anyopaque, reference: []const u8) zsn.ResolveError!zsn.ResolvedDocument {
    const state: *ResolveState = if (context) |raw| @ptrCast(@alignCast(raw)) else return error.Unreadable;
    const inner = state.inner orelse return error.NotFound;
    const resolved: zsn.ResolvedDocument = if (inner.resolve_document) |resolve_document|
        try resolve_document(inner.context, reference)
    else blk: {
        const hash_at = std.mem.indexOfScalar(u8, reference, '#') orelse reference.len;
        break :blk .{ .uri = reference[0..hash_at], .text = try inner.resolve(inner.context, reference) };
    };
    const copy = state.allocator.dupe(u8, reference) catch {
        state.out_of_memory = true;
        return error.Unreadable;
    };
    state.references.append(state.allocator, copy) catch {
        state.out_of_memory = true;
        return error.Unreadable;
    };
    return resolved;
}

const vtable: assets.AssetLoaderVTable = .{ .load = load };

/// Registers the `.zsn` loader with `service`. `catalog` is read on every load, so it must outlive the registration:
/// unregister the loader (`AssetService.unregisterLoadersByOwner(owner_id)`) before the catalog is destroyed.
pub fn register(service: *assets.AssetService, catalog: *const binding.Catalog, owner_id: u64) !void {
    try service.registerLoader(.{
        .id = loader_id,
        .extension = extension,
        .owner_id = owner_id,
        .vtable = &vtable,
        .context = @constCast(catalog),
    });
}

fn load(ctx: *assets.AssetLoadContext, source: []const u8) anyerror!void {
    const raw = ctx.loader_context orelse return error.MissingCatalog;
    const catalog: *const binding.Catalog = @ptrCast(@alignCast(raw));
    var resolve_state = AssetResolveState{ .ctx = ctx };
    var parsed = parseSourceWithResolver(ctx.allocator, source, catalog, ctx.uri, .{
        .context = &resolve_state,
        .resolve = resolveAssetInclude,
    }) catch |err| {
        if (resolve_state.out_of_memory) return error.OutOfMemory;
        return err;
    };
    errdefer parsed.definition.deinit();
    for (parsed.definition.asset_dependencies) |dependency| _ = try ctx.loadDependency(dependency.uri);
    try ctx.setPrimaryBytes(source_kind, source);
    // Last step: on success the context owns the scene and releases it on rollback. A failure before this point
    // releases the scene through `errdefer`, and nothing that can fail follows it.
    _ = try ctx.addTypedSubAssetValue(Definition, parsed.definition.name, scene_kind, parsed.definition);
}

const AssetResolveState = struct {
    ctx: *assets.AssetLoadContext,
    out_of_memory: bool = false,
};

fn resolveAssetInclude(context: ?*anyopaque, reference: []const u8) zsn.ResolveError![]const u8 {
    const state: *AssetResolveState = if (context) |raw| @ptrCast(@alignCast(raw)) else return error.Unreadable;
    const hash = std.mem.lastIndexOfScalar(u8, reference, '#') orelse return error.NotFound;
    if (hash == 0) return error.NotFound;
    const uri = state.ctx.resolveRelativeUri(state.ctx.temp_allocator, reference[0..hash]) catch |err| {
        if (err == error.OutOfMemory) state.out_of_memory = true;
        return error.NotFound;
    };
    const dependency = state.ctx.loadDependency(uri) catch |err| {
        if (err == error.OutOfMemory) state.out_of_memory = true;
        return error.NotFound;
    };
    return state.ctx.getDependencyBytes(dependency) orelse error.Unreadable;
}
