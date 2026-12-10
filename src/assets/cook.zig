//! Cook cache keys, reference diagnostics, versioned publishing and relocatable export (A05.4).
//!
//! - `cacheKey` folds the inputs of one cook into a 64-bit key. `AssetService.cookCacheKey` collects those inputs for
//!   a live asset: content hash, loader or importer id and version, processor id and version, import settings hash,
//!   and the keys of its dependencies, transitively.
//! - Invalidation follows from the keys. A dependency's key is an input of each dependent's key, so a change reaches
//!   every transitive dependent and no other asset. `AssetService.reloadAndInvalidate` bumps the same set.
//! - `resolve` walks the references declared by a set of documents from a root set. It reports a missing, wrong-typed,
//!   invalid or cyclic reference with the URI, the include chain (who referenced it) and the source span of the
//!   reference when the referencing document has one.
//! - `exportTree` writes every asset that `resolve` discovers under a relative path, and rewrites dependency URIs to
//!   those paths. It only reads assets that are already loaded. A failed reference, or a published file that would
//!   change without `overwrite`, refuses the export before anything is written.
//! - `planPublish`, `commitPublish` and `publish` write a file only when it is new, identical, or overwrite is set. A
//!   write goes through a temporary sibling and a rename, so a failed write keeps the previous file.
//! - `importTree` loads a tree written by `exportTree` into a service with no source, importer or loader. It refuses a
//!   file whose cache key differs from the manifest, so a stale file is never loaded silently.

const std = @import("std");
const assets = @import("assets.zig");

/// Domain tag mixed into every key. Bump it when the key encoding changes, so old keys never match new ones.
pub const key_domain: u32 = 1;

/// Identity and version of one pipeline stage: an importer, a loader, or a processor.
pub const StageVersion = struct {
    /// Registered id of the stage. Empty when no stage applies.
    id: []const u8 = "",
    /// Registered version of the stage. Zero when no stage applies.
    version: u32 = 0,
};

/// Cache key of one dependency: its canonical URI and its own cook cache key.
pub const DependencyKey = struct {
    uri: []const u8,
    key: u64,
};

/// Inputs of one cook. Every field is part of the key.
pub const CacheKeyInputs = struct {
    /// Hash of the raw source the asset was imported from.
    content_hash: u64,
    /// Importer or loader that produced the asset from its source.
    loader: StageVersion = .{},
    /// Processor that transformed the imported artifact, when one applies.
    processor: StageVersion = .{},
    /// Hash of the import settings the asset was loaded with, or 0 when there are none.
    settings_hash: u64 = 0,
    /// Dependencies with their keys. The order does not matter: `cacheKey` sorts a copy by URI, then key.
    dependencies: []const DependencyKey = &.{},
};

/// Returns the cook cache key of `inputs`. Equal inputs give equal keys in any dependency order. A change to any field,
/// to a dependency URI, or to a dependency key gives a different key, with overwhelming probability (the key is 64 bits).
/// Allocates only a sorted copy of the dependencies, which is freed before returning.
pub fn cacheKey(allocator: std.mem.Allocator, inputs: CacheKeyInputs) error{OutOfMemory}!u64 {
    const sorted = try allocator.dupe(DependencyKey, inputs.dependencies);
    defer allocator.free(sorted);
    std.mem.sort(DependencyKey, sorted, {}, dependencyLessThan);

    var hasher = std.hash.Wyhash.init(0);
    feedInt(&hasher, u32, key_domain);
    feedInt(&hasher, u64, inputs.content_hash);
    feedStage(&hasher, inputs.loader);
    feedStage(&hasher, inputs.processor);
    feedInt(&hasher, u64, inputs.settings_hash);
    feedInt(&hasher, u32, @intCast(sorted.len));
    for (sorted) |dep| {
        feedBytes(&hasher, dep.uri);
        feedInt(&hasher, u64, dep.key);
    }
    return hasher.final();
}

fn dependencyLessThan(_: void, lhs: DependencyKey, rhs: DependencyKey) bool {
    const order = std.mem.order(u8, lhs.uri, rhs.uri);
    if (order != .eq) return order == .lt;
    return lhs.key < rhs.key;
}

