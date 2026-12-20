//! Cook cache key, dependency invalidation, reference diagnostics, versioned publishing and relocatable export
//! (`src/assets/tests/asset_cook_tests.zig`, A05.4). Every test runs headless; file output uses temporary directories.

const std = @import("std");
const testing = std.testing;
const assets = @import("assets");
const cook = assets.cook;

/// One importer for every test extension: the artifact kind is the extension without its dot.
const ByExtension = struct {
    fn import(allocator: std.mem.Allocator, uri: []const u8, raw: []const u8) !assets.AssetArtifact {
        const ext = std.fs.path.extension(uri);
        return .{ .kind = try allocator.dupe(u8, ext[1..]), .bytes = try allocator.dupe(u8, raw) };
    }
};

fn registerImporters(svc: *assets.AssetService) !void {
    for ([_][]const u8{ ".tex", ".mat", ".tpl", ".raw" }) |ext| {
        try svc.registerImporter(.{ .id = "by-extension", .extension = ext, .import_fn = ByExtension.import });
    }
}

fn cookKeys(svc: *const assets.AssetService, handles: []const assets.AssetHandle, out: []u64) !void {
    for (handles, 0..) |h, i| out[i] = try svc.cookCacheKey(testing.allocator, h);
}

test "cook cache key changes with each input and stays the same for equal inputs" {
    const deps = [_]cook.DependencyKey{
        .{ .uri = "project://a.tex", .key = 11 },
        .{ .uri = "project://b.mat", .key = 22 },
    };
    const base: cook.CacheKeyInputs = .{
        .content_hash = 1,
        .loader = .{ .id = "gltf", .version = 1 },
        .processor = .{ .id = "compress", .version = 1 },
        .settings_hash = 5,
        .dependencies = &deps,
    };
    const k0 = try cook.cacheKey(testing.allocator, base);
    try testing.expectEqual(k0, try cook.cacheKey(testing.allocator, base));

    var changed = base;
    changed.content_hash = 2;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.loader.id = "raw";
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.loader.version = 2;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.processor.id = "other";
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.processor.version = 2;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.settings_hash = 6;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    changed = base;
    changed.dependencies = deps[0..1];
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    const renamed = [_]cook.DependencyKey{ deps[0], .{ .uri = "project://c.mat", .key = 22 } };
    changed = base;
    changed.dependencies = &renamed;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    const rekeyed = [_]cook.DependencyKey{ .{ .uri = "project://a.tex", .key = 12 }, deps[1] };
    changed = base;
    changed.dependencies = &rekeyed;
    try testing.expect(k0 != try cook.cacheKey(testing.allocator, changed));

    // Dependency order is not an input: the key sorts the dependencies by URI.
    const swapped = [_]cook.DependencyKey{ deps[1], deps[0] };
    changed = base;
    changed.dependencies = &swapped;
    try testing.expectEqual(k0, try cook.cacheKey(testing.allocator, changed));

    // Length-prefixed fields: moving a byte between two ids must change the key.
    var split_a = base;
    split_a.loader = .{ .id = "ab", .version = 1 };
    split_a.processor = .{ .id = "c", .version = 1 };
    var split_b = base;
    split_b.loader = .{ .id = "a", .version = 1 };
    split_b.processor = .{ .id = "bc", .version = 1 };
    try testing.expect(try cook.cacheKey(testing.allocator, split_a) != try cook.cacheKey(testing.allocator, split_b));
}

