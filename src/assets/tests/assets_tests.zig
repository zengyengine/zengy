//! Asset Service Package Tests (`src/assets/tests/assets_tests.zig`).
//!
//! Validates Phase 11 `AssetService`: importer priority resolution, URI caching,
//! hot `reload()` version bumping, and stale `AssetHandle` rejection after unload.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");

test "AssetService importer priority, caching, reload, and stale handle rejection" {
    const TextImporter = struct {
        fn importLow(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{
                .kind = try allocator.dupe(u8, "text/low"),
                .bytes = try allocator.dupe(u8, raw),
            };
        }
        fn importHigh(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const upper = try allocator.dupe(u8, raw);
            for (upper) |*c| c.* = std.ascii.toUpper(c.*);
            return .{
                .kind = try allocator.dupe(u8, "text/high"),
                .bytes = upper,
            };
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(assets.module());
    try app.initialize();

    const svc = app.resources.get(assets.AssetService).?;
    try svc.registerImporter(.{ .id = "low", .extension = ".txt", .priority = 10, .import_fn = TextImporter.importLow });
    try svc.registerImporter(.{ .id = "high", .extension = ".txt", .priority = 200, .import_fn = TextImporter.importHigh });

    const h1 = try svc.loadFromBytes("project://hello.txt", "hello");
    const h2 = try svc.loadFromBytes("project://hello.txt", "ignored");
    try testing.expectEqual(h1, h2);
    try testing.expectEqualStrings("HELLO", svc.getBytes(h1).?);
    try testing.expectEqual(@as(?u32, 1), svc.getVersion(h1));

    try svc.reload(h1, "world");
    try testing.expectEqualStrings("WORLD", svc.getBytes(h1).?);
    try testing.expectEqual(@as(?u32, 2), svc.getVersion(h1));

    try testing.expect(try svc.unload(h1));
    try testing.expect(svc.getBytes(h1) == null);
}

test "AssetService unregisters owned importers cleanly on module unload" {
    const DummyImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(assets.module());
    try app.initialize();

    const svc = app.resources.get(assets.AssetService).?;
    try svc.registerImporter(.{
        .id = "plugin.custom",
        .extension = ".custom",
        .owner_id = 777,
        .import_fn = DummyImp.importFn,
    });
    try testing.expect(svc.resolveImporter("project://a.custom") != null);

    try testing.expectEqual(@as(usize, 1), svc.unregisterImportersByOwner(777));
    try testing.expect(svc.resolveImporter("project://a.custom") == null);
}

test "static plugin importer registration is removed during plugin owner cleanup" {
    const PluginImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "plugin/raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    const ImporterPlugin = struct {
        pub const id = "tests.asset_importer_plugin";
        pub const version = "0.1.0";
        pub const required_capabilities = &.{"engine.assets/1"};

        pub fn build(app: *engine.App) !void {
            try app.registerPluginCleanup(@ptrCast(app), verifyImporterCleanup);
            try assets.registerPluginImporter(app, .{
                .id = "plugin.raw",
                .extension = ".pluginraw",
                .import_fn = PluginImp.importFn,
            });
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    importer_cleanup_saw_empty = false;
    try app.registerModule(assets.module());
    try app.addPlugin(ImporterPlugin);
    try app.initialize();
    app.shutdown();
    try testing.expect(importer_cleanup_saw_empty);
}

var importer_cleanup_saw_empty = false;

fn verifyImporterCleanup(context: *anyopaque, _: u64) void {
    const app: *engine.App = @ptrCast(@alignCast(context));
    const service = app.resources.get(assets.AssetService) orelse return;
    importer_cleanup_saw_empty = service.importers.items.len == 0;
}

test "AssetService reuses unloaded slots and keeps reloaded bytes alive until collectGarbage" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(assets.module());
    try app.initialize();

    const svc = app.resources.get(assets.AssetService).?;
    try svc.registerImporter(.{ .id = "raw", .extension = ".bin", .import_fn = RawImp.importFn });

    const a = try svc.loadFromBytes("project://a.bin", "v1");
    const borrowed_v1 = svc.getBytes(a).?;
    try svc.reload(a, "v2");
    // Retired v1 slice stays valid until collectGarbage()
    try testing.expectEqualStrings("v1", borrowed_v1);
    try testing.expectEqualStrings("v2", svc.getBytes(a).?);
    svc.collectGarbage();

    try testing.expect(try svc.unload(a));
    const b = try svc.loadFromBytes("project://b.bin", "new");
    try testing.expectEqual(a.index, b.index);
    try testing.expect(a.generation != b.generation);
}

test "AssetService survives allocation failures at every point without leaks, double-frees, or lost slots" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const kind = try allocator.dupe(u8, "raw");
            errdefer allocator.free(kind);
            return .{ .kind = kind, .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var fail_index: usize = 0;
    while (fail_index < 64) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        var svc = assets.AssetService.init(failing.allocator());
        defer svc.deinit();
        svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn }) catch continue;

        for (0..3) |round| {
            const h = svc.loadFromBytes("project://a.raw", "one") catch continue;
            const before = svc.getBytes(h).?;
            const version_before = svc.getVersion(h).?;
            svc.reload(h, "two") catch {
                // A failed reload must keep the previous payload and version intact.
                try testing.expectEqualStrings(before, svc.getBytes(h).?);
                try testing.expectEqual(version_before, svc.getVersion(h).?);
            };
            if (!(svc.unload(h) catch false)) {
                // Bookkeeping could not be reserved: asset must remain loaded and valid.
                try testing.expect(svc.getBytes(h) != null);
                _ = svc.unload(h) catch false;
            }
            if (round == 1) svc.collectGarbage();
        }
        // No slot may be permanently lost: slots == live + free list.
        var live: usize = 0;
        for (svc.assets.items) |s| {
            if (s.alive) live += 1;
        }
        try testing.expectEqual(svc.assets.items.len, live + svc.free_indices.items.len);
    }
}

test "AssetService dependency graph: cycles rejected, dependents invalidated on reload, shared assets protected" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });

    const tex = try svc.loadFromBytes("project://tex.raw", "t");
    const mat = try svc.loadFromBytes("project://mat.raw", "m");
    const mesh = try svc.loadFromBytes("project://mesh.raw", "x");
    try svc.addDependency(mat, tex);
    try svc.addDependency(mesh, mat);
    try svc.addDependency(mesh, mat); // duplicate is a no-op
    try testing.expectEqual(@as(usize, 1), svc.dependenciesOf(mesh).len);

    try testing.expectError(error.DependencyCycle, svc.addDependency(tex, mesh)); // would close a loop
    try testing.expectError(error.DependencyCycle, svc.addDependency(mat, mat));

    const users = try svc.dependentsOf(testing.allocator, tex);
    defer testing.allocator.free(users);
    try testing.expectEqual(@as(usize, 2), users.len); // mat and (transitively) mesh

    const before = svc.getVersion(mesh).?;
    try testing.expectEqual(@as(usize, 2), try svc.reloadAndInvalidate(tex, "t2"));
    try testing.expectEqual(before + 1, svc.getVersion(mesh).?);

    try testing.expect(!svc.unloadIfUnreferenced(tex)); // mat still uses it
    try testing.expect(svc.unloadIfUnreferenced(mesh));
    try testing.expect(svc.unloadIfUnreferenced(mat));
    try testing.expect(svc.unloadIfUnreferenced(tex));
    // A reused slot starts with no stale dependencies.
    const again = try svc.loadFromBytes("project://again.raw", "a");
    try testing.expectEqual(@as(usize, 0), svc.dependenciesOf(again).len);
}

test "async asset import publishes on host and transfers artifact ownership" {
    const TextImporter = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const out = try allocator.dupe(u8, raw);
            for (out) |*c| c.* = std.ascii.toUpper(c.*);
            return .{ .kind = try allocator.dupe(u8, "text/async"), .bytes = out };
        }
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "async", .extension = ".txt", .import_fn = TextImporter.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var request = try service.requestImport(&pool, "project://async.txt", "hello");
    defer request.deinit();
    try testing.expectEqual(assets.AssetRequestState.loading, request.state());
    try testing.expectEqual(@as(?assets.AssetHandle, null), try request.complete());
    try testing.expect(try pool.runOne());
    const handle = (try request.complete()).?;
    try testing.expectEqualStrings("HELLO", service.getBytes(handle).?);
    try testing.expectEqual(assets.AssetRequestState.loaded, request.state());
}

test "discarding a completed async import releases its unclaimed artifact" {
    const TextImporter = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "text/discarded"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "discard", .extension = ".discard", .import_fn = TextImporter.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var request = try service.requestImport(&pool, "project://discard.discard", "owned bytes");
    try testing.expectError(error.AssetImportAlreadyPending, service.requestImport(&pool, "project://discard.discard", "duplicate"));
    try testing.expect(try pool.runOne());
    request.deinit();
    var retry = try service.requestImport(&pool, "project://discard.discard", "retry");
    retry.deinit();
}