fn feedInt(hasher: *std.hash.Wyhash, comptime T: type, value: T) void {
    var buf: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &buf, value, .little);
    hasher.update(&buf);
}

/// Length-prefixed, so that the pairs `("ab", "c")` and `("a", "bc")` feed different bytes.
fn feedBytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    feedInt(hasher, u32, @intCast(bytes.len));
    hasher.update(bytes);
}

fn feedStage(hasher: *std.hash.Wyhash, stage: StageVersion) void {
    feedBytes(hasher, stage.id);
    feedInt(hasher, u32, stage.version);
}

/// Position of a reference in its referencing document. Lines and columns are 1-based.
pub const SourceSpan = struct {
    line: u32,
    column: u32 = 1,
};

/// One reference that a document makes to another asset.
pub const Reference = struct {
    /// URI of the referenced asset. It is normalized before lookup.
    uri: []const u8,
    /// Kind the referenced asset must have, or `null` to accept any kind.
    kind: ?[]const u8 = null,
    /// Where the reference is written in its document, when the document has source text.
    span: ?SourceSpan = null,
};

/// The references declared by one loaded asset. An asset with no entry declares no references.
pub const Document = struct {
    /// URI of the asset that declares the references. It is normalized before lookup.
    uri: []const u8,
    /// References in declaration order. The order fixes the walk, the diagnostics and the cooked dependency list.
    references: []const Reference,
};

/// A problem found while resolving references. Its strings are owned by the list that holds it.
pub const Diagnostic = struct {
    /// What went wrong.
    pub const Code = enum {
        /// A root or reference URI is not a valid asset URI.
        invalid_uri,
        /// The referenced asset is not loaded, or is not ready.
        missing,
        /// The referenced asset has a different kind than the reference requires.
        wrong_type,
        /// Following the reference would close a loop of references.
        cycle,
    };

    code: Code,
    /// Canonical URI of the failing target. For `invalid_uri`, the raw text that failed to parse.
    uri: []const u8,
    /// Kind the reference requires, for `wrong_type`.
    expected_kind: ?[]const u8 = null,
    /// Kind the target has, for `wrong_type`.
    actual_kind: ?[]const u8 = null,
    /// Canonical URIs from the root to the document that made the reference, root first. Empty for a root.
    chain: []const []const u8 = &.{},
    /// Position of the failing reference in its referencing document, when the document has source text.
    span: ?SourceSpan = null,
};

/// Frees the strings of every diagnostic in `diagnostics` and empties the list. `allocator` must be the one that
/// allocated them.
pub fn freeDiagnostics(allocator: std.mem.Allocator, diagnostics: *std.ArrayList(Diagnostic)) void {
    for (diagnostics.items) |d| {
        allocator.free(@constCast(d.uri));
        if (d.expected_kind) |k| allocator.free(@constCast(k));
        if (d.actual_kind) |k| allocator.free(@constCast(k));
        for (d.chain) |c| allocator.free(@constCast(c));
        allocator.free(@constCast(d.chain));
    }
    diagnostics.clearRetainingCapacity();
}

/// Writes a one-line description of `diagnostic`: its code, the URI, the kinds for `wrong_type`, the include chain and
/// the span. Example: `missing: "project://missing.png" (include chain: "project://root.tpl" -> "project://mid.tpl") at
/// line 4, column 5`. The caller frees the result with `allocator`.
pub fn describe(allocator: std.mem.Allocator, diagnostic: Diagnostic) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.print(allocator, "{s}: \"{s}\"", .{ @tagName(diagnostic.code), diagnostic.uri });
    if (diagnostic.expected_kind) |expected| {
        try out.print(allocator, " expected kind \"{s}\"", .{expected});
        if (diagnostic.actual_kind) |actual| try out.print(allocator, " but found \"{s}\"", .{actual});
    }
    for (diagnostic.chain, 0..) |uri, i| {
        try out.appendSlice(allocator, if (i == 0) " (include chain: \"" else " -> \"");
        try out.appendSlice(allocator, uri);
        try out.append(allocator, '"');
    }
    if (diagnostic.chain.len > 0) try out.append(allocator, ')');
    if (diagnostic.span) |span| try out.print(allocator, " at line {d}, column {d}", .{ span.line, span.column });
    return out.toOwnedSlice(allocator);
}