test "service cook key follows the registered importer, loader, processor and source content" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .version = 1, .owner_id = 7, .import_fn = ByExtension.import });
    const h = try svc.loadFromBytes("project://a.raw", "v1");

    const k1 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expectEqual(k1, try svc.cookCacheKey(testing.allocator, h));

    // Importer version.
    _ = svc.unregisterImportersByOwner(7);
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .version = 2, .owner_id = 7, .import_fn = ByExtension.import });
    const k2 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k2 != k1);

    // Source content.
    try svc.reload(h, "v2");
    const k3 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k3 != k2);

    // A registered loader takes precedence over the importer in the key, as it does on load.
    const LoaderImpl = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("raw/loaded", source);
        }
    };
    const loader_vtable = assets.AssetLoaderVTable{ .load = LoaderImpl.load };
    try svc.registerLoader(.{ .id = "raw-loader", .extension = ".raw", .version = 1, .owner_id = 8, .vtable = &loader_vtable });
    const k4 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k4 != k3);

    // Loader version.
    _ = svc.unregisterLoadersByOwner(8);
    try svc.registerLoader(.{ .id = "raw-loader", .extension = ".raw", .version = 2, .owner_id = 8, .vtable = &loader_vtable });
    const k5 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k5 != k4);

    // Processor version, for the asset kind "raw".
    const IdentityProcessor = struct {
        fn process(_: *anyopaque, allocator: std.mem.Allocator, kind: []const u8, input: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, kind), .bytes = try allocator.dupe(u8, input) };
        }
    };
    const processor_vtable = assets.AssetProcessorVTable{ .process = IdentityProcessor.process };
    try svc.registerProcessor(.{ .id = "identity", .target_kind = "raw", .version = 1, .owner_id = 9, .vtable = &processor_vtable });
    const k6 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k6 != k5);

    _ = svc.unregisterProcessorsByOwner(9);
    try svc.registerProcessor(.{ .id = "identity", .target_kind = "raw", .version = 2, .owner_id = 9, .vtable = &processor_vtable });
    const k7 = try svc.cookCacheKey(testing.allocator, h);
    try testing.expect(k7 != k6);
    try testing.expect(k7 != k1);
}

test "a changed dependency invalidates its transitive dependents and nothing else" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);

    // leaf <- mid <- top is a three-level chain. `other <- sibling` is unrelated to it.
    const leaf = try svc.loadFromBytes("project://leaf.raw", "leaf-v1");
    const mid = try svc.loadFromBytes("project://mid.raw", "mid");
    const top = try svc.loadFromBytes("project://top.raw", "top");
    const other = try svc.loadFromBytes("project://other.raw", "other");
    const sibling = try svc.loadFromBytes("project://sibling.raw", "sibling");
    try svc.addDependency(mid, leaf);
    try svc.addDependency(top, mid);
    try svc.addDependency(sibling, other);

    const handles = [_]assets.AssetHandle{ leaf, mid, top, other, sibling };
    var before: [handles.len]u64 = undefined;
    try cookKeys(&svc, &handles, &before);
    var versions_before: [handles.len]u32 = undefined;
    for (handles, 0..) |h, i| versions_before[i] = svc.getVersion(h).?;

    // reloadAndInvalidate bumps the reloaded asset and its transitive dependents, and no other asset.
    try testing.expectEqual(@as(usize, 2), try svc.reloadAndInvalidate(leaf, "leaf-v2"));

    var after: [handles.len]u64 = undefined;
    try cookKeys(&svc, &handles, &after);
    const expect_changed = [_]bool{ true, true, true, false, false };
    for (handles, 0..) |h, i| {
        try testing.expectEqual(expect_changed[i], before[i] != after[i]);
        const bumped: u32 = if (expect_changed[i]) 1 else 0;
        try testing.expectEqual(bumped, svc.getVersion(h).? - versions_before[i]);
    }

    const users = try svc.dependentsOf(testing.allocator, leaf);
    defer testing.allocator.free(users);
    try testing.expectEqual(@as(usize, 2), users.len);
}

test "missing reference reports its URI, include chain and source span" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);
    _ = try svc.loadFromBytes("project://root.tpl", "root");
    _ = try svc.loadFromBytes("project://mid.tpl", "mid");

    const docs = [_]cook.Document{
        .{ .uri = "project://root.tpl", .references = &.{.{ .uri = "mid.tpl", .span = .{ .line = 2, .column = 1 } }} },
        .{ .uri = "project://mid.tpl", .references = &.{.{ .uri = "project://models/missing.tex", .kind = "tex", .span = .{ .line = 4, .column = 5 } }} },
    };
    var res = try cook.resolve(testing.allocator, &svc, &docs, &.{"project://root.tpl"});
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diagnostics.items.len);
    const d = res.diagnostics.items[0];
    try testing.expectEqual(cook.Diagnostic.Code.missing, d.code);
    try testing.expectEqualStrings("project://models/missing.tex", d.uri);
    try testing.expectEqual(@as(usize, 2), d.chain.len);
    try testing.expectEqualStrings("project://root.tpl", d.chain[0]);
    try testing.expectEqualStrings("project://mid.tpl", d.chain[1]);
    try testing.expectEqual(@as(u32, 4), d.span.?.line);
    try testing.expectEqual(@as(u32, 5), d.span.?.column);

    const text = try cook.describe(testing.allocator, d);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "missing: \"project://models/missing.tex\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "(include chain: \"project://root.tpl\" -> \"project://mid.tpl\")") != null);
    try testing.expect(std.mem.indexOf(u8, text, "at line 4, column 5") != null);

    // The loaded part of the walk is still discovered, in URI order.
    try testing.expectEqual(@as(usize, 2), res.discovered.items.len);
    try testing.expectEqualStrings("project://mid.tpl", res.discovered.items[0].uri);
    try testing.expectEqualStrings("project://root.tpl", res.discovered.items[1].uri);
}