test "completed old request cannot clear a newer pending import for the same URI" {
    const Importer = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            if (std.mem.eql(u8, raw, "bad")) return error.InvalidSource;
            return .{ .kind = try allocator.dupe(u8, "test"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "generation", .extension = ".gen", .import_fn = Importer.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var old = try service.requestImport(&pool, "project://same.gen", "bad");
    try testing.expect(try pool.runOne());
    try testing.expectError(error.InvalidSource, old.complete());
    var newer = try service.requestImport(&pool, "project://same.gen", "good");
    old.deinit();
    try testing.expectError(error.AssetImportAlreadyPending, service.requestImport(&pool, "project://same.gen", "third"));
    newer.deinit();
}

var owned_import_calls: u32 = 0;

test "unregistering an importer waits for its owned tasks before callback unload" {
    const OwnedImporter = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            owned_import_calls += 1;
            return .{ .kind = try allocator.dupe(u8, "owned"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    owned_import_calls = 0;
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "owned", .extension = ".owned", .owner_id = 889, .import_fn = OwnedImporter.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();
    var request = try service.requestImport(&pool, "project://task.owned", "data");
    try testing.expectEqual(@as(usize, 1), service.unregisterImportersByOwner(889));
    try testing.expectEqual(@as(u32, 0), owned_import_calls);
    try testing.expectError(error.Canceled, request.complete());
    request.deinit();
}

test "finished owner imports release their TaskPool reference before pool destruction" {
    const Importer = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "owner"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "owner-lifetime", .extension = ".own", .owner_id = 811, .import_fn = Importer.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    var request = try service.requestImport(&pool, "project://done.own", "payload");
    try testing.expect(try pool.runOne());
    _ = try request.complete();
    request.deinit();
    pool.deinit();

    try testing.expectEqual(@as(usize, 1), service.unregisterImportersByOwner(811));
}

test "completed owner imports recycle TaskPool groups" {
    const Importer = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "owner-reuse"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "owner-reuse", .extension = ".reuse", .owner_id = 813, .import_fn = Importer.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    for (0..1000) |index| {
        var uri_buffer: [64]u8 = undefined;
        const uri = try std.fmt.bufPrint(&uri_buffer, "project://{d}.reuse", .{index});
        var request = try service.requestImport(&pool, uri, "payload");
        try testing.expect(try pool.runOne());
        _ = try request.complete();
        request.deinit();
    }

    try testing.expectEqual(@as(usize, 1), pool.group_slots.items.len);
    try testing.expectEqual(@as(usize, 1), pool.free_group_slots.items.len);
}

test "owner task group allocation failure recycles the created group" {
    const Importer = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "owner-oom"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var service = assets.AssetService.init(failing.allocator());
    defer service.deinit();
    try service.registerImporter(.{ .id = "owner-oom", .extension = ".oom", .owner_id = 814, .import_fn = Importer.import });
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, service.requestImport(&pool, "project://failure.oom", "payload"));
    try testing.expectEqual(@as(usize, 1), pool.group_slots.items.len);
    try testing.expectEqual(@as(usize, 1), pool.free_group_slots.items.len);

    failing.fail_index = std.math.maxInt(usize);
    var request = try service.requestImport(&pool, "project://recovered.oom", "payload");
    try testing.expect(try pool.runOne());
    _ = try request.complete();
    request.deinit();
    try testing.expectEqual(@as(usize, 1), pool.group_slots.items.len);
}

test "old asset requests cannot release a re-registered owner's task group" {
    const Importer = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            owned_import_calls += 1;
            return .{ .kind = try allocator.dupe(u8, "owner-reload"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    owned_import_calls = 0;
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    const descriptor = assets.ImporterDescriptor{
        .id = "owner-reload",
        .extension = ".reload",
        .owner_id = 812,
        .import_fn = Importer.import,
    };
    try service.registerImporter(descriptor);
    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var old = try service.requestImport(&pool, "project://old.reload", "old");
    try testing.expectEqual(@as(usize, 1), service.unregisterImportersByOwner(812));
    try service.registerImporter(descriptor);
    var current = try service.requestImport(&pool, "project://current.reload", "current");
    old.deinit();

    try testing.expectEqual(@as(usize, 1), service.unregisterImportersByOwner(812));
    try testing.expectError(error.Canceled, current.complete());
    try testing.expectEqual(@as(u32, 0), owned_import_calls);
    current.deinit();
}

test "typed asset payloads decode once and refresh atomically on reload" {
    const NumberImporter = struct {
        fn import(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "number"), .bytes = try allocator.dupe(u8, raw) };
        }
        fn decode(_: std.mem.Allocator, bytes: []const u8) !u32 {
            return try std.fmt.parseInt(u32, bytes, 10);
        }
        fn destroy(_: std.mem.Allocator, _: *u32) void {}
    };
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerImporter(.{ .id = "number", .extension = ".num", .import_fn = NumberImporter.import });
    const typed = try service.loadTypedFromBytes(u32, "project://count.num", "7", NumberImporter.decode, NumberImporter.destroy);
    try testing.expectEqual(@as(u32, 7), typed.get(&service).?.*);
    try service.reload(typed.raw, "42");
    try testing.expectEqual(@as(u32, 42), typed.get(&service).?.*);
    service.collectGarbage();
    try testing.expectEqual(@as(u32, 42), typed.get(&service).?.*);
}

test "AssetUri.parse handles schemes, default scheme, fragments, and invalid URIs" {
    const full = try assets.AssetUri.parse("project://models/hero.gltf#Mesh0");
    try testing.expectEqualStrings("project", full.scheme);
    try testing.expectEqualStrings("models/hero.gltf", full.path);
    try testing.expectEqualStrings("Mesh0", full.label.?);

    const mem = try assets.AssetUri.parse("memory://textures/albedo.png");
    try testing.expectEqualStrings("memory", mem.scheme);
    try testing.expectEqualStrings("textures/albedo.png", mem.path);
    try testing.expect(mem.label == null);

    const defaulted = try assets.AssetUri.parse("shaders/pbr.wgsl#Vert");
    try testing.expectEqualStrings("project", defaulted.scheme);
    try testing.expectEqualStrings("shaders/pbr.wgsl", defaulted.path);
    try testing.expectEqualStrings("Vert", defaulted.label.?);

    try testing.expectError(error.InvalidAssetUri, assets.AssetUri.parse(""));
    try testing.expectError(error.InvalidAssetUri, assets.AssetUri.parse("://a"));
    try testing.expectError(error.InvalidAssetUri, assets.AssetUri.parse("project://"));
    try testing.expectError(error.InvalidAssetUri, assets.AssetUri.parse("project://#Mesh0"));
    try testing.expectError(error.InvalidAssetUri, assets.AssetUri.parse("project://hero.gltf#"));
}

test "MemoryAssetSource, FilesystemAssetSource path traversal rejection, and source owner cleanup" {
    // Path normalization & traversal rejection
    try testing.expectError(error.PathTraversalRejected, assets.FilesystemAssetSource.normalizeRelativePath(testing.allocator, "../secret.txt"));
    try testing.expectError(error.PathTraversalRejected, assets.FilesystemAssetSource.normalizeRelativePath(testing.allocator, "a/../../secret.txt"));
    try testing.expectError(error.PathTraversalRejected, assets.FilesystemAssetSource.normalizeRelativePath(testing.allocator, "/etc/passwd"));
    try testing.expectError(error.PathTraversalRejected, assets.FilesystemAssetSource.normalizeRelativePath(testing.allocator, "C:\\secret.txt"));

    const clean = try assets.FilesystemAssetSource.normalizeRelativePath(testing.allocator, "models/./hero//mesh.bin");
    defer testing.allocator.free(clean);
    try testing.expectEqualStrings("models/hero/mesh.bin", clean);

    // FilesystemAssetSource real file read + mtime + exists via std.testing.io
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(testing.io, .{ .sub_path = "hello.txt", .data = "fs-content" });

    var tmp_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path_len = try tmp_dir.dir.realPath(testing.io, &tmp_path_buf);
    var fs_src = try assets.FilesystemAssetSource.init(testing.allocator, testing.io, tmp_path_buf[0..tmp_path_len]);
    defer fs_src.deinit();

    const fs_desc = fs_src.descriptor("fs", "project", 100, 0);
    try testing.expect(fs_desc.vtable.exists.?(fs_desc.context, "hello.txt"));
    try testing.expect(!fs_desc.vtable.exists.?(fs_desc.context, "../escape.txt"));
    try testing.expect(fs_desc.vtable.last_modified.?(fs_desc.context, "hello.txt") != null);
    const fs_bytes = try fs_desc.vtable.read(fs_desc.context, testing.allocator, "hello.txt");
    defer testing.allocator.free(fs_bytes);
    try testing.expectEqualStrings("fs-content", fs_bytes);
    try testing.expectEqual(@as(u64, 10), try fs_desc.vtable.length.?(fs_desc.context, "hello.txt"));
    var span: [2]u8 = undefined;
    try assets.sources.readRange(fs_desc, testing.allocator, "hello.txt", 3, &span, null, null);
    try testing.expectEqualStrings("co", &span);
    try testing.expect(fs_desc.vtable.revision.?(fs_desc.context, "hello.txt") != null);

    // MemoryAssetSource + priority + owner cleanup
    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("cfg.json", "{}");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem-low", "memory", 10, 501));
    try svc.registerSource(mem_src.descriptor("mem-high", "memory", 200, 502));
    try testing.expectEqualStrings("mem-high", svc.resolveSource("memory").?.id);
    try testing.expectEqual(@as(usize, 1), svc.unregisterSourcesByOwner(502));
    try testing.expectEqualStrings("mem-low", svc.resolveSource("memory").?.id);
    try testing.expectEqual(@as(usize, 1), svc.unregisterSourcesByOwner(501));
    try testing.expect(svc.resolveSource("memory") == null);
}

test "relative asset path normalization survives a deterministic hostile-input corpus" {
    const allocator = testing.allocator;
    const alphabet = "abcXYZ09._-/\\:\x00";
    var state: u32 = 0x9e3779b9;
    var input: [96]u8 = undefined;
    for (0..512) |_| {
        state = state *% 1664525 +% 1013904223;
        const len: usize = @intCast(state % input.len + 1);
        for (input[0..len]) |*byte| {
            state = state *% 1664525 +% 1013904223;
            byte.* = alphabet[state % alphabet.len];
        }

        const normalized = assets.FilesystemAssetSource.normalizeRelativePath(allocator, input[0..len]) catch |err| {
            switch (err) {
                error.OutOfMemory => return err,
                error.InvalidAssetPath, error.PathTraversalRejected => continue,
            }
        };
        defer allocator.free(normalized);
        try testing.expect(normalized.len > 0);
        try testing.expect(normalized[0] != '/' and normalized[0] != '\\');
        try testing.expect(std.mem.indexOfScalar(u8, normalized, 0) == null);
        try testing.expect(std.mem.indexOfScalar(u8, normalized, '\\') == null);
        var segments = std.mem.splitScalar(u8, normalized, '/');
        while (segments.next()) |segment| try testing.expect(!std.mem.eql(u8, segment, ".."));

        const normalized_again = try assets.FilesystemAssetSource.normalizeRelativePath(allocator, normalized);
        defer allocator.free(normalized_again);
        try testing.expectEqualStrings(normalized, normalized_again);
    }
}

test "relative asset path normalization reports allocation failures without partial output" {
    const allocator = testing.allocator;
    const path = "models/characters/hero/mesh.bin";
    var saw_oom = false;
    var saw_success = false;
    for (0..48) |offset| {
        var failing = testing.FailingAllocator.init(allocator, .{ .fail_index = std.math.maxInt(usize) });
        failing.fail_index = failing.alloc_index + offset;
        const normalized = assets.FilesystemAssetSource.normalizeRelativePath(failing.allocator(), path) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            continue;
        };
        try testing.expectEqualStrings(path, normalized);
        failing.allocator().free(normalized);
        saw_success = true;
        break;
    }
    try testing.expect(saw_oom);
    try testing.expect(saw_success);
}

test "AssetUri normalization is idempotent for bounded seeded URI mutations" {
    var prng = std.Random.DefaultPrng.init(0xA55E7_004);
    const random = prng.random();
    const segment_names = [_][]const u8{ "models", "hero", "mesh.glb", "textures", "albedo.png" };
    for (0..192) |_| {
        var raw: std.ArrayList(u8) = .empty;
        defer raw.deinit(testing.allocator);
        if (random.boolean()) {
            const scheme = if (random.boolean()) "Project" else "MEMORY";
            try raw.appendSlice(testing.allocator, scheme);
            try raw.appendSlice(testing.allocator, "://");
        }

        var depth: usize = 0;
        const count = 1 + random.uintLessThan(usize, 8);
        for (0..count) |index| {
            if (index > 0) {
                const separator: u8 = if (random.boolean()) '/' else '\\';
                try raw.append(testing.allocator, separator);
                if (random.boolean()) try raw.append(testing.allocator, separator);
            }
            switch (random.uintLessThan(u8, 5)) {
                0 => try raw.appendSlice(testing.allocator, "."),
                1 => if (depth > 0) {
                    try raw.appendSlice(testing.allocator, "..");
                    depth -= 1;
                } else {
                    const name = segment_names[random.uintLessThan(usize, segment_names.len)];
                    try raw.appendSlice(testing.allocator, name);
                    depth += 1;
                },
                else => {
                    const name = segment_names[random.uintLessThan(usize, segment_names.len)];
                    try raw.appendSlice(testing.allocator, name);
                    depth += 1;
                },
            }
        }
        if (depth == 0) try raw.appendSlice(testing.allocator, "/models/fallback.bin");
        if (random.boolean()) {
            try raw.append(testing.allocator, '#');
            try raw.appendSlice(testing.allocator, if (random.boolean()) "Mesh0" else "material_main");
        }
        try testing.expect(raw.items.len < 256);

        const normalized = try assets.AssetUri.normalize(testing.allocator, raw.items);
        defer testing.allocator.free(normalized);
        const parsed = try assets.AssetUri.parse(normalized);
        try testing.expect(std.mem.eql(u8, parsed.scheme, "project") or std.mem.eql(u8, parsed.scheme, "memory"));
        try testing.expect(parsed.path.len > 0);
        const normalized_again = try assets.AssetUri.normalize(testing.allocator, normalized);
        defer testing.allocator.free(normalized_again);
        try testing.expectEqualStrings(normalized, normalized_again);
    }
}

test "AssetUri normalization reports allocation failures and retries cleanly" {
    const uri = "Project://models/characters/./hero/../hero.glb#Mesh0";
    const expected = try assets.AssetUri.normalize(testing.allocator, uri);
    defer testing.allocator.free(expected);

    var completed = false;
    var fail_at: usize = 0;
    while (fail_at < 64 and !completed) : (fail_at += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_at });
        if (assets.AssetUri.normalize(failing.allocator(), uri)) |normalized| {
            defer failing.allocator().free(normalized);
            try testing.expectEqualStrings(expected, normalized);
            completed = true;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            failing.fail_index = std.math.maxInt(usize);
            const retry = try assets.AssetUri.normalize(failing.allocator(), uri);
            defer failing.allocator().free(retry);
            try testing.expectEqualStrings(expected, retry);
        }
    }
    try testing.expect(completed);
}