/// Errors reported by `resolve`. A bad reference is a diagnostic, not an error.
pub const ResolveError = error{OutOfMemory};

/// An asset that `resolve` found: loaded, ready, and reached from a root through declared references.
pub const Discovered = struct {
    /// Canonical URI, owned by the `Resolution`.
    uri: []const u8,
    /// Kind of the asset, owned by the `Resolution`.
    kind: []const u8,
    /// Handle of the asset. It is valid only while the service is not changed.
    handle: assets.AssetHandle,
};

/// Result of `resolve`: the discovered assets sorted by URI, and the diagnostics in walk order.
pub const Resolution = struct {
    allocator: std.mem.Allocator,
    discovered: std.ArrayList(Discovered) = .empty,
    diagnostics: std.ArrayList(Diagnostic) = .empty,

    /// Frees the discovered entries and the diagnostics.
    pub fn deinit(self: *Resolution) void {
        for (self.discovered.items) |d| {
            self.allocator.free(@constCast(d.uri));
            self.allocator.free(@constCast(d.kind));
        }
        self.discovered.deinit(self.allocator);
        freeDiagnostics(self.allocator, &self.diagnostics);
        self.diagnostics.deinit(self.allocator);
        self.* = undefined;
    }
};

/// Walks the references declared in `documents`, from each of `roots` in order, against the assets loaded in
/// `service`. Every loaded asset reached is discovered. Every reference that cannot be satisfied becomes a diagnostic
/// with its include chain and span, and the walk continues. Nothing is loaded, imported or fetched, and `service` is
/// not changed. The first document whose URI matches a target supplies its references.
/// Ownership: the caller calls `Resolution.deinit`. Errors: only `OutOfMemory`.
pub fn resolve(
    allocator: std.mem.Allocator,
    service: *const assets.AssetService,
    documents: []const Document,
    roots: []const []const u8,
) ResolveError!Resolution {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    var walk: Walk = .{
        .allocator = allocator,
        .arena = scratch.allocator(),
        .service = service,
        .documents = documents,
        .result = .{ .allocator = allocator },
    };
    errdefer walk.result.deinit();
    for (roots) |root| try walk.root(root);
    std.mem.sort(Discovered, walk.result.discovered.items, {}, discoveredLessThan);
    return walk.result;
}

fn discoveredLessThan(_: void, lhs: Discovered, rhs: Discovered) bool {
    return std.mem.lessThan(u8, lhs.uri, rhs.uri);
}