test "wrong-typed reference reports the expected and the actual kind" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);
    _ = try svc.loadFromBytes("project://root.tpl", "root");
    _ = try svc.loadFromBytes("project://skin.tex", "pixels");

    const docs = [_]cook.Document{
        .{ .uri = "project://root.tpl", .references = &.{.{ .uri = "project://skin.tex", .kind = "mat", .span = .{ .line = 3, .column = 2 } }} },
    };
    var res = try cook.resolve(testing.allocator, &svc, &docs, &.{"project://root.tpl"});
    defer res.deinit();

    try testing.expectEqual(@as(usize, 1), res.diagnostics.items.len);
    const d = res.diagnostics.items[0];
    try testing.expectEqual(cook.Diagnostic.Code.wrong_type, d.code);
    try testing.expectEqualStrings("project://skin.tex", d.uri);
    try testing.expectEqualStrings("mat", d.expected_kind.?);
    try testing.expectEqualStrings("tex", d.actual_kind.?);
    try testing.expectEqual(@as(usize, 1), d.chain.len);
    try testing.expectEqual(@as(u32, 3), d.span.?.line);
    // A wrong-typed target is not discovered, so the root is the only asset found.
    try testing.expectEqual(@as(usize, 1), res.discovered.items.len);
}

test "invalid, missing root and cyclic references are diagnostics and the walk ends" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);
    _ = try svc.loadFromBytes("project://a.tpl", "a");
    _ = try svc.loadFromBytes("project://b.tpl", "b");

    const docs = [_]cook.Document{
        .{ .uri = "project://a.tpl", .references = &.{ .{ .uri = "project://b.tpl" }, .{ .uri = "project://" } } },
        .{ .uri = "project://b.tpl", .references = &.{.{ .uri = "a.tpl" }} },
    };
    var res = try cook.resolve(testing.allocator, &svc, &docs, &.{ "project://a.tpl", "project://nowhere.tpl" });
    defer res.deinit();

    var codes: [3]cook.Diagnostic.Code = undefined;
    try testing.expectEqual(@as(usize, 3), res.diagnostics.items.len);
    for (res.diagnostics.items, 0..) |d, i| codes[i] = d.code;
    // Walk order: the cycle and the invalid reference inside a.tpl's walk, then the missing root.
    try testing.expectEqual(cook.Diagnostic.Code.cycle, codes[0]);
    try testing.expectEqual(cook.Diagnostic.Code.invalid_uri, codes[1]);
    try testing.expectEqual(cook.Diagnostic.Code.missing, codes[2]);
    try testing.expectEqualStrings("project://nowhere.tpl", res.diagnostics.items[2].uri);
    try testing.expectEqual(@as(usize, 2), res.discovered.items.len);
}

/// Shared fixture for the export tests: `root.tpl -> mat.mat -> tex.tex`, plus an `unused.tex` that no root reaches.
const ExportFixture = struct {
    svc: assets.AssetService,

    fn init() !ExportFixture {
        var fixture: ExportFixture = .{ .svc = assets.AssetService.init(testing.allocator) };
        errdefer fixture.svc.deinit();
        try registerImporters(&fixture.svc);
        _ = try fixture.svc.loadFromBytes("project://tex.tex", "pixels");
        _ = try fixture.svc.loadFromBytes("project://mat.mat", "material");
        _ = try fixture.svc.loadFromBytes("project://root.tpl", "root");
        _ = try fixture.svc.loadFromBytes("project://unused.tex", "unused");
        return fixture;
    }

    fn deinit(self: *ExportFixture) void {
        self.svc.deinit();
    }
};