test "AssetLoaderVTable, sub-assets, relative dependencies, ImportSettings, diagnostics, and rollback" {
    const MaterialData = struct {
        scale: u32,
    };
    const ImportSettings = struct {
        scale: u32,
    };
    const GltfLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            if (std.mem.eql(u8, source, "fail-after-stage")) {
                _ = try ctx.addSubAsset("TempMesh", "mesh/raw", "temp");
                try ctx.addDiagnostic(.err, "simulated parse error");
                return error.SimulatedLoaderFailure;
            }

            const dep_uri = try ctx.resolveRelativeUri(ctx.temp_allocator, "textures/albedo.raw");
            _ = try ctx.loadDependency(dep_uri);

            _ = try ctx.addSubAsset("Mesh0", "mesh/raw", "vertex-data");
            const settings = ctx.getImportSettings(ImportSettings);
            const scale: u32 = if (settings) |s| s.scale else 1;
            _ = try ctx.addTypedSubAssetValue(MaterialData, "Material0", "material/typed", .{ .scale = scale * 2 });
            try ctx.setPrimaryTyped(MaterialData, "scene/gltf", .{ .scale = scale });
            try ctx.addDiagnostic(.info, "loaded gltf");
        }
    };
    const RawTexImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "tex/raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/textures/albedo.raw", "rgba");
    try mem_src.put("models/hero.gltf", "gltf-ok");
    try mem_src.put("models/broken.gltf", "fail-after-stage");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawTexImporter.importFn });
    const loader_vtable = assets.AssetLoaderVTable{ .load = GltfLoader.load };
    try svc.registerLoader(.{ .id = "gltf", .extension = ".gltf", .vtable = &loader_vtable });

    // Transactional rollback on failure: staged #TempMesh must not remain in service
    try testing.expectError(error.SimulatedLoaderFailure, svc.loadUri("memory://models/broken.gltf"));
    try testing.expect(!svc.uri_to_index.contains("memory://models/broken.gltf#TempMesh"));
    try testing.expect(!svc.uri_to_index.contains("memory://models/broken.gltf"));

    // Load with ImportSettings
    const typed_scene = try svc.loadWithSettings(MaterialData, "memory://models/hero.gltf", ImportSettings{ .scale = 5 });
    try testing.expectEqual(@as(u32, 5), typed_scene.get(&svc).?.scale);
    try testing.expect(svc.isLoadedWithDependencies(typed_scene.raw));
    try testing.expectEqual(assets.AssetLoadState.ready, svc.getLoadState(typed_scene.raw).?);
    try testing.expectEqual(assets.GpuResidencyState.cpu_only, svc.getGpuState(typed_scene.raw).?);
    try testing.expect(svc.setGpuState(typed_scene.raw, .gpu_ready));
    try testing.expectEqual(assets.GpuResidencyState.gpu_ready, svc.getGpuState(typed_scene.raw).?);
    try testing.expectEqual(@as(usize, 1), svc.getDiagnostics(typed_scene.raw).len);
    try testing.expectEqualStrings("loaded gltf", svc.getDiagnostics(typed_scene.raw)[0].message);

    // Sub-assets via parent handle & via #label URI
    const mesh_sub = svc.getSubAsset(typed_scene.raw, "Mesh0").?;
    try testing.expectEqualStrings("vertex-data", svc.getBytes(mesh_sub).?);
    const mesh_by_uri = try svc.loadUri("memory://models/hero.gltf#Mesh0");
    try testing.expectEqual(mesh_sub, mesh_by_uri);

    const mat_sub = svc.getSubAssetTyped(MaterialData, typed_scene.raw, "Material0").?;
    try testing.expectEqual(@as(u32, 10), mat_sub.get(&svc).?.scale);
}

test "retain/release refCount protects assets in unloadIfUnreferenced" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });

    const h = try svc.loadFromBytes("project://retained.raw", "data");
    try testing.expectEqual(@as(u32, 0), svc.refCount(h));
    try svc.retain(h);
    try svc.retain(h);
    try testing.expectEqual(@as(u32, 2), svc.refCount(h));
    try testing.expect(!svc.unloadIfUnreferenced(h));

    svc.release(h);
    try testing.expectEqual(@as(u32, 1), svc.refCount(h));
    try testing.expect(!svc.unloadIfUnreferenced(h));

    svc.release(h);
    try testing.expectEqual(@as(u32, 0), svc.refCount(h));
    try testing.expect(svc.unloadIfUnreferenced(h));
}

test "AssetEvent lifecycle and EventBus forwarding + hot reload polling" {
    const TextImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            if (std.mem.eql(u8, raw, "BAD")) return error.InvalidText;
            return .{ .kind = try allocator.dupe(u8, "text"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(assets.module());
    try app.initialize();

    var bus_events_received: usize = 0;
    const BusCounter = struct {
        fn onEvent(user_data: ?*anyopaque, env: engine.EventEnvelope) void {
            _ = env;
            const ptr: *usize = @ptrCast(@alignCast(user_data.?));
            ptr.* += 1;
        }
    };
    _ = try app.events.subscribe(999, "assets.event", BusCounter.onEvent, &bus_events_received);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("shader.wgsl", "v1");
    try mem_src.put("mat.json", "mat-v1");

    const svc = app.resources.get(assets.AssetService).?;
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "wgsl", .extension = ".wgsl", .import_fn = TextImp.importFn });
    try svc.registerImporter(.{ .id = "json", .extension = ".json", .import_fn = TextImp.importFn });

    const shader = try svc.loadUri("memory://shader.wgsl");
    const mat = try svc.loadUri("memory://mat.json");
    try svc.addDependency(mat, shader);

    var drained: std.ArrayList(assets.AssetEvent) = .empty;
    defer drained.deinit(testing.allocator);
    try svc.drainEvents(&drained);
    try testing.expect(drained.items.len >= 2);
    try testing.expectEqual(assets.AssetEventKind.added, drained.items[0].kind);
    drained.clearRetainingCapacity();

    // Failed hot reload preserves v1 and emits .failed
    try mem_src.put("shader.wgsl", "BAD");
    try testing.expectEqual(@as(usize, 0), try svc.pollHotReload());
    try testing.expectEqualStrings("v1", svc.getBytes(shader).?);
    try testing.expectEqual(@as(?u32, 1), svc.getVersion(shader));

    try svc.drainEvents(&drained);
    try testing.expectEqual(@as(usize, 1), drained.items.len);
    try testing.expectEqual(assets.AssetEventKind.failed, drained.items[0].kind);
    try testing.expectEqualStrings("InvalidText", drained.items[0].error_name.?);
    drained.clearRetainingCapacity();

    // Successful hot reload bumps shader + invalidates mat
    try mem_src.put("shader.wgsl", "v2");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqualStrings("v2", svc.getBytes(shader).?);
    try testing.expectEqual(@as(?u32, 2), svc.getVersion(shader));
    try testing.expectEqual(@as(?u32, 2), svc.getVersion(mat));

    try svc.drainEvents(&drained);
    try testing.expectEqual(@as(usize, 2), drained.items.len);
    try testing.expectEqual(assets.AssetEventKind.modified, drained.items[0].kind);
    try testing.expectEqual(assets.AssetEventKind.invalidated, drained.items[1].kind);

    try testing.expect(try svc.unload(mat));
    try testing.expect(try svc.unload(shader));
    _ = app.events.drain();
    try testing.expect(bus_events_received >= 5);
}

test "AssetProcessor and CookedAsset ZAST round-trip and CRC-32 corruption rejection" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw/mesh"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    const UpperProc = struct {
        fn process(_: *anyopaque, allocator: std.mem.Allocator, _: []const u8, input: []const u8) !assets.AssetArtifact {
            const out = try allocator.dupe(u8, input);
            for (out) |*c| c.* = std.ascii.toUpper(c.*);
            return .{ .kind = try allocator.dupe(u8, "cooked/mesh"), .bytes = out };
        }
    };

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });
    const proc_vtable = assets.AssetProcessorVTable{ .process = UpperProc.process };
    try svc.registerProcessor(.{ .id = "upper", .target_kind = "raw/mesh", .vtable = &proc_vtable });

    const dep = try svc.loadFromBytes("project://dep.raw", "tex");
    const mesh = try svc.loadFromBytes("project://mesh.raw", "verts");
    try svc.addDependency(mesh, dep);

    const cooked_bytes = try svc.cookAsset(testing.allocator, mesh);
    defer testing.allocator.free(cooked_bytes);

    // Corrupt a byte and verify CRC-32 rejection
    const corrupted = try testing.allocator.dupe(u8, cooked_bytes);
    defer testing.allocator.free(corrupted);
    corrupted[corrupted.len - 5] ^= 0xFF;
    try testing.expectError(error.CookedAssetCorrupted, assets.CookedAsset.loadCooked(testing.allocator, corrupted));

    // Bad magic & truncated
    corrupted[0] = 'X';
    try testing.expectError(error.InvalidCookedMagic, assets.CookedAsset.loadCooked(testing.allocator, corrupted));
    try testing.expectError(error.InvalidCookedAsset, assets.CookedAsset.loadCooked(testing.allocator, cooked_bytes[0..8]));

    // Valid round-trip loadCookedBytes without needing an importer
    var svc2 = assets.AssetService.init(testing.allocator);
    defer svc2.deinit();
    const dep2 = try svc2.commitImportedArtifact("project://dep.raw", .{
        .kind = try testing.allocator.dupe(u8, "raw/mesh"),
        .bytes = try testing.allocator.dupe(u8, "tex"),
    }, 1);
    const loaded_cooked = try svc2.loadCookedBytes("project://cooked_mesh.zast", cooked_bytes);
    try testing.expectEqualStrings("VERTS", svc2.getBytes(loaded_cooked).?);
    try testing.expect(svc2.dependsOn(loaded_cooked, dep2));
}

