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
//! - the asset dependencies that the scene names (`@asset("...")`), loaded through the host. The service's dependency
//!   graph tracks them, and a dependency that cannot load fails the whole load.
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

/// One scene that a document includes from another document. `parseSource` never fills `ParsedSource.includes`:
/// it passes no include resolver to `zsn.parse`, so a version 2 `include` fails with `NoIncludeResolver`.
/// Deferred: resolving includes through the asset host. The host's dependency loads must run before the parse
/// can read the included text, which needs an AssetLoadContext change outside the A06 batch that added the syntax.
pub const Include = struct {
    /// Asset URI of the included scene, with its `#label`.
    uri: []const u8,
};

/// A parsed document before it is published.
pub const ParsedSource = struct {
    /// The scene of the document. The caller owns it and releases it with `deinit`.
    definition: Definition,
    /// Scenes the document includes. Borrowed from the parse: valid until `definition` is released. Always empty
    /// today, because the loader supplies no include resolver (see `Include`).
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
    const scene = try zsn.parse(allocator, source, catalog, .{ .source_name = name }, null);
    return .{ .definition = scene };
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
    var parsed = try parseSource(ctx.allocator, source, catalog, ctx.uri);
    errdefer parsed.definition.deinit();
    for (parsed.includes) |include| _ = try ctx.loadDependency(include.uri);
    for (parsed.definition.asset_dependencies) |dependency| _ = try ctx.loadDependency(dependency.uri);
    try ctx.setPrimaryBytes(source_kind, source);
    // Last step: on success the context owns the scene and releases it on rollback. A failure before this point
    // releases the scene through `errdefer`, and nothing that can fail follows it.
    _ = try ctx.addTypedSubAssetValue(Definition, parsed.definition.name, scene_kind, parsed.definition);
}