const export_documents = [_]cook.Document{
    .{ .uri = "project://root.tpl", .references = &.{.{ .uri = "project://mat.mat", .kind = "mat", .span = .{ .line = 1, .column = 1 } }} },
    .{ .uri = "project://mat.mat", .references = &.{.{ .uri = "project://tex.tex", .kind = "tex", .span = .{ .line = 2, .column = 3 } }} },
};

const roots = [_][]const u8{"project://root.tpl"};

fn readPublished(dir: std.Io.Dir, sub_path: []const u8) ![]u8 {
    return dir.readFileAlloc(testing.io, sub_path, testing.allocator, .limited(1 << 20));
}

test "export collects discovered assets, rewrites dependencies to relative paths, and is byte-identical across runs" {
    var fixture = try ExportFixture.init();
    defer fixture.deinit();
    const docs = export_documents;

    var first = testing.tmpDir(.{});
    defer first.cleanup();
    var second = testing.tmpDir(.{});
    defer second.cleanup();

    const summary = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, first.dir, .{});
    try testing.expectEqual(@as(usize, 3), summary.assets);
    try testing.expectEqual(@as(usize, 4), summary.created);
    _ = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, second.dir, .{});

    const files = [_][]const u8{ "project/root.tpl.zast", "project/mat.mat.zast", "project/tex.tex.zast", cook.manifest_name };
    for (files) |name| {
        const a = try readPublished(first.dir, name);
        defer testing.allocator.free(a);
        const b = try readPublished(second.dir, name);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
    }

    // The unused asset is not reached from the roots, so it is not exported.
    try testing.expectError(error.FileNotFound, first.dir.access(testing.io, "project/unused.tex.zast", .{}));

    // The material's cooked dependency is the relative path of the texture, not its URI.
    const mat_bytes = try readPublished(first.dir, "project/mat.mat.zast");
    defer testing.allocator.free(mat_bytes);
    var mat = try assets.CookedAsset.loadCooked(testing.allocator, mat_bytes);
    defer mat.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), mat.dependencies.len);
    try testing.expectEqualStrings("project/tex.tex.zast", mat.dependencies[0]);

    // Relocatable: no file mentions the absolute location of the export directory.
    var abs_buf: [std.fs.max_path_bytes]u8 = undefined;
    const abs_len = try first.dir.realPath(testing.io, &abs_buf);
    const abs = abs_buf[0..abs_len];
    for (files) |name| {
        const bytes = try readPublished(first.dir, name);
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, abs) == null);
    }

    const manifest = try readPublished(first.dir, cook.manifest_name);
    defer testing.allocator.free(manifest);
    try testing.expect(std.mem.startsWith(u8, manifest, cook.manifest_header ++ "\nroot \"project/root.tpl.zast\"\n"));
    try testing.expect(std.mem.indexOf(u8, manifest, "asset \"project/tex.tex.zast\" ") != null);
    try testing.expect(std.mem.endsWith(u8, manifest, "end\n"));
}

test "export refuses an unresolved reference and writes nothing" {
    var fixture = try ExportFixture.init();
    defer fixture.deinit();
    const docs = [_]cook.Document{
        .{ .uri = "project://root.tpl", .references = &.{.{ .uri = "project://mat.mat", .kind = "mat" }} },
        .{ .uri = "project://mat.mat", .references = &.{.{ .uri = "project://models/gone.tex", .kind = "tex", .span = .{ .line = 5, .column = 9 } }} },
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var report: std.ArrayList(cook.Diagnostic) = .empty;
    defer {
        cook.freeDiagnostics(testing.allocator, &report);
        report.deinit(testing.allocator);
    }

    try testing.expectError(error.UnresolvedAssetReference, cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{ .report = &report }));
    try testing.expectEqual(@as(usize, 1), report.items.len);
    try testing.expectEqual(cook.Diagnostic.Code.missing, report.items[0].code);
    try testing.expectEqualStrings("project://models/gone.tex", report.items[0].uri);
    try testing.expectEqual(@as(usize, 2), report.items[0].chain.len);

    // Nothing was written, not even the assets that resolve.
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, "project/root.tpl.zast", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, cook.manifest_name, .{}));
}