test "async requestLoad with AssetLoaderVTable runs I/O on TaskPool and commits on host" {
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("async/loader", source);
        }
    };
    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("async_scene.scn", "scene-bytes");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var req = try svc.requestLoad(&pool, "memory://async_scene.scn");
    defer req.deinit();
    try testing.expect(try pool.runOne());
    const h = (try req.complete()).?;
    try testing.expectEqualStrings("scene-bytes", svc.getBytes(h).?);
}

test "P0-01 & P0-02: OOM at every step of commitLoaderContext and addTypedSubAssetValue has zero leaks and zero double-frees" {
    const TypedSub = struct {
        buf: []u8,
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.free(self.buf);
        }
    };
    const OomLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            const sub_buf = try ctx.allocator.dupe(u8, source);
            var sub_moved = false;
            errdefer if (!sub_moved) ctx.allocator.free(sub_buf);
            // Ownership of sub_buf moves into TypedSub; addTypedSubAssetValue must not double-free on OOM.
            _ = try ctx.addTypedSubAssetValue(TypedSub, "Sub0", "sub/typed", .{ .buf = sub_buf });
            sub_moved = true;
            _ = try ctx.addSubAsset("Sub1", "sub/raw", "raw-bytes");
            try ctx.addDiagnostic(.info, "oom-diag");
            try ctx.setPrimaryBytes("oom/primary", source);
        }
    };

    var fail_index: usize = 0;
    while (fail_index < 80) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();

        var mem_src = assets.MemoryAssetSource.init(testing.allocator);
        defer mem_src.deinit();
        try mem_src.put("oom.scn", "payload");

        var svc = assets.AssetService.init(alloc);
        defer svc.deinit();
        svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0)) catch continue;
        const vtable = assets.AssetLoaderVTable{ .load = OomLoader.load };
        svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable }) catch continue;

        if (svc.loadUri("memory://oom.scn")) |h| {
            try testing.expectEqualStrings("payload", svc.getBytes(h).?);
            _ = svc.forceUnload(h);
            svc.collectGarbage();
        } else |_| {
            try testing.expect(!svc.uri_to_index.contains("memory://oom.scn"));
            try testing.expect(!svc.uri_to_index.contains("memory://oom.scn#Sub0"));
        }
    }
}

test "P0-03: circular dependency A -> B -> A during load returns CyclicAssetDependency" {
    const CycleLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            _ = try ctx.loadDependency(source);
            try ctx.setPrimaryBytes("cycle/node", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("a.cyc", "memory://b.cyc");
    try mem_src.put("b.cyc", "memory://a.cyc");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = CycleLoader.load };
    try svc.registerLoader(.{ .id = "cyc", .extension = ".cyc", .vtable = &vtable });

    try testing.expectError(error.CyclicAssetDependency, svc.loadUri("memory://a.cyc"));
    try testing.expect(!svc.uri_to_index.contains("memory://a.cyc"));
    try testing.expect(!svc.uri_to_index.contains("memory://b.cyc"));
}

test "P0-05: unregisterSourcesByOwner cancels and waits for in-flight async requestLoad" {
    const SourceCounter = struct {
        calls: u32 = 0,
        fn read(ctx: *anyopaque, allocator: std.mem.Allocator, _: []const u8) ![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return allocator.dupe(u8, "data");
        }
    };
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("async/src", source);
        }
    };

    var counter = SourceCounter{};
    const src_vtable = assets.AssetSourceVTable{ .read = SourceCounter.read };
    const ldr_vtable = assets.AssetLoaderVTable{ .load = Loader.load };

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(.{
        .id = "owned-src",
        .scheme = "owned",
        .owner_id = 901,
        .vtable = &src_vtable,
        .context = &counter,
    });
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .owner_id = 902, .vtable = &ldr_vtable });

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var req = try svc.requestLoad(&pool, "owned://scene.scn");
    try testing.expectEqual(@as(usize, 1), svc.unregisterSourcesByOwner(901));
    try testing.expectEqual(@as(u32, 0), counter.calls);
    try testing.expectError(error.Canceled, req.complete());
    req.deinit();
}

test "P1-01 & P1-02: hot reload reconciles sub-assets and replaces dependencies while preserving old on failure" {
    const SubLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            if (std.mem.eql(u8, source, "FAIL")) {
                _ = try ctx.addSubAsset("Temp", "mesh/raw", "bad");
                return error.SimulatedReloadFail;
            }
            if (std.mem.eql(u8, source, "v1")) {
                _ = try ctx.loadDependency("memory://dep1.raw");
                _ = try ctx.addSubAsset("Keep", "mesh/raw", "keep-v1");
                _ = try ctx.addSubAsset("RemoveMe", "mesh/raw", "gone-v1");
                try ctx.setPrimaryBytes("scene/bin", "primary-v1");
            } else {
                _ = try ctx.loadDependency("memory://dep2.raw");
                _ = try ctx.addSubAsset("Keep", "mesh/raw", "keep-v2");
                _ = try ctx.addSubAsset("Added", "mesh/raw", "added-v2");
                try ctx.setPrimaryBytes("scene/bin", "primary-v2");
            }
        }
    };
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("dep1.raw", "d1");
    try mem_src.put("dep2.raw", "d2");
    try mem_src.put("scene.scn", "v1");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });
    const ldr_vtable = assets.AssetLoaderVTable{ .load = SubLoader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &ldr_vtable });

    const parent = try svc.loadUri("memory://scene.scn");
    const keep_h = svc.getSubAsset(parent, "Keep").?;
    const remove_h = svc.getSubAsset(parent, "RemoveMe").?;
    try testing.expectEqualStrings("keep-v1", svc.getBytes(keep_h).?);
    try testing.expectEqual(@as(usize, 1), svc.dependenciesOf(parent).len);

    // Failed reload preserves primary, sub-assets, and versions
    try mem_src.put("scene.scn", "FAIL");
    try testing.expectEqual(@as(usize, 0), try svc.pollHotReload());
    try testing.expectEqualStrings("primary-v1", svc.getBytes(parent).?);
    try testing.expectEqualStrings("keep-v1", svc.getBytes(keep_h).?);
    try testing.expectEqualStrings("gone-v1", svc.getBytes(remove_h).?);

    // Successful reload preserves Keep handle, adds Added, retires RemoveMe, replaces deps
    try mem_src.put("scene.scn", "v2");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqualStrings("primary-v2", svc.getBytes(parent).?);
    try testing.expectEqual(keep_h, svc.getSubAsset(parent, "Keep").?);
    try testing.expectEqualStrings("keep-v2", svc.getBytes(keep_h).?);
    try testing.expectEqual(@as(?u32, 2), svc.getVersion(keep_h));
    try testing.expect(svc.getSubAsset(parent, "RemoveMe") == null);
    try testing.expect(svc.getBytes(remove_h) == null);
    const added_h = svc.getSubAsset(parent, "Added").?;
    try testing.expectEqualStrings("added-v2", svc.getBytes(added_h).?);

    const dep2_h = try svc.loadUri("memory://dep2.raw");
    try testing.expectEqual(@as(usize, 1), svc.dependenciesOf(parent).len);
    try testing.expectEqual(dep2_h, svc.dependenciesOf(parent)[0]);
}

test "P1-03 & P1-04: unload returns AssetInUse when retained, forceUnload bypasses, and unreferenced sub-assets clean up" {
    const SubLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            _ = try ctx.addSubAsset("ChildFree", "sub", "free");
            _ = try ctx.addSubAsset("ChildHeld", "sub", "held");
            try ctx.setPrimaryBytes("parent", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("p.scn", "p");
    try mem_src.put("observer.scn", "observer");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = SubLoader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });

    const parent = try svc.loadUri("memory://p.scn");
    const child_free = svc.getSubAsset(parent, "ChildFree").?;
    const child_held = svc.getSubAsset(parent, "ChildHeld").?;
    const observer = try svc.loadUri("memory://observer.scn");
    try svc.addDependency(observer, child_free);

    try svc.retain(parent);
    try testing.expectError(error.AssetInUse, svc.unload(parent));
    svc.release(parent);

    try svc.retain(child_held);
    try testing.expect(try svc.unload(parent));
    try testing.expect(svc.getBytes(child_free) != null);
    try testing.expect(svc.getBytes(child_held) != null);

    try testing.expect(try svc.unload(observer));
    try testing.expect(try svc.unload(child_free));
    try testing.expect(svc.getBytes(child_free) == null);

    try testing.expect(svc.forceUnload(child_held));
    try testing.expect(svc.getBytes(child_held) == null);
}

test "P1-05 & P1-06: AssetCodec typed cooking round-trip and MissingCookedDependency rejection" {
    const Vec2 = struct { x: u32, y: u32 };
    const Vec2Codec = struct {
        fn encode(allocator: std.mem.Allocator, raw_ptr: *const anyopaque) ![]u8 {
            const v: *const Vec2 = @ptrCast(@alignCast(raw_ptr));
            return std.fmt.allocPrint(allocator, "{d},{d}", .{ v.x, v.y });
        }
        fn decode(allocator: std.mem.Allocator, bytes: []const u8) !*anyopaque {
            var it = std.mem.splitScalar(u8, bytes, ',');
            const x = try std.fmt.parseInt(u32, it.next() orelse return error.InvalidVec2, 10);
            const y = try std.fmt.parseInt(u32, it.next() orelse return error.InvalidVec2, 10);
            const ptr = try allocator.create(Vec2);
            ptr.* = .{ .x = x, .y = y };
            return @ptrCast(ptr);
        }
        fn destroy(allocator: std.mem.Allocator, raw_ptr: *anyopaque) void {
            const v: *Vec2 = @ptrCast(@alignCast(raw_ptr));
            allocator.destroy(v);
        }
    };
    const Vec2Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            _ = try ctx.loadDependency("memory://dep.raw");
            try ctx.setPrimaryTyped(Vec2, "typed/vec2", .{ .x = 12, .y = 34 });
        }
    };
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    const codec = assets.AssetCodec{
        .id = "vec2.codec",
        .type_id = std.hash.Wyhash.hash(0, @typeName(Vec2)),
        .type_name = @typeName(Vec2),
        .kind = "typed/vec2",
        .encode = Vec2Codec.encode,
        .decode = Vec2Codec.decode,
        .destroy = Vec2Codec.destroy,
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("dep.raw", "d");
    try mem_src.put("pos.v2", "src");

    var svc1 = assets.AssetService.init(testing.allocator);
    defer svc1.deinit();
    try svc1.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc1.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });
    const vtable = assets.AssetLoaderVTable{ .load = Vec2Loader.load };
    try svc1.registerLoader(.{ .id = "v2", .extension = ".v2", .vtable = &vtable });
    try svc1.registerCodec(codec);

    const h1 = try svc1.loadUri("memory://pos.v2");
    const cooked_bytes = try svc1.cookAsset(testing.allocator, h1);
    defer testing.allocator.free(cooked_bytes);

    // Missing dependency must fail with error.MissingCookedDependency
    var svc_missing = assets.AssetService.init(testing.allocator);
    defer svc_missing.deinit();
    try svc_missing.registerCodec(codec);
    try testing.expectError(error.MissingCookedDependency, svc_missing.loadCookedBytes("memory://pos.zast", cooked_bytes));

    // With dependency present, loadCookedBytes reconstructs typed Vec2
    var svc2 = assets.AssetService.init(testing.allocator);
    defer svc2.deinit();
    try svc2.registerCodec(codec);
    _ = try svc2.commitImportedArtifact("memory://dep.raw", .{
        .kind = try testing.allocator.dupe(u8, "raw"),
        .bytes = try testing.allocator.dupe(u8, "d"),
    }, 1);
    const h2 = try svc2.loadCookedBytes("memory://pos.zast", cooked_bytes);
    const decoded = svc2.getTyped(Vec2, h2).?;
    try testing.expectEqual(@as(u32, 12), decoded.x);
    try testing.expectEqual(@as(u32, 34), decoded.y);
}