/// Depth-first walk state. Scratch memory comes from `arena`; diagnostics and discovered entries use `allocator`.
const Walk = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    service: *const assets.AssetService,
    documents: []const Document,
    result: Resolution,
    /// Visit state per canonical URI. A URI that is `visiting` is on the current chain.
    states: std.StringHashMapUnmanaged(VisitState) = .empty,
    /// Canonical URIs from the root to the document being walked, root first.
    chain: std.ArrayList([]const u8) = .empty,

    const VisitState = enum { visiting, done };

    fn root(self: *Walk, raw: []const u8) ResolveError!void {
        const canonical = assets.AssetUri.normalize(self.arena, raw) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.report(.invalid_uri, raw, null, null, null),
        };
        return self.follow(canonical, null, null);
    }

    fn reference(self: *Walk, ref: Reference) ResolveError!void {
        const canonical = assets.AssetUri.normalize(self.arena, ref.uri) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.report(.invalid_uri, ref.uri, null, null, ref.span),
        };
        return self.follow(canonical, ref.kind, ref.span);
    }

    /// Follows one reference to the canonical `uri`. `expected_kind` and `span` describe the reference, or are null for a root.
    fn follow(self: *Walk, uri: []const u8, expected_kind: ?[]const u8, span: ?SourceSpan) ResolveError!void {
        const looked_up = self.service.findByUri(uri) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return self.report(.invalid_uri, uri, null, null, span),
        };
        const found = looked_up orelse return self.report(.missing, uri, null, null, span);
        const load_state = self.service.getLoadState(found) orelse .failed;
        if (load_state != .ready) return self.report(.missing, uri, null, null, span);
        const actual_kind = self.service.kindOf(found) orelse return self.report(.missing, uri, null, null, span);

        if (expected_kind) |expected| {
            if (!std.mem.eql(u8, expected, actual_kind)) {
                return self.report(.wrong_type, uri, expected, actual_kind, span);
            }
        }
        if (self.states.get(uri)) |state| {
            switch (state) {
                .done => return,
                .visiting => return self.report(.cycle, uri, null, null, span),
            }
        }
        try self.enter(uri, found, actual_kind);
    }

    /// Marks `uri` as visiting, follows its declared references in order, then marks it done and discovers it.
    fn enter(self: *Walk, uri: []const u8, handle: assets.AssetHandle, kind: []const u8) ResolveError!void {
        try self.states.put(self.arena, uri, .visiting);
        try self.chain.append(self.arena, uri);
        const refs = try declarationsFor(self.arena, self.documents, uri);
        for (refs) |ref| try self.reference(ref);
        _ = self.chain.pop();
        try self.states.put(self.arena, uri, .done);

        const uri_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(uri_copy);
        const kind_copy = try self.allocator.dupe(u8, kind);
        errdefer self.allocator.free(kind_copy);
        try self.result.discovered.append(self.allocator, .{ .uri = uri_copy, .kind = kind_copy, .handle = handle });
    }

    fn report(
        self: *Walk,
        code: Diagnostic.Code,
        uri: []const u8,
        expected: ?[]const u8,
        actual: ?[]const u8,
        span: ?SourceSpan,
    ) ResolveError!void {
        try appendDiagnostic(self.allocator, &self.result.diagnostics, .{
            .code = code,
            .uri = uri,
            .expected_kind = expected,
            .actual_kind = actual,
            .chain = self.chain.items,
            .span = span,
        });
    }
};

/// Returns the references declared for the canonical `uri`. Allocates from `scratch` only to normalize document URIs.
fn declarationsFor(scratch: std.mem.Allocator, documents: []const Document, uri: []const u8) ResolveError![]const Reference {
    for (documents) |doc| {
        const canonical = assets.AssetUri.normalize(scratch, doc.uri) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (std.mem.eql(u8, canonical, uri)) return doc.references;
    }
    return &.{};
}

/// Appends a deep copy of `diagnostic` to `list`. On failure nothing is appended and nothing is leaked.
fn appendDiagnostic(allocator: std.mem.Allocator, list: *std.ArrayList(Diagnostic), diagnostic: Diagnostic) ResolveError!void {
    const uri_copy = try allocator.dupe(u8, diagnostic.uri);
    errdefer allocator.free(uri_copy);
    const expected_copy: ?[]const u8 = if (diagnostic.expected_kind) |e| try allocator.dupe(u8, e) else null;
    errdefer if (expected_copy) |e| allocator.free(@constCast(e));
    const actual_copy: ?[]const u8 = if (diagnostic.actual_kind) |a| try allocator.dupe(u8, a) else null;
    errdefer if (actual_copy) |a| allocator.free(@constCast(a));

    const chain_copy = try allocator.alloc([]const u8, diagnostic.chain.len);
    var copied: usize = 0;
    errdefer {
        for (chain_copy[0..copied]) |c| allocator.free(@constCast(c));
        allocator.free(chain_copy);
    }
    for (diagnostic.chain, 0..) |c, i| {
        chain_copy[i] = try allocator.dupe(u8, c);
        copied += 1;
    }

    try list.append(allocator, .{
        .code = diagnostic.code,
        .uri = uri_copy,
        .expected_kind = expected_copy,
        .actual_kind = actual_copy,
        .chain = chain_copy,
        .span = diagnostic.span,
    });
}

/// Options for `exportTree`.
pub const ExportOptions = struct {
    /// Replace a published file whose content would change. Without it, a changed file refuses the export.
    overwrite: bool = false,
    /// Receives the diagnostics of a refused export. Their strings are allocated with the export's allocator, and the
    /// caller frees them with `freeDiagnostics`. When null, the diagnostics are dropped.
    report: ?*std.ArrayList(Diagnostic) = null,
};