test "export reads only loaded assets and still works after the importers are unregistered" {
    var fixture = try ExportFixture.init();
    defer fixture.deinit();
    const docs = export_documents;
    try testing.expect(fixture.svc.unregisterImportersByOwner(0) > 0);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const summary = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{});
    try testing.expectEqual(@as(usize, 3), summary.assets);
}

test "re-export keeps identical files, refuses changed content unless overwrite is set" {
    var fixture = try ExportFixture.init();
    defer fixture.deinit();
    const docs = export_documents;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    _ = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{});

    const again = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{});
    try testing.expectEqual(@as(usize, 0), again.created + again.replaced);
    try testing.expectEqual(@as(usize, 4), again.unchanged);

    // New texture content: the texture, the material that depends on it, and the manifest change.
    _ = try fixture.svc.reloadAndInvalidate(try fixture.svc.findByUri("project://tex.tex") orelse unreachable, "pixels-v2");
    try testing.expectError(error.PublishedFileWouldChange, cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{}));

    // A refused export wrote nothing, so the published texture still holds the old payload.
    const old_tex = try readPublished(tmp.dir, "project/tex.tex.zast");
    defer testing.allocator.free(old_tex);
    var old_cooked = try assets.CookedAsset.loadCooked(testing.allocator, old_tex);
    defer old_cooked.deinit(testing.allocator);
    try testing.expectEqualStrings("pixels", old_cooked.payload);

    const replaced = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, tmp.dir, .{ .overwrite = true });
    try testing.expectEqual(@as(usize, 2), replaced.replaced);
    const new_tex = try readPublished(tmp.dir, "project/tex.tex.zast");
    defer testing.allocator.free(new_tex);
    var new_cooked = try assets.CookedAsset.loadCooked(testing.allocator, new_tex);
    defer new_cooked.deinit(testing.allocator);
    try testing.expectEqualStrings("pixels-v2", new_cooked.payload);
}

test "publish creates, keeps identical files, refuses a changed file unless overwrite is set" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "nested/file.bin";

    try testing.expectEqual(cook.PublishOutcome.created, try cook.publish(testing.allocator, testing.io, tmp.dir, path, "one", .{}));
    try testing.expectEqual(cook.PublishOutcome.unchanged, try cook.publish(testing.allocator, testing.io, tmp.dir, path, "one", .{}));
    try testing.expectError(error.PublishedFileWouldChange, cook.publish(testing.allocator, testing.io, tmp.dir, path, "two", .{}));

    const kept = try readPublished(tmp.dir, path);
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("one", kept);

    try testing.expectEqual(cook.PublishOutcome.replaced, try cook.publish(testing.allocator, testing.io, tmp.dir, path, "two", .{ .overwrite = true }));
    const replaced = try readPublished(tmp.dir, path);
    defer testing.allocator.free(replaced);
    try testing.expectEqualStrings("two", replaced);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, path ++ ".tmp", .{}));
}

test "cooked loading rejects an older format version with a named error" {
    const no_deps = [_][]const u8{};
    const bytes = try assets.CookedAsset.cook(testing.allocator, "raw", 7, &no_deps, "payload");
    defer testing.allocator.free(bytes);

    var current = try assets.CookedAsset.loadCooked(testing.allocator, bytes);
    current.deinit(testing.allocator);

    // Rewrite the format version and recompute the trailing CRC-32, so only the version is wrong.
    std.mem.writeInt(u32, bytes[4..8], 1, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.CookedFormatTooOld, assets.CookedAsset.loadCooked(testing.allocator, bytes));

    std.mem.writeInt(u32, bytes[4..8], assets.CookedAsset.format_version + 1, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.UnsupportedCookedVersion, assets.CookedAsset.loadCooked(testing.allocator, bytes));
}

/// Loads `bytes` checked against `key` into a new service. The load must be refused as stale, with nothing loaded.
fn expectStale(uri: []const u8, bytes: []const u8, key: u64) !void {
    var fresh = assets.AssetService.init(testing.allocator);
    defer fresh.deinit();
    try testing.expectError(error.StaleCookedAsset, fresh.loadCookedBytesChecked(uri, bytes, key));
    try testing.expect((try fresh.findByUri(uri)) == null);
}