test "P1-07 & P1-08: ImportSettings mismatch rejected on cache hit and preserved across hot reload" {
    const Settings = struct { scale: u32 };
    const Data = struct { value: u32 };
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            const base = try std.fmt.parseInt(u32, source, 10);
            const s = ctx.getImportSettings(Settings);
            const scale: u32 = if (s) |cfg| cfg.scale else 1;
            try ctx.setPrimaryTyped(Data, "scaled/data", .{ .value = base * scale });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("item.dat", "3");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "dat", .extension = ".dat", .vtable = &vtable });

    const h = try svc.loadWithSettings(Data, "memory://item.dat", Settings{ .scale = 5 });
    try testing.expectEqual(@as(u32, 15), h.get(&svc).?.value);

    // Different settings for the same URI must be rejected
    try testing.expectError(error.ImportSettingsMismatch, svc.loadWithSettings(Data, "memory://item.dat", Settings{ .scale = 9 }));

    // Hot reload preserves original ImportSettings (scale = 5)
    try mem_src.put("item.dat", "4");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqual(@as(u32, 20), h.get(&svc).?.value);
}

test "P1-10: unregisterLoadersByOwner retires typed callbacks safely" {
    const Custom = struct {
        ptr: *u32,
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            allocator.destroy(self.ptr);
        }
    };
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            const p = try ctx.allocator.create(u32);
            p.* = 77;
            try ctx.setPrimaryTyped(Custom, "owned/typed", .{ .ptr = p });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("owned.typ", "x");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "owned", .extension = ".typ", .owner_id = 444, .vtable = &vtable });

    const h = try svc.load(Custom, "memory://owned.typ");
    try testing.expectEqual(@as(u32, 77), h.get(&svc).?.ptr.*);
    try testing.expectEqual(@as(usize, 1), svc.unregisterLoadersByOwner(444));
    try testing.expect(h.get(&svc) == null);
}

test "P1-12: FilesystemAssetSource rejects symlink escapes outside root_dir" {
    var root_tmp = testing.tmpDir(.{});
    defer root_tmp.cleanup();
    var outside_tmp = testing.tmpDir(.{});
    defer outside_tmp.cleanup();

    try outside_tmp.dir.writeFile(testing.io, .{ .sub_path = "secret.txt", .data = "secret" });
    var outside_buf: [std.fs.max_path_bytes]u8 = undefined;
    const outside_len = try outside_tmp.dir.realPath(testing.io, &outside_buf);
    const outside_secret = try std.fmt.allocPrint(testing.allocator, "{s}/secret.txt", .{outside_buf[0..outside_len]});
    defer testing.allocator.free(outside_secret);

    root_tmp.dir.symLink(testing.io, outside_secret, "escape.txt", .{}) catch {
        // Symlinks may be unsupported in some sandboxes; skip gracefully.
        return;
    };

    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try root_tmp.dir.realPath(testing.io, &root_buf);
    var fs_src = try assets.FilesystemAssetSource.init(testing.allocator, testing.io, root_buf[0..root_len]);
    defer fs_src.deinit();

    const desc = fs_src.descriptor("fs", "project", 100, 0);
    try testing.expect(!desc.vtable.exists.?(desc.context, "escape.txt"));
    try testing.expectError(error.PathTraversal, desc.vtable.read(desc.context, testing.allocator, "escape.txt"));
}

test "P2: normalizeUri, budgeted hot reload, and droppedEvents counter" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("a.raw", "1");
    try mem_src.put("b.raw", "2");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });

    const h1 = try svc.loadUri("MEMORY://sub/../a.raw");
    const h2 = try svc.loadUri("memory://./a.raw");
    try testing.expectEqual(h1, h2);
    const hb = try svc.loadUri("memory://b.raw");

    try mem_src.put("a.raw", "1b");
    try mem_src.put("b.raw", "2b");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(1));
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReloadBudgeted(1));
    try testing.expectEqualStrings("1b", svc.getBytes(h1).?);
    try testing.expectEqualStrings("2b", svc.getBytes(hb).?);
    try testing.expectEqual(@as(u64, 0), svc.droppedEvents());
}

test "Audit2 P0-01 & P1-01: swapReloadedLoaderContext survives assets reallocation and runs on_commit_remap" {
    const Model = struct {
        first_mesh: assets.AssetHandle,
        last_mesh: assets.AssetHandle,
    };
    const RemapHelper = struct {
        fn remap(_: ?*anyopaque, raw_primary: ?*anyopaque, table: assets.loader.HandleRemapTable) anyerror!void {
            const m: *Model = @ptrCast(@alignCast(raw_primary.?));
            m.first_mesh = table.remap(m.first_mesh);
            m.last_mesh = table.remap(m.last_mesh);
        }
    };
    const BigSubLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            const count = try std.fmt.parseInt(usize, source, 10);
            var first: assets.AssetHandle = .{ .index = 0, .generation = 0 };
            var last: assets.AssetHandle = .{ .index = 0, .generation = 0 };
            var i: usize = 0;
            while (i < count) : (i += 1) {
                const label = try std.fmt.allocPrint(ctx.temp_allocator, "Mesh{d}", .{i});
                const h = try ctx.addSubAsset(label, "mesh/raw", label);
                if (i == 0) first = h;
                last = h;
            }
            try ctx.setPrimaryTyped(Model, "scene/model", .{ .first_mesh = first, .last_mesh = last });
            ctx.setOnCommitRemap(RemapHelper.remap, null);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("big.scn", "2");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = BigSubLoader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });

    const h = try svc.loadUri("memory://big.scn");
    const m1 = svc.getTyped(Model, h).?;
    try testing.expectEqualStrings("Mesh0", svc.getBytes(m1.first_mesh).?);
    try testing.expectEqualStrings("Mesh1", svc.getBytes(m1.last_mesh).?);

    // Reload with 64 sub-assets so `self.assets.ensureUnusedCapacity` reallocates `assets.items`
    try mem_src.put("big.scn", "64");
    try svc.reloadUri("memory://big.scn");

    const m2 = svc.getTyped(Model, h).?;
    try testing.expectEqualStrings("Mesh0", svc.getBytes(m2.first_mesh).?);
    try testing.expectEqualStrings("Mesh63", svc.getBytes(m2.last_mesh).?);
    try testing.expectEqual(svc.getSubAsset(h, "Mesh63").?, m2.last_mesh);
}

test "hot reload plans live removed sub-assets safely across registry reallocation and stale handles" {
    const Model = struct {
        first_mesh: assets.AssetHandle,
        last_mesh: assets.AssetHandle,
    };
    const Loader = struct {
        fn remap(_: ?*anyopaque, raw_primary: ?*anyopaque, table: assets.loader.HandleRemapTable) anyerror!void {
            const model: *Model = @ptrCast(@alignCast(raw_primary.?));
            model.first_mesh = table.remap(model.first_mesh);
            model.last_mesh = table.remap(model.last_mesh);
        }

        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            const count: usize = if (std.mem.eql(u8, source, "old")) 2 else try std.fmt.parseInt(usize, source, 10);
            var first: assets.AssetHandle = .{ .index = 0, .generation = 0 };
            var last: assets.AssetHandle = .{ .index = 0, .generation = 0 };
            for (0..count) |i| {
                const label = if (std.mem.eql(u8, source, "old"))
                    try std.fmt.allocPrint(ctx.temp_allocator, "Old{d}", .{i})
                else
                    try std.fmt.allocPrint(ctx.temp_allocator, "Mesh{d}", .{i});
                const sub = try ctx.addSubAsset(label, "mesh/raw", label);
                if (i == 0) first = sub;
                last = sub;
            }
            try ctx.setPrimaryTyped(Model, "scene/model", .{ .first_mesh = first, .last_mesh = last });
            ctx.setOnCommitRemap(remap, null);
        }
    };

    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    try source.put("bundle.scn", "old");

    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerSource(source.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try service.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });

    const root = try service.loadUri("memory://bundle.scn");
    const old_model = service.getTyped(Model, root).?;
    try testing.expectEqualStrings("Old0", service.getBytes(old_model.first_mesh).?);
    try testing.expectEqualStrings("Old1", service.getBytes(old_model.last_mesh).?);

    // A stale entry in the parent's list must be skipped exactly like it is during commit.
    try service.assets.items[root.index].sub_assets.append(testing.allocator, .{ .index = std.math.maxInt(u32), .generation = 1 });
    try source.put("bundle.scn", "64");
    try service.reloadUri("memory://bundle.scn");

    const new_model = service.getTyped(Model, root).?;
    try testing.expectEqualStrings("Mesh0", service.getBytes(new_model.first_mesh).?);
    try testing.expectEqualStrings("Mesh63", service.getBytes(new_model.last_mesh).?);
    try testing.expectEqual(service.getSubAsset(root, "Mesh0").?, new_model.first_mesh);
    try testing.expectEqual(service.getSubAsset(root, "Mesh63").?, new_model.last_mesh);
}