/// What `exportTree` did. `created`, `replaced` and `unchanged` count every published file, the manifest included.
pub const ExportSummary = struct {
    /// Number of cooked assets in the export, not counting the manifest.
    assets: usize = 0,
    created: usize = 0,
    replaced: usize = 0,
    unchanged: usize = 0,
};

/// Name of the manifest at the root of an export tree.
pub const manifest_name = "export.manifest";
/// First line of the manifest. The version is part of the line, so a layout change bumps it.
pub const manifest_header = "zengy-export 1";
/// Extension of every cooked asset file in an export tree.
pub const cooked_suffix = ".zast";

/// Exports the assets reachable from `roots` through `documents` as a relocatable tree under `out_dir`.
/// - Each discovered asset is cooked, with the `cookAsset` format, to `<scheme>/<path>.zast`.
/// - Its cooked dependency list holds the relative paths of the assets it references, in declaration order. The tree
///   therefore contains no absolute path and does not depend on where it is placed.
/// - `export.manifest` lists the roots and every asset with its cook cache key, in sorted order.
/// The export never loads, imports or fetches. It only reads assets that are already loaded. Every file is planned
/// before any is written, so a refused export leaves `out_dir` unchanged. The same input gives the same bytes.
/// Errors: `UnresolvedAssetReference` (the diagnostics go to `options.report`), `UnsupportedExportUri` for a sub-asset
/// label or a path the manifest cannot quote, `PublishedFileWouldChange`, and allocation or file errors. An I/O error
/// during the write phase can leave earlier files written; each file is still written atomically.
pub fn exportTree(
    allocator: std.mem.Allocator,
    io: std.Io,
    service: *const assets.AssetService,
    documents: []const Document,
    roots: []const []const u8,
    out_dir: std.Io.Dir,
    options: ExportOptions,
) !ExportSummary {
    var resolution = try resolve(allocator, service, documents, roots);
    defer resolution.deinit();
    if (resolution.diagnostics.items.len > 0) {
        if (options.report) |report| {
            try report.appendSlice(allocator, resolution.diagnostics.items);
            resolution.diagnostics.clearRetainingCapacity();
        }
        return error.UnresolvedAssetReference;
    }

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var planned: std.ArrayList(PlannedFile) = .empty;
    defer planned.deinit(allocator);

    for (resolution.discovered.items) |asset| {
        const sub_path = try exportPath(arena, asset.uri);
        // Every reference of a discovered asset was followed by `resolve`, so each target is in the export.
        const refs = try declarationsFor(arena, documents, asset.uri);
        var deps: std.ArrayList([]const u8) = .empty;
        for (refs) |ref| {
            const target = try assets.AssetUri.normalize(arena, ref.uri);
            const rel = try exportPath(arena, target);
            if (!containsString(deps.items, rel)) try deps.append(arena, rel);
        }
        const cooked = try service.cookAssetWithDependencies(allocator, asset.handle, deps.items);
        defer allocator.free(cooked);
        const bytes = try arena.dupe(u8, cooked);
        const outcome = try planPublish(allocator, io, out_dir, sub_path, bytes, .{ .overwrite = options.overwrite });
        try planned.append(allocator, .{ .sub_path = sub_path, .bytes = bytes, .outcome = outcome });
    }

    var manifest: std.ArrayList(u8) = .empty;
    try manifest.print(arena, "{s}\n", .{manifest_header});
    for (roots) |root| {
        const canonical = try assets.AssetUri.normalize(arena, root);
        try manifest.print(arena, "root \"{s}\"\n", .{try exportPath(arena, canonical)});
    }
    for (resolution.discovered.items) |asset| {
        const key = try service.cookCacheKey(allocator, asset.handle);
        try manifest.print(arena, "asset \"{s}\" {x:0>16}\n", .{ try exportPath(arena, asset.uri), key });
    }
    try manifest.appendSlice(arena, "end\n");
    const manifest_bytes = manifest.items;
    const manifest_outcome = try planPublish(allocator, io, out_dir, manifest_name, manifest_bytes, .{ .overwrite = options.overwrite });
    try planned.append(allocator, .{ .sub_path = manifest_name, .bytes = manifest_bytes, .outcome = manifest_outcome });

    var summary: ExportSummary = .{ .assets = resolution.discovered.items.len };
    for (planned.items) |file| {
        switch (file.outcome) {
            .created => summary.created += 1,
            .replaced => summary.replaced += 1,
            .unchanged => summary.unchanged += 1,
        }
        if (file.outcome != .unchanged) try commitPublish(allocator, io, out_dir, file.sub_path, file.bytes);
    }
    return summary;
}