test "cooked output records its cache key, and a checked load accepts only the key of its inputs" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);
    const h = try svc.loadFromBytes("project://tex.tex", "pixels");
    const key = try svc.cookCacheKey(testing.allocator, h);

    const bytes = try svc.cookAsset(testing.allocator, h);
    defer testing.allocator.free(bytes);
    var header = try assets.CookedAsset.loadCooked(testing.allocator, bytes);
    defer header.deinit(testing.allocator);
    try testing.expectEqual(key, header.cache_key);

    try expectStale("project://tex.tex", bytes, key +% 1);
    var fresh = assets.AssetService.init(testing.allocator);
    defer fresh.deinit();
    const loaded = try fresh.loadCookedBytesChecked("project://tex.tex", bytes, key);
    try testing.expectEqualStrings("pixels", fresh.getBytes(loaded).?);

    // Format version 2 predates the key field, so it is refused as too old.
    std.mem.writeInt(u32, bytes[4..8], 2, .little);
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], std.hash.Crc32.hash(bytes[0 .. bytes.len - 4]), .little);
    try testing.expectError(error.CookedFormatTooOld, assets.CookedAsset.loadCooked(testing.allocator, bytes));
}

test "a changed importer, source or dependency makes a file cooked before it stale on checked load" {
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try registerImporters(&svc);
    const tex = try svc.loadFromBytes("project://tex.tex", "pixels");
    const mat = try svc.loadFromBytes("project://mat.mat", "material");
    try svc.addDependency(mat, tex);

    const tex_key_1 = try svc.cookCacheKey(testing.allocator, tex);
    const tex_bytes_1 = try svc.cookAsset(testing.allocator, tex);
    defer testing.allocator.free(tex_bytes_1);
    const mat_key_1 = try svc.cookCacheKey(testing.allocator, mat);
    const mat_bytes_1 = try svc.cookAsset(testing.allocator, mat);
    defer testing.allocator.free(mat_bytes_1);

    // Importer version: the texture's importer moves to version 2.
    try testing.expect(svc.unregisterImportersByOwner(0) > 0);
    try svc.registerImporter(.{ .id = "by-extension", .extension = ".tex", .version = 2, .import_fn = ByExtension.import });
    const tex_key_2 = try svc.cookCacheKey(testing.allocator, tex);
    try testing.expect(tex_key_2 != tex_key_1);
    try expectStale("project://tex.tex", tex_bytes_1, tex_key_2);

    // Source content: the texture is reloaded, and the material's own content does not change.
    const mat_key_before_reload = try svc.cookCacheKey(testing.allocator, mat);
    try svc.reload(tex, "pixels-v2");
    const tex_key_3 = try svc.cookCacheKey(testing.allocator, tex);
    try testing.expect(tex_key_3 != tex_key_2);
    try expectStale("project://tex.tex", tex_bytes_1, tex_key_3);

    // Dependency content: the material was not edited, but its dependency was, so its key moved and its old file is stale.
    const mat_key_after_reload = try svc.cookCacheKey(testing.allocator, mat);
    try testing.expect(mat_key_after_reload != mat_key_before_reload);
    try testing.expect(mat_key_after_reload != mat_key_1);
    try expectStale("project://mat.mat", mat_bytes_1, mat_key_after_reload);

    // A file cooked from the current inputs is accepted under the current key.
    const tex_bytes_3 = try svc.cookAsset(testing.allocator, tex);
    defer testing.allocator.free(tex_bytes_3);
    var fresh = assets.AssetService.init(testing.allocator);
    defer fresh.deinit();
    _ = try fresh.loadCookedBytesChecked("project://tex.tex", tex_bytes_3, tex_key_3);
}

test "bytes cooked without a key record zero, which a checked load refuses" {
    const no_deps = [_][]const u8{};
    const bytes = try assets.CookedAsset.cook(testing.allocator, "tex", 7, &no_deps, "payload");
    defer testing.allocator.free(bytes);

    var header = try assets.CookedAsset.loadCooked(testing.allocator, bytes);
    defer header.deinit(testing.allocator);
    try testing.expectEqual(@as(u64, 0), header.cache_key);
    try expectStale("project://raw.tex", bytes, 0x1234);
}