test "asset load remap failure leaves primary and staged sub-assets unpublished" {
    const FailingLoader = struct {
        fn remap(_: ?*anyopaque, _: ?*anyopaque, _: assets.loader.HandleRemapTable) anyerror!void {
            return error.TestRemapFailure;
        }
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            _ = try ctx.addSubAsset("mesh", "mesh/raw", "payload");
            try ctx.setPrimaryBytes("scene/raw", "primary");
            ctx.setOnCommitRemap(remap, null);
        }
    };
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    try source.put("scene.test", "load");
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    try service.registerSource(source.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = FailingLoader.load };
    try service.registerLoader(.{ .id = "scene", .extension = ".test", .vtable = &vtable });

    try testing.expectError(error.TestRemapFailure, service.loadUri("memory://scene.test"));
    try testing.expect(service.uri_to_index.get("memory://scene.test") == null);
    try testing.expect(service.uri_to_index.get("memory://scene.test#mesh") == null);
}

test "Audit2 P0-02: OOM during commit with 120+ staged sub-assets has zero leaks and zero free_indices panic" {
    const ManySubLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            var i: usize = 0;
            while (i < 128) : (i += 1) {
                const label = try std.fmt.allocPrint(ctx.temp_allocator, "Sub{d}", .{i});
                _ = try ctx.addSubAsset(label, "sub/raw", label);
            }
            try ctx.setPrimaryBytes("scene/many", "ok");
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("many.scn", "go");

    // Measure total allocations in a clean run, then fail near the commit phase
    var probe_svc = assets.AssetService.init(testing.allocator);
    try probe_svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = ManySubLoader.load };
    try probe_svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });
    _ = try probe_svc.loadUri("memory://many.scn");
    probe_svc.deinit();

    // Test OOM at commit-phase allocation indices (every 5th index across the full range)
    var fail_index: usize = 0;
    while (fail_index < 600) : (fail_index += 5) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();

        var svc = assets.AssetService.init(alloc);
        defer svc.deinit();
        svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0)) catch continue;
        svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable }) catch continue;

        if (svc.loadUri("memory://many.scn")) |h| {
            try testing.expectEqualStrings("ok", svc.getBytes(h).?);
            _ = svc.forceUnload(h);
            svc.collectGarbage();
        } else |_| {
            try testing.expect(!svc.uri_to_index.contains("memory://many.scn"));
            try testing.expect(!svc.uri_to_index.contains("memory://many.scn#Sub0"));
        }
    }
}

test "Audit2 P0-03: FailingAllocator failing registerSourceTaskWaiter after submitOwned has zero double-free" {
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("async/p003", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("p003.scn", "data");

    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };

    var fail_index: usize = 0;
    while (fail_index < 30) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();

        var svc = assets.AssetService.init(alloc);
        defer svc.deinit();
        // Separate owners for source (501) and loader (502) to exercise registerSourceTaskWaiter
        svc.registerSource(mem_src.descriptor("mem", "memory", 100, 501)) catch continue;
        svc.registerLoader(.{ .id = "scn", .extension = ".scn", .owner_id = 502, .vtable = &vtable }) catch continue;

        var pool = engine.TaskPool.init(testing.allocator, testing.io, .{}) catch continue;
        defer pool.deinit();

        if (svc.requestLoad(&pool, "memory://p003.scn")) |req_val| {
            var req = req_val;
            _ = pool.runOne() catch {};
            _ = req.complete() catch {};
            req.deinit();
        } else |_| {}
    }
}

test "Audit2 P0-04: unregisterLoadersByOwner destroys unconsumed async PreparedLoad before unload" {
    const State = struct {
        var unloaded: bool = false;
        var destroyed_count: usize = 0;
    };
    State.unloaded = false;
    State.destroyed_count = 0;

    const PluginPayload = struct {
        buf: []u8,
        pub fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            // Assert plugin is still loaded when destroy runs!
            std.debug.assert(!State.unloaded);
            State.destroyed_count += 1;
            allocator.free(self.buf);
        }
    };
    const PluginLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            const copy = try ctx.allocator.dupe(u8, source);
            errdefer ctx.allocator.free(copy);
            try ctx.setPrimaryTyped(PluginPayload, "plugin/typed", .{ .buf = copy });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("plugin.plug", "hello-plugin");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = PluginLoader.load };
    try svc.registerLoader(.{ .id = "plug", .extension = ".plug", .owner_id = 777, .vtable = &vtable });

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var req = try svc.requestLoad(&pool, "memory://plugin.plug");
    defer req.deinit();

    // Worker completes PreparedLoad BEFORE unregisterLoadersByOwner runs
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.AssetRequestState.ready, req.state());

    // Unload plugin BEFORE req.complete() / req.deinit()
    try testing.expectEqual(@as(usize, 1), svc.unregisterLoadersByOwner(777));
    State.unloaded = true;

    // Payload must already have been destroyed while plugin was still loaded
    try testing.expectEqual(@as(usize, 1), State.destroyed_count);
    try testing.expectEqual(assets.AssetRequestState.cancelled, req.state());
    try testing.expectError(error.Canceled, req.complete());
}

test "Audit2 P0-05 & P1-07: loadWithOwnedSettings cleans up owner-bound settings callbacks on unregisterLoadersByOwner" {
    const State = struct {
        var destroyed: bool = false;
    };
    State.destroyed = false;

    const PtrSettings = struct {
        label: []const u8,
    };
    const SettingsAdapter = struct {
        fn clone(allocator: std.mem.Allocator, src: *const anyopaque) !*anyopaque {
            const s: *const PtrSettings = @ptrCast(@alignCast(src));
            const copy = try allocator.create(PtrSettings);
            errdefer allocator.destroy(copy);
            copy.* = .{ .label = try allocator.dupe(u8, s.label) };
            return @ptrCast(copy);
        }
        fn destroy(allocator: std.mem.Allocator, ptr: *anyopaque) void {
            State.destroyed = true;
            const s: *PtrSettings = @ptrCast(@alignCast(ptr));
            allocator.free(s.label);
            allocator.destroy(s);
        }
    };
    const OutData = struct { len: usize };
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            const s = ctx.getImportSettings(PtrSettings).?;
            try ctx.setPrimaryTyped(OutData, "owned/out", .{ .len = s.label.len });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("cfg.set", "x");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "set", .extension = ".set", .owner_id = 888, .vtable = &vtable });

    const h = try svc.loadWithOwnedSettings(
        OutData,
        "memory://cfg.set",
        PtrSettings{ .label = "custom" },
        12345,
        888,
        SettingsAdapter.clone,
        SettingsAdapter.destroy,
    );
    try testing.expectEqual(@as(usize, 6), h.get(&svc).?.len);
    try testing.expect(!State.destroyed);

    _ = svc.unregisterLoadersByOwner(888);
    try testing.expect(State.destroyed);
}

test "Audit2 P1-04 & P1-05: cookAsset rejects uncodec'd typed assets and invalid dependencies" {
    const RawImp = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            return .{ .kind = try allocator.dupe(u8, "raw"), .bytes = try allocator.dupe(u8, raw) };
        }
    };
    const Uncodec = struct { val: u32 };
    const UncodecLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(Uncodec, "typed/uncodec", .{ .val = 99 });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("u.unc", "x");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "raw", .extension = ".raw", .import_fn = RawImp.importFn });
    const vtable = assets.AssetLoaderVTable{ .load = UncodecLoader.load };
    try svc.registerLoader(.{ .id = "unc", .extension = ".unc", .vtable = &vtable });

    // P1-04: typed asset without registered AssetCodec must fail with AssetCodecNotFound
    const typed_h = try svc.loadUri("memory://u.unc");
    try testing.expectError(error.AssetCodecNotFound, svc.cookAsset(testing.allocator, typed_h));

    // P1-05: asset with unloaded/dead dependency must fail with InvalidCookedDependency
    const dep = try svc.loadFromBytes("memory://dep.raw", "d");
    const main_h = try svc.loadFromBytes("memory://main.raw", "m");
    try svc.addDependency(main_h, dep);
    try testing.expect(try svc.unload(dep));
    try testing.expectError(error.InvalidCookedDependency, svc.cookAsset(testing.allocator, main_h));
}

test "Audit2 P1-08: async requestLoad preserves source_last_modified for pollHotReload" {
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("async/hot", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("hot.scn", "v1");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .vtable = &vtable });

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var req = try svc.requestLoad(&pool, "memory://hot.scn");
    defer req.deinit();
    try testing.expect(try pool.runOne());
    const h = (try req.complete()).?;
    try testing.expectEqualStrings("v1", svc.getBytes(h).?);

    // Update source in MemoryAssetSource (bumps mtime) and verify pollHotReload detects it
    try mem_src.put("hot.scn", "v2");
    try testing.expectEqual(@as(usize, 1), try svc.pollHotReload());
    try testing.expectEqualStrings("v2", svc.getBytes(h).?);
}

test "Audit3 P0-01: async requestLoad with separate loader and source owners unloads without UAF" {
    const Loader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("async/p001", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("dual_owner.scn", "payload");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 702));
    const vtable = assets.AssetLoaderVTable{ .load = Loader.load };
    try svc.registerLoader(.{ .id = "scn", .extension = ".scn", .owner_id = 701, .vtable = &vtable });

    var pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    defer pool.deinit();

    var req = try svc.requestLoad(&pool, "memory://dual_owner.scn");
    // Complete task on worker before unloading owners
    try testing.expect(try pool.runOne());
    try testing.expectEqual(assets.AssetRequestState.ready, req.state());

    // Unload Plugin A (loader owner 701) first, then Plugin B (source owner 702), then req.deinit()
    try testing.expectEqual(@as(usize, 1), svc.unregisterLoadersByOwner(701));
    try testing.expectEqual(@as(usize, 1), svc.unregisterSourcesByOwner(702));
    try testing.expectEqual(assets.AssetRequestState.cancelled, req.state());
    req.deinit();
}

test "Audit3 P0-02: reloadUri preserves existing_version on failure after assets reallocation" {
    const State = struct {
        var should_fail: bool = false;
    };
    State.should_fail = false;

    const DepLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            try ctx.setPrimaryBytes("dep/raw", source);
        }
    };
    const MainLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
            if (State.should_fail) {
                // Load enough new dependencies to force `self.assets` reallocation before failing
                var i: usize = 0;
                while (i < 64) : (i += 1) {
                    const dep_uri = try std.fmt.allocPrint(ctx.temp_allocator, "memory://dep_{d}.dep", .{i});
                    _ = try ctx.loadDependency(dep_uri);
                }
                return error.SimulatedReloadFailure;
            }
            try ctx.setPrimaryBytes("main/raw", source);
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("main.main", "v1");
    var i: usize = 0;
    while (i < 64) : (i += 1) {
        const name = try std.fmt.allocPrint(testing.allocator, "dep_{d}.dep", .{i});
        defer testing.allocator.free(name);
        try mem_src.put(name, "dep");
    }

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const dep_vtable = assets.AssetLoaderVTable{ .load = DepLoader.load };
    const main_vtable = assets.AssetLoaderVTable{ .load = MainLoader.load };
    try svc.registerLoader(.{ .id = "dep", .extension = ".dep", .vtable = &dep_vtable });
    try svc.registerLoader(.{ .id = "main", .extension = ".main", .vtable = &main_vtable });

    const h = try svc.loadUri("memory://main.main");
    try testing.expectEqual(@as(?u32, 1), svc.getVersion(h));

    // Drain initial events
    var events: std.ArrayList(assets.AssetEvent) = .empty;
    defer events.deinit(testing.allocator);
    try svc.drainEvents(&events);
    events.clearRetainingCapacity();

    // Trigger failing reload that reallocates `self.assets`
    State.should_fail = true;
    try testing.expectError(error.SimulatedReloadFailure, svc.reloadUri("memory://main.main"));

    try svc.drainEvents(&events);
    var saw_failed = false;
    for (events.items) |ev| {
        if (ev.kind == .failed and std.mem.eql(u8, ev.uri, "memory://main.main")) {
            try testing.expectEqual(h, ev.handle);
            try testing.expectEqual(@as(u32, 1), ev.version);
            saw_failed = true;
        }
    }
    try testing.expect(saw_failed);
    svc.collectGarbage();
}

