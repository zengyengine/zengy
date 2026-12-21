//! Automatic reload tests (A06.5): `SceneWatcher` reloads a live scene instance when its `.zsn` file or a document it
//! includes changes in the asset source, keeps local overrides, leaves the instance unchanged when the new file does not
//! parse or cannot be applied, and does nothing while no watched scene changed.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");

const composition = scene.composition;
const Definition = composition.Definition;
const TypeRef = composition.TypeRef;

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

const Weapon = struct {
    pub const reflection = .{ .namespace = "test", .name = "Weapon", .version = 1 };
    damage: u32 = 10,
};

const health_ref: TypeRef = .{ .namespace = "test", .name = "Health" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Health),
    composition.componentBinding(Weapon),
};
const catalog: composition.Catalog = .{ .components = &component_bindings, .relations = &.{} };

const enemy_uri = "memory://scenes/enemy.zsn#Enemy";
const child_uri = "memory://scenes/child.zsn#Child";

const enemy_v1 =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 100 }
    \\        entity weapon { test.Weapon@1 { damage: 10 } }
    \\    }
    \\}
;

const enemy_v2 =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy {
    \\        test.Health@1 { current: 100, maximum: 150 }
    \\        entity weapon { test.Weapon@1 { damage: 20 } }
    \\    }
    \\}
;

/// Moves the weapon to the scene root: a structural change that a reload refuses.
const enemy_weapon_moved =
    \\zsn 1;
    \\scene Enemy {
    \\    entity enemy { test.Health@1 { current: 100, maximum: 100 } }
    \\    entity weapon { test.Weapon@1 { damage: 10 } }
    \\}
;

const enemy_broken =
    \\zsn 1;
    \\scene Enemy { entity enemy { test.Health@1 { current: } } }
;

const base_v1 =
    \\zsn 2;
    \\scene Base { entity enemy { test.Health@1 { current: 10, maximum: 100 } } }
;

const base_v2 =
    \\zsn 2;
    \\scene Base { entity enemy { test.Health@1 { current: 10, maximum: 300 } } }
;

const child_zsn =
    \\zsn 2;
    \\scene Child { include "memory://scenes/base.zsn#Base" as base; patch base/enemy test.Health@1 { current: 42 } }
;

/// Asset service, memory source, World and relation registry of one test. Keep it in place once taken by pointer.
const Harness = struct {
    source: assets.MemoryAssetSource,
    service: assets.AssetService,
    world: engine.World,
    relations: engine.relationships.Registry,

    fn init(self: *Harness, files: []const [2][]const u8) !void {
        self.* = .{
            .source = assets.MemoryAssetSource.init(testing.allocator),
            .service = assets.AssetService.init(testing.allocator),
            .world = engine.World.init(testing.allocator, .{ .index = 0, .generation = 1 }),
            .relations = engine.relationships.Registry.init(testing.allocator),
        };
        for (files) |file| try self.source.put(file[0], file[1]);
        try self.service.registerSource(self.source.descriptor("mem", "memory", 100, 0));
        try composition.zsn_loader.register(&self.service, &catalog, 0);
    }

    fn deinit(self: *Harness) void {
        self.relations.deinit();
        self.world.deinit();
        self.service.deinit();
        self.source.deinit();
    }

    fn ctx(self: *Harness) composition.LoadContext {
        return .{ .world = &self.world, .relations = &self.relations, .catalog = &catalog };
    }

    /// Loads the scene asset `uri` and lowers it into the World.
    fn instantiate(self: *Harness, uri: []const u8) !composition.SceneInstance {
        const typed = try self.service.load(Definition, uri);
        return composition.load(testing.allocator, self.ctx(), typed.get(&self.service).?);
    }
};

fn health(h: *Harness, instance: *const composition.SceneInstance, node: []const u8) Health {
    return h.world.getConst(instance.find(node).?, Health).?.*;
}

fn damage(h: *Harness, instance: *const composition.SceneInstance) u32 {
    return h.world.getConst(instance.find("weapon").?, Weapon).?.damage;
}

test "a changed .zsn file reloads the watched instance on the next poll" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, enemy_uri, .{});

    // Nothing changed yet.
    var result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);
    try testing.expectEqual(@as(u64, 0), instance.revision);

    try h.source.put("scenes/enemy.zsn", enemy_v2);
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 1), result.sources_reloaded);
    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    try testing.expectEqual(@as(usize, 0), result.failed);
    try testing.expectEqual(@as(f32, 150), health(&h, &instance, "enemy").maximum);
    try testing.expectEqual(@as(u32, 20), damage(&h, &instance));
    try testing.expectEqual(@as(u64, 1), instance.revision);

    // A second poll without a new change does nothing.
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);
    try testing.expectEqual(@as(u64, 1), instance.revision);
}

test "automatic reload keeps a local override and reports the conflict" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, enemy_uri, .{});

    var local = try instance.apply(h.ctx(), .{}, &.{.{ .set = .{
        .node = "enemy",
        .component = health_ref,
        .path = "maximum",
        .value = .{ .float = 999 },
    } }});
    local.deinit();

    try h.source.put("scenes/enemy.zsn", enemy_v2);
    var report = composition.ReloadReport.init(testing.allocator);
    defer report.deinit();
    const result = try watcher.poll(&h.service, h.ctx(), .{ .report = &report });

    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    // The override stays, the untouched field follows the file.
    try testing.expectEqual(@as(f32, 999), health(&h, &instance, "enemy").maximum);
    try testing.expectEqual(@as(u32, 20), damage(&h, &instance));
    try testing.expectEqual(@as(usize, 1), report.conflicts.items.len);
    try testing.expectEqual(composition.ReloadConflictKind.field_conflict, report.conflicts.items[0].kind);
}