/// Writes the export fixture to `dir`, as a project's export does.
fn exportFixtureTo(dir: std.Io.Dir) !void {
    var fixture = try ExportFixture.init();
    defer fixture.deinit();
    const docs = export_documents;
    _ = try cook.exportTree(testing.allocator, testing.io, &fixture.svc, &docs, &roots, dir, .{});
}

/// Copy of `bytes` without the first line that starts with `prefix`.
fn removeLine(allocator: std.mem.Allocator, bytes: []const u8, prefix: []const u8) ![]u8 {
    const start = std.mem.indexOf(u8, bytes, prefix) orelse return error.TestLineNotFound;
    const end = (std.mem.indexOfScalarPos(u8, bytes, start, '\n') orelse return error.TestLineNotFound) + 1;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, bytes[0..start]);
    try out.appendSlice(allocator, bytes[end..]);
    return out.toOwnedSlice(allocator);
}

/// Changes the first digit of the key that follows `prefix` in a manifest, so the key no longer matches its file.
fn flipKeyDigit(manifest: []u8, prefix: []const u8) void {
    const at = (std.mem.indexOf(u8, manifest, prefix) orelse unreachable) + prefix.len;
    manifest[at] = if (manifest[at] == '0') '1' else '0';
}

fn writeManifest(dir: std.Io.Dir, text: []const u8) !void {
    try dir.writeFile(testing.io, .{ .sub_path = cook.manifest_name, .data = text });
}

test "an exported tree imports into a service with no sources, importers or loaders" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try exportFixtureTo(tmp.dir);

    // Nothing is registered in the importing service: the tree carries every payload and dependency it needs.
    var fresh = assets.AssetService.init(testing.allocator);
    defer fresh.deinit();
    const imported = try cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir);
    try testing.expectEqual(@as(usize, 3), imported.assets);

    const root = (try fresh.findByUri("project://root.tpl")) orelse return error.TestExpectedLoaded;
    const mat = (try fresh.findByUri("project://mat.mat")) orelse return error.TestExpectedLoaded;
    const tex = (try fresh.findByUri("project://tex.tex")) orelse return error.TestExpectedLoaded;
    try testing.expect(fresh.isLoadedWithDependencies(root));
    try testing.expectEqualStrings("root", fresh.getBytes(root).?);
    try testing.expectEqualStrings("material", fresh.getBytes(mat).?);
    try testing.expectEqualStrings("pixels", fresh.getBytes(tex).?);

    // The dependencies are rebuilt as handles, so the graph is the one the export described.
    const root_deps = fresh.dependenciesOf(root);
    try testing.expectEqual(@as(usize, 1), root_deps.len);
    try testing.expect(std.meta.eql(root_deps[0], mat));
    const mat_deps = fresh.dependenciesOf(mat);
    try testing.expectEqual(@as(usize, 1), mat_deps.len);
    try testing.expect(std.meta.eql(mat_deps[0], tex));

    // The unused texture was never exported, so it is not loaded.
    try testing.expect((try fresh.findByUri("project://unused.tex")) == null);
}

test "importing refuses a file whose key differs from the manifest or whose header was altered" {
    // The manifest records a different key for the texture than the texture file holds.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try exportFixtureTo(tmp.dir);
        const manifest = try readPublished(tmp.dir, cook.manifest_name);
        defer testing.allocator.free(manifest);
        flipKeyDigit(manifest, "asset \"project/tex.tex.zast\" ");
        try writeManifest(tmp.dir, manifest);

        var fresh = assets.AssetService.init(testing.allocator);
        defer fresh.deinit();
        try testing.expectError(error.StaleCookedAsset, cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir));
        try testing.expect((try fresh.findByUri("project://root.tpl")) == null);
    }

    // The texture's own header records a different key, with a checksum that still matches.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try exportFixtureTo(tmp.dir);
        const tex = try readPublished(tmp.dir, "project/tex.tex.zast");
        defer testing.allocator.free(tex);
        // The cache key starts after magic (4), version (4), content hash (8), processor version (4), settings hash (8).
        tex[28] ^= 1;
        std.mem.writeInt(u32, tex[tex.len - 4 ..][0..4], std.hash.Crc32.hash(tex[0 .. tex.len - 4]), .little);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/tex.tex.zast", .data = tex });

        var fresh = assets.AssetService.init(testing.allocator);
        defer fresh.deinit();
        try testing.expectError(error.StaleCookedAsset, cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir));
        try testing.expect((try fresh.findByUri("project://root.tpl")) == null);
    }
}