test "Audit3 P1-06: unregisterLoadersByOwner invalidates load_state and cache lookup for typed assets" {
    const AssetData = struct {
        value: u32,
    };
    const LoaderV1 = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(AssetData, "typed/p106", .{ .value = 10 });
        }
    };
    const LoaderV2 = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(AssetData, "typed/p106", .{ .value = 20 });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("item.p106", "data");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    const vt1 = assets.AssetLoaderVTable{ .load = LoaderV1.load };
    try svc.registerLoader(.{ .id = "v1", .extension = ".p106", .owner_id = 901, .vtable = &vt1 });

    const th1 = try svc.load(AssetData, "memory://item.p106");
    try testing.expectEqual(@as(u32, 10), th1.get(&svc).?.value);
    try testing.expectEqual(assets.AssetLoadState.ready, svc.getLoadState(th1.raw).?);
    try testing.expect(svc.isLoadedWithDependencies(th1.raw));

    // Unload loader owner 901: typed payload destroyed, state becomes .failed, cache entry removed
    try testing.expectEqual(@as(usize, 1), svc.unregisterLoadersByOwner(901));
    try testing.expectEqual(assets.AssetLoadState.failed, svc.getLoadState(th1.raw).?);
    try testing.expect(!svc.isLoadedWithDependencies(th1.raw));
    try testing.expect(svc.getTyped(AssetData, th1.raw) == null);

    // Re-register new provider and re-load cleanly
    const vt2 = assets.AssetLoaderVTable{ .load = LoaderV2.load };
    try svc.registerLoader(.{ .id = "v2", .extension = ".p106", .owner_id = 902, .vtable = &vt2 });

    const th2 = try svc.load(AssetData, "memory://item.p106");
    try testing.expectEqual(@as(u32, 20), th2.get(&svc).?.value);
    try testing.expectEqual(assets.AssetLoadState.ready, svc.getLoadState(th2.raw).?);
    try testing.expect(svc.isLoadedWithDependencies(th2.raw));
}

test "Audit4 P1-01: unloading invalidated asset does not evict newer valid asset at same URI" {
    const TestAsset = struct {
        value: u32,
    };
    const Loader1 = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(TestAsset, "typed/p101", .{ .value = 111 });
        }
    };
    const Loader2 = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(TestAsset, "typed/p101", .{ .value = 222 });
        }
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("shared/model.bin", "payload");

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));

    const vt1 = assets.AssetLoaderVTable{ .load = Loader1.load };
    try svc.registerLoader(.{ .id = "loader1", .extension = ".bin", .owner_id = 801, .vtable = &vt1 });

    // Load Asset A at URI "memory://shared/model.bin" with Loader 1 (owner = 801)
    const a = try svc.load(TestAsset, "memory://shared/model.bin");
    try testing.expectEqual(@as(u32, 111), a.get(&svc).?.value);

    // Unload Loader 1, invalidating A and removing the URI from uri_to_index
    try testing.expectEqual(@as(usize, 1), svc.unregisterLoadersByOwner(801));
    try testing.expectEqual(assets.AssetLoadState.failed, svc.getLoadState(a.raw).?);

    // Register Loader 2 (owner = 802) and load Asset B at the same URI
    const vt2 = assets.AssetLoaderVTable{ .load = Loader2.load };
    try svc.registerLoader(.{ .id = "loader2", .extension = ".bin", .owner_id = 802, .vtable = &vt2 });

    const b = try svc.load(TestAsset, "memory://shared/model.bin");
    try testing.expectEqual(@as(u32, 222), b.get(&svc).?.value);
    try testing.expect(a.raw.index != b.raw.index);

    // Force-unload Asset A: must NOT evict Asset B from uri_to_index
    try testing.expect(svc.forceUnload(a.raw));

    // Verify Asset B is still alive, still mapped in uri_to_index, and load() returns Asset B
    try testing.expectEqual(assets.AssetLoadState.ready, svc.getLoadState(b.raw).?);
    try testing.expect(svc.isLoadedWithDependencies(b.raw));
    try testing.expectEqual(@as(u32, 222), b.get(&svc).?.value);
    try testing.expectEqual(@as(?u32, b.raw.index), svc.uri_to_index.get("memory://shared/model.bin"));

    const b_again = try svc.load(TestAsset, "memory://shared/model.bin");
    try testing.expectEqual(b.raw, b_again.raw);
    try testing.expectEqual(@as(u32, 222), b_again.get(&svc).?.value);
}

test "asset dependency readiness visits shared DAG nodes once and fails safely on scratch OOM" {
    const RawImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const kind = try allocator.dupe(u8, "raw-dag");
            errdefer allocator.free(kind);
            return .{ .kind = kind, .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var svc = assets.AssetService.init(failing.allocator());
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw-dag", .extension = ".dag", .import_fn = RawImporter.importFn });

    var handles: [32]assets.AssetHandle = undefined;
    for (&handles, 0..) |*handle, index| {
        const uri = try std.fmt.allocPrint(testing.allocator, "memory://node-{d}.dag", .{index});
        defer testing.allocator.free(uri);
        handle.* = try svc.loadFromBytes(uri, "ready");
    }
    for (2..handles.len) |index| {
        try svc.addDependency(handles[index], handles[index - 1]);
        try svc.addDependency(handles[index], handles[index - 2]);
    }

    try testing.expect(svc.isLoadedWithDependencies(handles[handles.len - 1]));
    failing.fail_index = failing.alloc_index;
    try testing.expect(!svc.isLoadedWithDependencies(handles[handles.len - 1]));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(svc.isLoadedWithDependencies(handles[handles.len - 1]));
}

test "ZG-036: ready leaf and invalid handles allocate nothing, and sparse/deep/cycle readiness holds" {
    const RawImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const kind = try allocator.dupe(u8, "raw-zg036");
            errdefer allocator.free(kind);
            return .{ .kind = kind, .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var svc = assets.AssetService.init(failing.allocator());
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw-zg036", .extension = ".r36", .import_fn = RawImporter.importFn });

    const leaf = try svc.loadFromBytes("memory://leaf.r36", "leaf");
    var chain: [256]assets.AssetHandle = undefined;
    for (&chain, 0..) |*h, i| {
        const uri = try std.fmt.allocPrint(testing.allocator, "memory://chain-{d}.r36", .{i});
        defer testing.allocator.free(uri);
        h.* = try svc.loadFromBytes(uri, "node");
        if (i > 0) try svc.addDependency(h.*, chain[i - 1]);
    }

    // Create and unload filler slots to produce a sparse registry with generation reuse.
    var fillers: [128]assets.AssetHandle = undefined;
    for (&fillers, 0..) |*h, i| {
        const uri = try std.fmt.allocPrint(testing.allocator, "memory://filler-{d}.r36", .{i});
        defer testing.allocator.free(uri);
        h.* = try svc.loadFromBytes(uri, "tmp");
    }
    const stale_filler = fillers[0];
    for (fillers) |h| try testing.expect(svc.forceUnload(h));
    svc.collectGarbage();
    const reused = try svc.loadFromBytes("memory://reused.r36", "reused");

    // Ready leaf, stale handle, and out-of-range handle must make zero allocations.
    const allocs_before = failing.alloc_index;
    failing.fail_index = allocs_before;
    try testing.expect(svc.isLoadedWithDependencies(leaf));
    try testing.expect(!svc.isLoadedWithDependencies(stale_filler));
    try testing.expect(!svc.isLoadedWithDependencies(.{ .index = 999_999, .generation = 1 }));
    try testing.expectEqual(allocs_before, failing.alloc_index);

    // Deep chain (256) in sparse registry succeeds repeatedly and rejects broken dependency/generation reuse.
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(svc.isLoadedWithDependencies(chain[chain.len - 1]));
    try testing.expect(svc.isLoadedWithDependencies(chain[chain.len - 1]));

    // Depending on an unloaded handle or stale generation must return false.
    const broken_root = try svc.loadFromBytes("memory://broken.r36", "b");
    try svc.addDependency(broken_root, reused);
    try testing.expect(svc.isLoadedWithDependencies(broken_root));
    try testing.expect(svc.forceUnload(reused));
    try testing.expect(!svc.isLoadedWithDependencies(broken_root));
    // Reusing the same slot bumps generation; stale edge must remain false.
    _ = try svc.loadFromBytes("memory://reused-again.r36", "r2");
    try testing.expect(!svc.isLoadedWithDependencies(broken_root));

    // Unexpected cycle must return false.
    const c_a = try svc.loadFromBytes("memory://cycle-a.r36", "a");
    const c_b = try svc.loadFromBytes("memory://cycle-b.r36", "b");
    try svc.addDependency(c_a, c_b);
    try svc.assets.items[c_b.index].dependencies.append(failing.allocator(), c_a);
    try testing.expect(!svc.isLoadedWithDependencies(c_a));
}

test "ZG-036: readiness uses sparse map branch above dense threshold and handles OOM/cycles" {
    const RawImporter = struct {
        fn importFn(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
            const kind = try allocator.dupe(u8, "raw-zg036-big");
            errdefer allocator.free(kind);
            return .{ .kind = kind, .bytes = try allocator.dupe(u8, raw) };
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var svc = assets.AssetService.init(failing.allocator());
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "raw-zg036-big", .extension = ".r36b", .import_fn = RawImporter.importFn });

    var uri_buf: [48]u8 = undefined;
    var dag: [20]assets.AssetHandle = undefined;
    for (&dag, 0..) |*h, i| {
        const uri = try std.fmt.bufPrint(&uri_buf, "memory://big-dag-{d}.r36b", .{i});
        h.* = try svc.loadFromBytes(uri, "x");
        if (i >= 2) {
            try svc.addDependency(h.*, dag[i - 1]);
            try svc.addDependency(h.*, dag[i - 2]);
        }
    }
    for (0..16_400) |i| {
        const uri = try std.fmt.bufPrint(&uri_buf, "memory://pad-{d}.r36b", .{i});
        _ = try svc.loadFromBytes(uri, "p");
    }

    const root = dag[dag.len - 1];
    try testing.expect(svc.assets.items.len > 16_384);
    try testing.expect(svc.isLoadedWithDependencies(root));

    // OOM on every scratch allocation boundary in the >16_384 hash-map branch must fail cleanly.
    const start_idx = failing.alloc_index;
    failing.fail_index = start_idx;
    try testing.expect(!svc.isLoadedWithDependencies(root));
    failing.fail_index = start_idx + 1;
    try testing.expect(!svc.isLoadedWithDependencies(root));
    failing.fail_index = std.math.maxInt(usize);
    try testing.expect(svc.isLoadedWithDependencies(root));

    // Cycle in the >16_384 branch must return false.
    try svc.assets.items[dag[1].index].dependencies.append(failing.allocator(), root);
    try testing.expect(!svc.isLoadedWithDependencies(root));
}

const SaveVec2 = struct { x: u32, y: u32 };

const SaveVec2Codec = struct {
    fn encode(allocator: std.mem.Allocator, raw: *const anyopaque) anyerror![]u8 {
        const v: *const SaveVec2 = @ptrCast(@alignCast(raw));
        var out: [8]u8 = undefined;
        std.mem.writeInt(u32, out[0..4], v.x, .little);
        std.mem.writeInt(u32, out[4..8], v.y, .little);
        return allocator.dupe(u8, &out);
    }
    fn decode(allocator: std.mem.Allocator, bytes: []const u8) anyerror!*anyopaque {
        if (bytes.len != 8) return error.InvalidSaveVec2;
        const v = try allocator.create(SaveVec2);
        v.* = .{ .x = std.mem.readInt(u32, bytes[0..4], .little), .y = std.mem.readInt(u32, bytes[4..8], .little) };
        return @ptrCast(v);
    }
    fn destroy(allocator: std.mem.Allocator, raw: *anyopaque) void {
        allocator.destroy(@as(*SaveVec2, @ptrCast(@alignCast(raw))));
    }
};

test "a generated asset is cooked to a file and loaded back by a later run" {
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    const path = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "generated", "gen.zast" });
    defer testing.allocator.free(path);
    const missing = try std.fs.path.join(testing.allocator, &.{ ".zig-cache/tmp", &temp.sub_path, "generated", "missing.zast" });
    defer testing.allocator.free(missing);

    const GenLoader = struct {
        fn load(ctx: *assets.AssetLoadContext, _: []const u8) !void {
            try ctx.setPrimaryTyped(SaveVec2, "typed/save_vec2", .{ .x = 12, .y = 34 });
        }
    };
    const vtable = assets.AssetLoaderVTable{ .load = GenLoader.load };
    const codec = assets.AssetCodec{
        .id = "save_vec2.codec",
        .type_id = std.hash.Wyhash.hash(0, @typeName(SaveVec2)),
        .type_name = @typeName(SaveVec2),
        .kind = "typed/save_vec2",
        .encode = SaveVec2Codec.encode,
        .decode = SaveVec2Codec.decode,
        .destroy = SaveVec2Codec.destroy,
    };

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("gen.v2", "x");

    var first = assets.AssetService.init(testing.allocator);
    defer first.deinit();
    try first.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try first.registerLoader(.{ .id = "gen", .extension = ".v2", .vtable = &vtable });
    try first.registerCodec(codec);
    const generated = try first.loadUri("memory://gen.v2");
    try first.saveCookedFile(testing.io, generated, path);

    // A second service with only the codec registered reads the saved file, without the loader or the source.
    var second = assets.AssetService.init(testing.allocator);
    defer second.deinit();
    try second.registerCodec(codec);
    const loaded = try second.loadCookedFile(testing.io, "memory://gen.zast", path, 1 << 20);
    const value = second.getTyped(SaveVec2, loaded).?;
    try testing.expectEqual(@as(u32, 12), value.x);
    try testing.expectEqual(@as(u32, 34), value.y);

    try testing.expectError(error.FileNotFound, second.loadCookedFile(testing.io, "memory://gone.zast", missing, 1 << 20));
}