const PlannedFile = struct {
    sub_path: []const u8,
    bytes: []const u8,
    outcome: PublishOutcome,
};

fn containsString(items: []const []const u8, needle: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

/// Export-relative path of the canonical `uri`: `<scheme>/<path>.zast`. Fails with `UnsupportedExportUri` for a
/// sub-asset label, or for a scheme or path that contains a byte the manifest cannot quote (space, control, quote or
/// backslash). The caller frees the result with `allocator`.
pub fn exportPath(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    const parsed = assets.AssetUri.parse(uri) catch return error.UnsupportedExportUri;
    if (parsed.label != null) return error.UnsupportedExportUri;
    if (!quotable(parsed.scheme) or !quotable(parsed.path)) return error.UnsupportedExportUri;
    return std.fmt.allocPrint(allocator, "{s}/{s}" ++ cooked_suffix, .{ parsed.scheme, parsed.path });
}

fn quotable(text: []const u8) bool {
    for (text) |c| {
        if (c <= 0x20 or c == '"' or c == '\\' or c == 0x7f) return false;
    }
    return true;
}

/// Largest existing file that `planPublish` will read to compare contents.
pub const max_published_bytes: usize = 256 * 1024 * 1024;

/// Options for publishing a file.
pub const PublishOptions = struct {
    /// Replace an existing file whose content differs. Without it, such a file is refused.
    overwrite: bool = false,
};

/// What publishing a file does. `unchanged` means the file already holds the same bytes, so nothing is written.
pub const PublishOutcome = enum { created, unchanged, replaced };

/// Decides what publishing `bytes` at `sub_path` in `dir` would do, without writing anything. Returns
/// `PublishedFileWouldChange` when the file exists with different content and `options.overwrite` is false.
pub fn planPublish(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
    options: PublishOptions,
) !PublishOutcome {
    const existing = dir.readFileAlloc(io, sub_path, allocator, .limited(max_published_bytes)) catch |err| switch (err) {
        error.FileNotFound => return .created,
        else => return err,
    };
    defer allocator.free(existing);
    if (std.mem.eql(u8, existing, bytes)) return .unchanged;
    if (!options.overwrite) return error.PublishedFileWouldChange;
    return .replaced;
}

/// Writes `bytes` at `sub_path` in `dir`, creating parent directories. The bytes go to a temporary sibling first and
/// are renamed over the target, so a failed write leaves the previous file in place. Does not check for an existing
/// file; use `planPublish` for that.
pub fn commitPublish(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
) !void {
    if (std.fs.path.dirname(sub_path)) |parent| try dir.createDirPath(io, parent);
    const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{sub_path});
    defer allocator.free(temp_path);
    errdefer dir.deleteFile(io, temp_path) catch {};
    try dir.writeFile(io, .{ .sub_path = temp_path, .data = bytes });
    try dir.rename(temp_path, dir, sub_path, io);
}

/// Publishes `bytes` at `sub_path`: `planPublish`, then `commitPublish` unless the file is already identical.
/// Returns what happened.
pub fn publish(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    sub_path: []const u8,
    bytes: []const u8,
    options: PublishOptions,
) !PublishOutcome {
    const outcome = try planPublish(allocator, io, dir, sub_path, bytes, options);
    if (outcome != .unchanged) try commitPublish(allocator, io, dir, sub_path, bytes);
    return outcome;
}

/// Largest manifest that `importTree` reads.
pub const max_manifest_bytes: usize = 16 * 1024 * 1024;

/// What `importTree` loaded.
pub const ImportSummary = struct {
    /// Number of assets of the tree that are now loaded: the roots and every dependency they reach.
    assets: usize = 0,
};