test "importing refuses a dependency missing from the manifest and a cycle of dependencies" {
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try exportFixtureTo(tmp.dir);
        const manifest = try readPublished(tmp.dir, cook.manifest_name);
        defer testing.allocator.free(manifest);
        const without_tex = try removeLine(testing.allocator, manifest, "asset \"project/tex.tex.zast\"");
        defer testing.allocator.free(without_tex);
        try writeManifest(tmp.dir, without_tex);

        var fresh = assets.AssetService.init(testing.allocator);
        defer fresh.deinit();
        try testing.expectError(error.MissingCookedDependency, cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir));
    }

    // Two assets that depend on each other, with keys that match their files and the manifest.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const a_deps = [_][]const u8{"project/b.tex.zast"};
        const b_deps = [_][]const u8{"project/a.tex.zast"};
        const a = try assets.CookedAsset.cookKeyed(testing.allocator, "tex", .{ .content_hash = 1, .cache_key = 7 }, &a_deps, "a");
        defer testing.allocator.free(a);
        const b = try assets.CookedAsset.cookKeyed(testing.allocator, "tex", .{ .content_hash = 2, .cache_key = 7 }, &b_deps, "b");
        defer testing.allocator.free(b);
        try tmp.dir.createDirPath(testing.io, "project");
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/a.tex.zast", .data = a });
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "project/b.tex.zast", .data = b });
        try writeManifest(tmp.dir, cook.manifest_header ++ "\nroot \"project/a.tex.zast\"\n" ++
            "asset \"project/a.tex.zast\" 0000000000000007\nasset \"project/b.tex.zast\" 0000000000000007\nend\n");

        var fresh = assets.AssetService.init(testing.allocator);
        defer fresh.deinit();
        try testing.expectError(error.CyclicAssetDependency, cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir));
        try testing.expect((try fresh.findByUri("project://a.tex")) == null);
    }
}

test "importing refuses unsafe paths and malformed manifests before loading anything" {
    const cases = [_]struct { text: []const u8, expected: anyerror }{
        .{ .text = "zengy-export 1\nasset \"../x.tex.zast\" 0000000000000001\nend\n", .expected = error.UnsafeExportPath },
        .{ .text = "zengy-export 1\nasset \"/x.tex.zast\" 0000000000000001\nend\n", .expected = error.UnsafeExportPath },
        .{ .text = "zengy-export 1\nasset \"tex/x.tex\" 0000000000000001\nend\n", .expected = error.UnsafeExportPath },
        .{ .text = "zengy-export 2\nend\n", .expected = error.InvalidExportManifest },
        .{ .text = "zengy-export 1\nroot \"tex/x.tex.zast\"\nend\n", .expected = error.InvalidExportManifest },
        .{ .text = "zengy-export 1\nasset \"tex/x.tex.zast\" 0000000000000001\n", .expected = error.InvalidExportManifest },
        .{ .text = "zengy-export 1\nasset \"tex/x.tex.zast\" 0000000000000001\nasset \"tex/x.tex.zast\" 0000000000000002\nend\n", .expected = error.InvalidExportManifest },
        .{ .text = "zengy-export 1\nasset \"tex/x.tex.zast\" 00000001\nend\n", .expected = error.InvalidExportManifest },
        .{ .text = "zengy-export 1\nbogus\nend\n", .expected = error.InvalidExportManifest },
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for (cases) |case| {
        try writeManifest(tmp.dir, case.text);
        var fresh = assets.AssetService.init(testing.allocator);
        defer fresh.deinit();
        try testing.expectError(case.expected, cook.importTree(testing.allocator, testing.io, &fresh, tmp.dir));
        try testing.expectEqual(@as(usize, 0), fresh.assets.items.len);
    }
}
