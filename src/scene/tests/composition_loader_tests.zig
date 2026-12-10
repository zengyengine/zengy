//! ZSN asset loader tests (A06.5): a `.zsn` file imported through an `AssetService` yields its named scene as a typed
//! sub-asset with the asset dependencies it names. A failed import publishes nothing, a label that names no scene is
//! rejected, and grammar v2 includes resolve through AssetService with their source documents tracked as dependencies.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const Definition = composition.Definition;

const Mesh = struct { vertices: u32 };

const Model = struct {
    pub const reflection = .{ .namespace = "test", .name = "Model", .version = 1 };
    mesh: assets.AssetLease(Mesh) = .{},
    tag: u32 = 0,
};

const Health = struct {
    pub const reflection = .{
        .namespace = "test",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 1,
    maximum: f32 = 1,
};

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Model),
    composition.componentBinding(Health),
};
const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &.{} };

const enemy_zsn =
    \\zsn 1;
    \\scene Enemy { entity body { test.Model@1 { mesh: @asset("memory://models/house.bin"), tag: 4 } } }
;

const base_scene_zsn =
    \\zsn 2;
    \\scene Base { entity enemy { test.Health@1 { current: 10, maximum: 100 } } }
;

const including_scene_zsn =
    \\zsn 2;
    \\scene Child { include "memory://scenes/base.zsn#Base" as base; patch base/enemy test.Health@1 { current: 42 } }
;

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

/// Registers the `.zsn` loader and a raw `.bin` importer for the dependencies, over one memory source that holds `files`.
fn setup(svc: *assets.AssetService, source: *assets.MemoryAssetSource, files: []const [2][]const u8) !void {
    for (files) |file| try source.put(file[0], file[1]);
    try svc.registerSource(source.descriptor("mem", "memory", 100, 0));
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    try composition.zsn_loader.register(svc, &catalog, 0);
}

test "importing a .zsn through AssetService yields its named scene with the asset dependencies it names" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try setup(&svc, &source, &.{
        .{ "scenes/enemy.zsn", enemy_zsn },
        .{ "models/house.bin", "mesh-bytes" },
    });

    const primary = try svc.loadUri("memory://scenes/enemy.zsn");
    const typed = try svc.load(Definition, "memory://scenes/enemy.zsn#Enemy");
    const enemy = typed.get(&svc).?;
    try testing.expectEqualStrings("Enemy", enemy.name);
    try testing.expectEqual(@as(usize, 1), enemy.asset_dependencies.len);
    try testing.expectEqualStrings("memory://models/house.bin", enemy.asset_dependencies[0].uri);

    // The dependency is loaded through the host, so the service's graph tracks it.
    const house = (try svc.findByUri("memory://models/house.bin")).?;
    const dependencies = svc.dependenciesOf(primary);
    try testing.expectEqual(@as(usize, 1), dependencies.len);
    try testing.expect(std.meta.eql(house, dependencies[0]));
    try testing.expectEqualStrings(enemy_zsn, svc.getBytes(primary).?);
}

test "a label that names no scene in the file is rejected" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try setup(&svc, &source, &.{
        .{ "scenes/enemy.zsn", enemy_zsn },
        .{ "models/house.bin", "mesh-bytes" },
    });

    try testing.expectError(error.SubAssetNotFound, svc.loadUri("memory://scenes/enemy.zsn#Other"));
}

test "a document that fails to parse publishes nothing and leaves no asset behind" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try setup(&svc, &source, &.{
        .{ "scenes/broken.zsn", "zsn 1; scene Broken { entity { } }" },
    });

    try testing.expect(std.meta.isError(svc.loadUri("memory://scenes/broken.zsn")));
    try testing.expect((try svc.findByUri("memory://scenes/broken.zsn")) == null);
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "a component the catalog does not know fails the import" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try setup(&svc, &source, &.{
        .{ "scenes/unknown.zsn", "zsn 1; scene Unknown { entity body { test.Missing@1 { tag: 1 } } }" },
    });

    try testing.expectError(error.UnknownComponentType, svc.loadUri("memory://scenes/unknown.zsn"));
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "a dependency that cannot load fails the whole import and publishes no scene" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    // The mesh the scene names is not in the source, so its load fails and the scene must not be published.
    try setup(&svc, &source, &.{
        .{ "scenes/enemy.zsn", enemy_zsn },
    });

    try testing.expect(std.meta.isError(svc.loadUri("memory://scenes/enemy.zsn#Enemy")));
    try testing.expect((try svc.findByUri("memory://scenes/enemy.zsn")) == null);
    try testing.expectEqual(@as(usize, 0), svc.liveCount());
}

test "grammar v1 rejects include, so the parser reports no include for the loader to resolve" {
    try testing.expectError(error.UnsupportedFeature, composition.zsn_loader.parseSource(
        testing.allocator,
        "zsn 1; scene Child { include \"project://scenes/base.zsn#Base\" as base; }",
        &catalog,
        "child.zsn",
    ));
}

test "the loader parses without an include resolver, so a version 2 include fails until the host supplies one" {
    try testing.expectError(error.NoIncludeResolver, composition.zsn_loader.parseSource(
        testing.allocator,
        "zsn 2; scene Child { include \"project://scenes/base.zsn#Base\" as base; }",
        &catalog,
        "child.zsn",
    ));
}

test "loading a ZSN v2 include resolves the source through AssetService and tracks its dependency" {
    var source = assets.MemoryAssetSource.init(testing.allocator);
    defer source.deinit();
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try setup(&svc, &source, &.{
        .{ "scenes/base.zsn", base_scene_zsn },
        .{ "scenes/child.zsn", including_scene_zsn },
    });

    const child_handle = try svc.loadUri("memory://scenes/child.zsn");
    const child_asset = try svc.load(Definition, "memory://scenes/child.zsn#Child");
    const child = child_asset.get(&svc).?;
    try testing.expectEqual(@as(usize, 1), child.nodes.len);
    try testing.expectEqualStrings("base.enemy", child.nodes[0].id);
    const component_fields = child.nodes[0].components[0].value.object;
    var patched_health: ?f64 = null;
    for (component_fields) |field| {
        if (!std.mem.eql(u8, field.name, "current")) continue;
        patched_health = switch (field.value) {
            .float => |value| value,
            else => return error.TestExpectedFloat,
        };
    }
    try testing.expectEqual(@as(?f64, 42), patched_health);
    try testing.expectEqual(@as(usize, 1), svc.dependenciesOf(child_handle).len);
    try testing.expect((try svc.findByUri("memory://scenes/base.zsn")) != null);
}

test "the loader's scene is the same canonical definition as the parser's" {
    var parsed = try composition.zsn_loader.parseSource(testing.allocator, enemy_zsn, &catalog, "enemy.zsn");
    defer parsed.definition.deinit();
    try testing.expectEqual(@as(usize, 0), parsed.includes.len);

    var direct = try composition.zsn.parse(testing.allocator, enemy_zsn, &catalog, .{}, null);
    defer direct.deinit();
    const direct_digest = try direct.fingerprint(testing.allocator);
    const loaded_digest = try parsed.definition.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &direct_digest, &loaded_digest);
}