/// One asset of an export tree while it is being loaded.
const ImportNode = struct {
    /// Cook cache key the manifest records for the asset. The file's header must carry the same key.
    key: u64,
    /// Canonical URI the asset is loaded under, derived from its export path.
    uri: []const u8,
    /// The parsed cooked file. Its dependency list still holds export paths.
    cooked: assets.CookedAsset,
    /// Indices of the assets this one depends on, in the order the file lists them.
    deps: []usize,
    done: bool = false,
};

/// Loads an export tree written by `exportTree` into `service`. The tree is read from `dir` only: no source, importer or
/// loader is needed, so an exported project loads with no network and no authoring tools. Each file is checked before
/// anything is loaded: its header key must equal the key the manifest records, which is the cook cache key of its inputs
/// at export time (see `AssetService.loadCookedBytesChecked`). Dependencies are loaded before the assets that use them,
/// and their export paths become URIs, so the loaded assets reference each other by URI.
/// Errors: `InvalidExportManifest` for a manifest that does not parse or lists a root or dependency it does not hold,
/// `UnsafeExportPath` for an absolute path or one with `..` (a tree may come from elsewhere, so it is not trusted),
/// `StaleCookedAsset` when a file's key differs from the manifest, `CyclicAssetDependency`, `MissingCookedDependency`,
/// the `CookedAsset.loadCooked` errors, file and allocation errors. Assets already loaded keep their current payload.
pub fn importTree(allocator: std.mem.Allocator, io: std.Io, service: *assets.AssetService, dir: std.Io.Dir) !ImportSummary {
    const manifest_bytes = try dir.readFileAlloc(io, manifest_name, allocator, .limited(max_manifest_bytes));
    defer allocator.free(manifest_bytes);

    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const manifest = try parseManifest(arena, manifest_bytes);
    const nodes = try arena.alloc(ImportNode, manifest.assets.len);
    var read: usize = 0;
    defer for (nodes[0..read]) |*node| node.cooked.deinit(allocator);
    for (manifest.assets, nodes) |entry, *node| {
        const bytes = try dir.readFileAlloc(io, entry.path, allocator, .limited(max_published_bytes));
        defer allocator.free(bytes);
        node.* = .{
            .key = entry.key,
            .uri = try uriFromExportPath(arena, entry.path),
            .cooked = try assets.CookedAsset.loadCooked(allocator, bytes),
            // Filled in below, once every path of the tree is known.
            .deps = undefined,
        };
        read += 1;
        if (node.cooked.cache_key != entry.key) return error.StaleCookedAsset;
    }

    for (nodes) |*node| {
        const paths = node.cooked.dependencies;
        node.deps = try arena.alloc(usize, paths.len);
        for (paths, node.deps) |path, *dep| {
            dep.* = indexOfPath(manifest.assets, path) orelse return error.MissingCookedDependency;
        }
    }

    // Load in dependency order. Each pass loads every asset whose dependencies are loaded already, so a cycle makes a pass
    // that cannot progress, which is reported instead of looping.
    var remaining = nodes.len;
    while (remaining > 0) {
        var progressed = false;
        for (nodes) |*node| {
            if (node.done or !dependenciesDone(nodes, node.deps)) continue;
            try loadNode(allocator, service, nodes, node);
            node.done = true;
            remaining -= 1;
            progressed = true;
        }
        if (!progressed) return error.CyclicAssetDependency;
    }
    return .{ .assets = nodes.len };
}

/// Loads one node whose dependencies are loaded, with its dependency paths rewritten to the URIs they name.
fn loadNode(allocator: std.mem.Allocator, service: *assets.AssetService, nodes: []const ImportNode, node: *const ImportNode) !void {
    const dep_uris = try allocator.alloc([]const u8, node.deps.len);
    defer allocator.free(dep_uris);
    for (node.deps, dep_uris) |dep, *uri| uri.* = nodes[dep].uri;

    const bytes = try assets.CookedAsset.cookKeyed(allocator, node.cooked.kind, .{
        .content_hash = node.cooked.content_hash,
        .processor_version = node.cooked.processor_version,
        .settings_hash = node.cooked.settings_hash,
        .cache_key = node.cooked.cache_key,
    }, dep_uris, node.cooked.payload);
    defer allocator.free(bytes);
    _ = try service.loadCookedBytesChecked(node.uri, bytes, node.key);
}