test "a change to an included document reloads the including scene" {
    var h: Harness = undefined;
    try h.init(&.{
        .{ "scenes/base.zsn", base_v1 },
        .{ "scenes/child.zsn", child_zsn },
    });
    defer h.deinit();
    var instance = try h.instantiate(child_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, child_uri, .{});
    try testing.expectEqual(@as(f32, 100), health(&h, &instance, "base.enemy").maximum);

    try h.source.put("scenes/base.zsn", base_v2);
    const result = try watcher.poll(&h.service, h.ctx(), .{});

    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    const after = health(&h, &instance, "base.enemy");
    try testing.expectEqual(@as(f32, 300), after.maximum);
    // The including document's own patch still applies.
    try testing.expectEqual(@as(f32, 42), after.current);
}

test "a file that no longer parses leaves the instance unchanged until it is fixed" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, enemy_uri, .{});

    try h.source.put("scenes/enemy.zsn", enemy_broken);
    var result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);
    try testing.expectEqual(@as(usize, 0), result.failed);
    try testing.expectEqual(@as(u64, 0), instance.revision);
    try testing.expectEqual(@as(u32, 10), damage(&h, &instance));
    const primary = (try h.service.findByUri("memory://scenes/enemy.zsn")).?;
    try testing.expect(h.service.getReloadError(primary) != null);

    try h.source.put("scenes/enemy.zsn", enemy_v2);
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    try testing.expectEqual(@as(u32, 20), damage(&h, &instance));
}

test "a change the instance cannot apply is reported once and leaves the instance unchanged" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, enemy_uri, .{});
    const weapon = instance.find("weapon").?;

    try h.source.put("scenes/enemy.zsn", enemy_weapon_moved);
    var result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 1), result.failed);
    try testing.expectEqual(@as(?anyerror, error.UnsupportedStructuralChange), watcher.lastError(&instance));
    try testing.expectEqual(@as(u64, 0), instance.revision);
    try testing.expect(std.meta.eql(weapon, instance.find("weapon").?));

    // The same change is not retried every frame.
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.failed);

    // A later change that the instance accepts clears the error.
    try h.source.put("scenes/enemy.zsn", enemy_v2);
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    try testing.expectEqual(@as(?anyerror, null), watcher.lastError(&instance));
}

test "with source polling skipped, the instance reloads after the caller polls the service" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &instance, enemy_uri, .{});

    try h.source.put("scenes/enemy.zsn", enemy_v2);
    var result = try watcher.poll(&h.service, h.ctx(), .{ .sources = .skip });
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);

    _ = try h.service.pollHotReloadBudgeted(16);
    result = try watcher.poll(&h.service, h.ctx(), .{ .sources = .skip });
    try testing.expectEqual(@as(usize, 1), result.instances_reloaded);
    try testing.expectEqual(@as(u32, 20), damage(&h, &instance));
}

test "watch validates its input, and unwatched or despawned instances are left alone" {
    var h: Harness = undefined;
    try h.init(&.{
        .{ "scenes/enemy.zsn", enemy_v1 },
        .{ "scenes/other.zsn", enemy_v1 },
    });
    defer h.deinit();
    var instance = try h.instantiate(enemy_uri);
    defer instance.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();

    try testing.expectError(error.SceneLabelRequired, watcher.watch(&h.service, &instance, "memory://scenes/enemy.zsn", .{}));
    try testing.expectError(error.SceneAssetNotLoaded, watcher.watch(&h.service, &instance, "memory://scenes/other.zsn#Enemy", .{}));
    try watcher.watch(&h.service, &instance, enemy_uri, .{});
    try testing.expectError(error.AlreadyWatched, watcher.watch(&h.service, &instance, enemy_uri, .{}));
    try testing.expect(watcher.isWatched(&instance));

    try testing.expect(watcher.unwatch(&instance));
    try testing.expect(!watcher.unwatch(&instance));
    try h.source.put("scenes/enemy.zsn", enemy_v2);
    var result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);
    try testing.expectEqual(@as(u32, 10), damage(&h, &instance));

    // A despawned instance is skipped.
    var second = try h.instantiate(enemy_uri);
    defer second.deinit();
    try watcher.watch(&h.service, &second, enemy_uri, .{});
    try composition.despawnInstance(&second, &h.world);
    try h.source.put("scenes/enemy.zsn", enemy_v1);
    result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 0), result.instances_reloaded);
    try testing.expectEqual(@as(usize, 0), result.failed);
}

test "two instances of the same scene both reload from one change" {
    var h: Harness = undefined;
    try h.init(&.{.{ "scenes/enemy.zsn", enemy_v1 }});
    defer h.deinit();
    var first = try h.instantiate(enemy_uri);
    defer first.deinit();
    var second = try h.instantiate(enemy_uri);
    defer second.deinit();
    var watcher = composition.SceneWatcher.init(testing.allocator);
    defer watcher.deinit();
    try watcher.watch(&h.service, &first, enemy_uri, .{});
    try watcher.watch(&h.service, &second, enemy_uri, .{});

    try h.source.put("scenes/enemy.zsn", enemy_v2);
    const result = try watcher.poll(&h.service, h.ctx(), .{});
    try testing.expectEqual(@as(usize, 2), result.instances_reloaded);
    try testing.expectEqual(@as(u32, 20), damage(&h, &first));
    try testing.expectEqual(@as(u32, 20), damage(&h, &second));
}