test "range reads copy only the requested span and the saver keeps the previous file on failure" {
    var mem = assets.MemoryAssetSource.init(testing.allocator);
    defer mem.deinit();
    try mem.put("pack.bin", "abcdefgh");
    const desc = mem.descriptor("mem", "memory", 100, 0);
    var span: [3]u8 = undefined;
    try assets.sources.readRange(desc, testing.allocator, "pack.bin", 2, &span, null, null);
    try testing.expectEqualStrings("cde", &span);
    const Cancel = struct {
        fn always(_: ?*anyopaque) bool {
            return true;
        }
    };
    try testing.expectError(error.ReadCancelled, assets.sources.readRange(desc, testing.allocator, "pack.bin", 0, &span, Cancel.always, null));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/saved.bin", .{path_buf[0..dir_len]});
    defer testing.allocator.free(path);

    const Write = struct {
        bytes: []const u8,
        fail: bool = false,
        fn serialize(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail) return error.SerializeFailed;
            return allocator.dupe(u8, self.bytes);
        }
    };
    var first: Write = .{ .bytes = "one" };
    try assets.saver.save(testing.allocator, Write.serialize, &first, .{ .io = testing.io, .path = path }, .replace);
    var failed: Write = .{ .bytes = "two", .fail = true };
    try testing.expectError(error.SerializeFailed, assets.saver.save(testing.allocator, Write.serialize, &failed, .{ .io = testing.io, .path = path }, .replace));
    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(16));
    defer testing.allocator.free(kept);
    try testing.expectEqualStrings("one", kept);
    try testing.expectError(error.DestinationExists, assets.saver.save(testing.allocator, Write.serialize, &first, .{ .io = testing.io, .path = path }, .keep_existing));
}

test "a generated mesh is saved to memory and disk, reopened, and kept after a failed write" {
    const Mesh = struct {
        positions: [3]f32,
        indices: [3]u32,
    };
    const generated = Mesh{ .positions = .{ 0, 1, 0 }, .indices = .{ 0, 1, 2 } };
    const Codec = struct {
        mesh: Mesh,
        fail: bool = false,
        fn serialize(ctx: ?*anyopaque, allocator: std.mem.Allocator) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            if (self.fail) return error.SerializeFailed;
            const bytes = try allocator.alloc(u8, @sizeOf(Mesh));
            @memcpy(bytes, std.mem.asBytes(&self.mesh));
            return bytes;
        }
        fn decode(bytes: []const u8) Mesh {
            var mesh: Mesh = undefined;
            @memcpy(std.mem.asBytes(&mesh), bytes[0..@sizeOf(Mesh)]);
            return mesh;
        }
    };

    var writer: Codec = .{ .mesh = generated };
    const memory = try assets.saver.saveMemory(testing.allocator, Codec.serialize, &writer);
    defer testing.allocator.free(memory);
    const from_memory = Codec.decode(memory);
    try testing.expectEqual(generated.positions, from_memory.positions);
    try testing.expectEqual(generated.indices, from_memory.indices);

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(testing.io, &path_buf);
    const path = try std.fmt.allocPrint(testing.allocator, "{s}/mesh.bin", .{path_buf[0..dir_len]});
    defer testing.allocator.free(path);
    try assets.saver.save(testing.allocator, Codec.serialize, &writer, .{ .io = testing.io, .path = path }, .replace);
    const disk = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64));
    defer testing.allocator.free(disk);
    const from_disk = Codec.decode(disk);
    try testing.expectEqual(generated.positions, from_disk.positions);

    var failed: Codec = .{ .mesh = .{ .positions = .{ 9, 9, 9 }, .indices = .{ 2, 1, 0 } }, .fail = true };
    try testing.expectError(error.SerializeFailed, assets.saver.save(testing.allocator, Codec.serialize, &failed, .{ .io = testing.io, .path = path }, .replace));
    const kept = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(64));
    defer testing.allocator.free(kept);
    try testing.expectEqualSlices(u8, disk, kept);
}

test "a ranged load fails when the source revision changes between reads" {
    const Changing = struct {
        bytes: []const u8 = "abcdefgh",
        revision: u64 = 1,
        reads: u32 = 0,

        fn descriptor(self: *@This()) assets.AssetSourceDescriptor {
            return .{ .id = "changing", .scheme = "memory", .priority = 100, .vtable = &vtable, .context = @ptrCast(self) };
        }
        const vtable = assets.AssetSourceVTable{
            .read = readImpl,
            .length = lengthImpl,
            .read_range = readRangeImpl,
            .revision = revisionImpl,
        };
        fn readImpl(ctx: *anyopaque, allocator: std.mem.Allocator, _: []const u8) anyerror![]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return allocator.dupe(u8, self.bytes);
        }
        fn lengthImpl(ctx: *anyopaque, _: []const u8) anyerror!u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.bytes.len;
        }
        fn readRangeImpl(ctx: *anyopaque, _: []const u8, offset: u64, dest: []u8, _: ?assets.sources.CancelFn, _: ?*anyopaque) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.reads += 1;
            const start: usize = @intCast(offset);
            @memcpy(dest, self.bytes[start..][0..dest.len]);
            if (self.reads == 1) self.revision = 2;
        }
        fn revisionImpl(ctx: *anyopaque, _: []const u8) ?u64 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.revision;
        }
    };

    var source: Changing = .{};
    const Host = struct {
        fn loadUri(_: *anyopaque, _: []const u8) anyerror!assets.AssetHandle {
            return error.Unsupported;
        }
        fn hasTyped(_: *anyopaque, _: assets.AssetHandle, _: u64, _: []const u8) bool {
            return false;
        }
        fn stageBytes(_: *anyopaque, _: []const u8, _: []const u8, _: []const u8) anyerror!assets.AssetHandle {
            return error.Unsupported;
        }
        fn stageTyped(_: *anyopaque, _: []const u8, _: []const u8, _: *anyopaque, _: u64, _: []const u8, _: ?*const fn (std.mem.Allocator, []const u8) anyerror!*anyopaque, _: *const fn (std.mem.Allocator, *anyopaque) void) anyerror!assets.AssetHandle {
            return error.Unsupported;
        }
        fn rollback(_: *anyopaque, _: assets.AssetHandle) void {}
        fn getBytes(_: *anyopaque, _: assets.AssetHandle) ?[]const u8 {
            return null;
        }
        const vtable = assets.AssetLoadContext.HostVTable{
            .load_uri = loadUri,
            .has_typed = hasTyped,
            .stage_sub_asset_bytes = stageBytes,
            .stage_sub_asset_typed = stageTyped,
            .rollback_sub_asset = rollback,
            .get_bytes = getBytes,
        };
    };
    var host_token: u8 = 0;
    var ctx = assets.AssetLoadContext{
        .uri = "memory://pack.bin",
        .scheme = "memory",
        .path = "pack.bin",
        .allocator = testing.allocator,
        .temp_allocator = testing.allocator,
        .host_ptr = &host_token,
        .host_vtable = &Host.vtable,
        .source = source.descriptor(),
        .source_len = source.bytes.len,
    };
    defer {
        ctx.staged_dependencies.deinit(ctx.allocator);
        ctx.staged_sub_assets.deinit(ctx.allocator);
        ctx.diagnostics.deinit(ctx.allocator);
    }
    var first: [2]u8 = undefined;
    try ctx.readSourceRange(0, &first);
    try testing.expectEqualStrings("ab", &first);
    var second: [2]u8 = undefined;
    try testing.expectError(error.SourceRevisionChanged, ctx.readSourceRange(2, &second));
}