fn dependenciesDone(nodes: []const ImportNode, deps: []const usize) bool {
    for (deps) |dep| {
        if (!nodes[dep].done) return false;
    }
    return true;
}

fn indexOfPath(entries: []const ManifestAsset, path: []const u8) ?usize {
    for (entries, 0..) |entry, index| {
        if (std.mem.eql(u8, entry.path, path)) return index;
    }
    return null;
}

/// One `asset` line of a manifest.
const ManifestAsset = struct {
    path: []const u8,
    key: u64,
};

/// A parsed manifest. Its strings borrow the manifest bytes or the arena.
const Manifest = struct {
    roots: []const []const u8,
    assets: []const ManifestAsset,
};

/// Parses the manifest text written by `exportTree`. Every root must be a listed asset, and no path may appear twice.
fn parseManifest(arena: std.mem.Allocator, bytes: []const u8) !Manifest {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    const header = lines.next() orelse return error.InvalidExportManifest;
    if (!std.mem.eql(u8, header, manifest_header)) return error.InvalidExportManifest;

    var roots: std.ArrayList([]const u8) = .empty;
    var listed: std.ArrayList(ManifestAsset) = .empty;
    var ended = false;
    while (lines.next()) |line| {
        if (ended) {
            // Only the empty text after the final newline may follow `end`.
            if (line.len == 0) continue;
            return error.InvalidExportManifest;
        }
        if (std.mem.eql(u8, line, "end")) {
            ended = true;
        } else if (std.mem.startsWith(u8, line, "root \"") and line.len > 7 and line[line.len - 1] == '"') {
            const path = line[6 .. line.len - 1];
            try checkExportPath(path);
            try roots.append(arena, path);
        } else if (std.mem.startsWith(u8, line, "asset \"")) {
            // Shape: `asset "<path>" <16 hex digits>`.
            const close = std.mem.indexOfScalarPos(u8, line, 7, '"') orelse return error.InvalidExportManifest;
            if (line.len != close + 2 + 16 or line[close + 1] != ' ') return error.InvalidExportManifest;
            const path = line[7..close];
            const key = std.fmt.parseInt(u64, line[close + 2 ..], 16) catch return error.InvalidExportManifest;
            try checkExportPath(path);
            try listed.append(arena, .{ .path = path, .key = key });
        } else {
            return error.InvalidExportManifest;
        }
    }
    if (!ended) return error.InvalidExportManifest;

    for (listed.items, 0..) |entry, index| {
        for (listed.items[0..index]) |earlier| {
            if (std.mem.eql(u8, earlier.path, entry.path)) return error.InvalidExportManifest;
        }
    }
    for (roots.items) |root| {
        if (indexOfPath(listed.items, root) == null) return error.InvalidExportManifest;
    }
    return .{ .roots = roots.items, .assets = listed.items };
}

/// Accepts only a relative `<scheme>/<path>.zast` path with no empty, `.` or `..` segment, no backslash and no colon.
fn checkExportPath(path: []const u8) !void {
    if (path.len == 0 or path[0] == '/') return error.UnsafeExportPath;
    if (std.mem.indexOfAny(u8, path, "\\:") != null) return error.UnsafeExportPath;
    if (!std.mem.endsWith(u8, path, cooked_suffix)) return error.UnsafeExportPath;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |segment| {
        if (segment.len == 0 or std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, "..")) return error.UnsafeExportPath;
    }
}

/// Inverse of `exportPath`: `<scheme>/<path>.zast` becomes the canonical URI `<scheme>://<path>`. The result is allocated
/// with `allocator`. Errors: `InvalidExportManifest` when the path has no scheme segment or no name.
fn uriFromExportPath(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    const stem = path[0 .. path.len - cooked_suffix.len];
    const slash = std.mem.indexOfScalar(u8, stem, '/') orelse return error.InvalidExportManifest;
    const scheme = stem[0..slash];
    const name = stem[slash + 1 ..];
    if (scheme.len == 0 or name.len == 0) return error.InvalidExportManifest;
    const raw = try std.fmt.allocPrint(allocator, "{s}://{s}", .{ scheme, name });
    defer allocator.free(raw);
    return assets.normalizeUri(allocator, raw) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidExportManifest,
    };
}
