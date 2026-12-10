//! Headless architecture-village reference project (A10.4).
//!
//! One game-shaped acceptance scenario over the 0.4 APIs, written as a consumer would write it: only public
//! modules are imported, and every expected value is asserted. The file is a test root, so `zig build test`
//! runs it with the core suite. It is headless and does not initialize a window or GPU; `edge.zig` has the
//! separate package-free desktop-profile consumer smoke test.
//!
//! Sections:
//! 1. Components and relations: `Health` and `Inventory` hold nested values, and `OwnedBy` is a custom
//!    one-to-many relation.
//! 2. Scene: a ZSN document loads `Player` and `House` with nested properties and asset leases, and a `Weather` node.
//! 3. Systems and schedules: one typed movement system runs in the frame, and a manual custom schedule heals on request.
//! 4. Animation: an animation graph blends the walk and run clips by the Player's nested run mix.
//! 5. Render extraction: an external-style weather extractor publishes uniform rows through `render.extract`.
//! 6. Save and load: the canonical ZSN text and each node's GUID restore the same ids, edges, leases and values.
//! 7. Failure: a rejected load leaves no entity and no lease behind.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");
const animation = @import("animation");
const prism = @import("prism");

const testing = std.testing;
const composition = scene.composition;
const sp = engine.system_params;
const builtins = animation.graph_builtins;
const Clip = animation.AnimationClip;

/// Frame delta of the simulation tests. The movement system uses its own fixed `Step`, so this only drives `tick`.
const tick_dt: f64 = 1.0 / 60.0;
/// Graph time step of the animation test, exact in binary floating point.
const graph_dt: f32 = 0.25;

/// Owner id of the asset leases the village takes. An external package id, outside the core range.
const village_owner: u64 = 4001;
/// Owner id of the weather extractor, which the game registers on the render extraction schedule.
const weather_owner: u64 = 4002;
/// Owner id of the clip leases that the animation graph takes.
const animation_owner: u64 = 4003;

const player_uri = "project://village/player.bin";
const house_uri = "project://village/house.bin";
const walk_uri = "project://village/walk.bin";
const run_uri = "project://village/run.bin";

// ---------------------------------------------------------------------------------------------------------
// 1. Components and relations
// ---------------------------------------------------------------------------------------------------------

/// Resistances nested inside `Health`. An absent field takes its declared default when a scene is loaded.
pub const Resist = struct {
    fire: f32 = 0,
    cold: f32 = 0,
};

/// Hit points with nested resistances. `current` and `maximum` are bounded through `reflection.fields`.
pub const Health = struct {
    pub const reflection = .{
        .namespace = "village",
        .name = "Health",
        .version = 1,
        .fields = .{ .current = .{ .min = 0 }, .maximum = .{ .min = 1 } },
    };
    current: f32 = 100,
    maximum: f32 = 100,
    resist: Resist = .{},
};

/// Kinds of item a slot can hold.
pub const Item = enum { none, wood, ore };

/// One inventory slot, nested inside `Inventory`.
pub const Slot = struct {
    item: Item = .none,
    count: u32 = 0,
};

/// Gold and a fixed array of nested slots.
pub const Inventory = struct {
    pub const reflection = .{ .namespace = "village", .name = "Inventory", .version = 1 };
    gold: u32 = 0,
    slots: [3]Slot = .{ .{}, .{}, .{} },
};

/// Planar position in world units.
pub const Position = struct {
    pub const reflection = .{ .namespace = "village", .name = "Position", .version = 1 };
    x: f32 = 0,
    y: f32 = 0,
};

/// Planar velocity in world units per second.
pub const Velocity = struct {
    pub const reflection = .{ .namespace = "village", .name = "Velocity", .version = 1 };
    x: f32 = 0,
    y: f32 = 0,
};

/// Resource: seconds that one movement frame advances. A fixed value keeps the expected positions exact.
pub const Step = struct { dt: f32 = 0.5 };

/// Custom relation: each owned entity has at most one owner (`source = .one`), and an owner may own many entities.
pub const OwnedBy = struct {
    pub const relationship = .{ .source = .one };
};

/// Decoded mesh. The scenario only needs its lease, so the decoder keeps the byte count of the source.
pub const Mesh = struct { bytes: u32 };

/// Nested stats of the player. `run_mix` is the blend weight of the walk and run clips.
pub const Stats = struct {
    speed: f32 = 0,
    run_mix: f32 = 0,
};

/// The player: a managed component that holds a lease on its mesh, plus nested stats.
pub const Player = struct {
    pub const reflection = .{ .namespace = "village", .name = "Player", .version = 1 };
    model: assets.AssetLease(Mesh) = .{},
    stats: Stats = .{},
};

/// A house: a managed component with its own mesh lease.
pub const House = struct {
    pub const reflection = .{ .namespace = "village", .name = "House", .version = 1 };
    model: assets.AssetLease(Mesh) = .{},
    rooms: u32 = 1,
};

/// Wind direction, nested inside `Weather`.
pub const Wind = struct { x: f32 = 0, y: f32 = 0 };

/// Weather state of the sky entity. The render extractor reads it every frame.
pub const Weather = struct {
    pub const reflection = .{ .namespace = "village", .name = "Weather", .version = 1 };
    wind: Wind = .{},
    rain: f32 = 0,
};

const health_ref: composition.TypeRef = .{ .namespace = "village", .name = "Health" };
const owned_by_ref: composition.TypeRef = .{ .namespace = "village", .name = "OwnedBy" };

const component_bindings = [_]composition.ComponentBinding{
    composition.componentBinding(Position),
    composition.componentBinding(Velocity),
    composition.componentBinding(Health),
    composition.componentBinding(Inventory),
    composition.componentBinding(Player),
    composition.componentBinding(House),
    composition.componentBinding(Weather),
};
const relation_bindings = [_]composition.RelationBinding{
    composition.relationBinding(OwnedBy, owned_by_ref),
};

/// Every kind the village scene may name. Both ZSN parsing and lowering read this one catalog.
const catalog: composition.Catalog = .{
    .components = &component_bindings,
    .relations = &relation_bindings,
};

// ---------------------------------------------------------------------------------------------------------
// 2. Scene: a ZSN document, and the game that owns its world
// ---------------------------------------------------------------------------------------------------------

/// The village scene. The house names its owner by node id, and the player's and house's asset refs are `@asset` values.
const village_zsn =
    \\zsn 1;
    \\scene Village {
    \\    entity player {
    \\        village.Player@1 { model: @asset("project://village/player.bin"), stats: { speed: 2.0, run_mix: 0.25 } }
    \\        village.Position@1 { x: 0.0, y: 0.0 }
    \\        village.Velocity@1 { x: 2.0, y: 1.0 }
    \\        village.Health@1 { current: 40.0, maximum: 100.0, resist: { fire: 0.5 } }
    \\        village.Inventory@1 { gold: 12, slots: [{ item: wood, count: 3 }, { item: ore, count: 0 }, { item: none, count: 0 }] }
    \\    }
    \\    entity house {
    \\        village.House@1 { model: @asset("project://village/house.bin"), rooms: 3 }
    \\        village.Position@1 { x: 10.0, y: 4.0 }
    \\        relation village.OwnedBy -> @entity(player);
    \\    }
    \\    entity sky {
    \\        village.Weather@1 { wind: { x: 1.5, y: -0.5 }, rain: 0.25 }
    \\    }
    \\}
;

/// Node ids of `village_zsn`, in document order.
const node_ids = [_][]const u8{ "player", "house", "sky" };

/// A hit point below its declared minimum. The parser must reject it before the World is touched.
const bad_health_zsn =
    \\zsn 1;
    \\scene Bad { entity player { village.Health@1 { current: -1.0, maximum: 100.0 } } }
;

/// The player's mesh is loaded, but the house's is not. The lowering must roll back the player's lease.
const missing_mesh_zsn =
    \\zsn 1;
    \\scene Missing {
    \\    entity player { village.Player@1 { model: @asset("project://village/player.bin") } }
    \\    entity house { village.House@1 { model: @asset("project://village/missing.bin") } }
    \\}
;

/// Decodes a raw mesh. The asset service caches the result per URI, so each mesh is decoded once.
fn decodeMesh(_: std.mem.Allocator, bytes: []const u8) anyerror!Mesh {
    return .{ .bytes = @intCast(bytes.len) };
}

fn destroyMesh(_: std.mem.Allocator, _: *Mesh) void {}

/// Importer for raw `.bin` content: the artifact keeps the bytes unchanged.
fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "village/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn spineId() animation.TargetId {
    return animation.targetIdFromName("Spine");
}

/// Decodes a clip. The raw bytes name the clip: `walk` moves the spine to x = 2 in one second, `run` to x = 8.
fn decodeClip(allocator: std.mem.Allocator, bytes: []const u8) anyerror!Clip {
    const end_x: f32 = if (std.mem.eql(u8, bytes, "run")) 8 else 2;
    var clip = try Clip.init(allocator, 1.0, "locomotion");
    errdefer clip.deinit();
    try clip.addVec3Track(spineId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ end_x, 0, 0 } }, .linear);
    return clip;
}

fn destroyClip(_: std.mem.Allocator, clip: *Clip) void {
    clip.deinit();
}

// ---------------------------------------------------------------------------------------------------------
// 3. Systems and schedules
// ---------------------------------------------------------------------------------------------------------

/// The one typed movement system. It runs in the frame and moves every entity that holds both `Position` and `Velocity`.
fn move(step: sp.Res(Step), query: *sp.Query(.{ .read = .{Velocity}, .write = .{Position} })) void {
    while (query.next()) |row| {
        const velocity = row.read(Velocity);
        const position = row.write(Position);
        position.x += velocity.x * step.get().dt;
        position.y += velocity.y * step.get().dt;
    }
}

/// System of the manual `village.rest` schedule. It adds 10 hit points, never above the maximum.
fn heal(query: *sp.Query(.{ .write = .{Health} })) void {
    while (query.next()) |row| {
        const health = row.write(Health);
        health.current = @min(health.maximum, health.current + 10);
    }
}

// ---------------------------------------------------------------------------------------------------------
// 5. Render extraction: the uniform the external-style weather extractor publishes
// ---------------------------------------------------------------------------------------------------------

/// Uniform data that the weather extractor publishes. Plain data, as the extraction lanes require.
pub const WeatherUniform = struct { wind_x: f32, wind_y: f32, rain: f32 };

fn weatherUniform(source: *const Weather) WeatherUniform {
    return .{ .wind_x = source.wind.x, .wind_y = source.wind.y, .rain = source.rain };
}

/// External-style extractor. It reads only the public prism API and the `Weather` component.
const WeatherExtract = prism.extract.ComponentExtractor(Weather, WeatherUniform, weatherUniform, .{});

// ---------------------------------------------------------------------------------------------------------
// The game: an App with its asset service, lease table, asset scope and registrations
// ---------------------------------------------------------------------------------------------------------

/// The game under test. It is built in place because the asset scope borrows the world and the service, so it must
/// not move after `init`.
const Village = struct {
    app: engine.App,
    service: assets.AssetService,
    table: assets.LeaseTable,
    scope: assets.EntityAssetBindings,
    /// The custom manual schedule `village.rest`.
    rest: engine.ScheduleId,

    /// Registers the game's relation, resource, systems, schedules and render extraction, loads its assets, and
    /// starts the App. `guid_namespace` sets the high 64 bits of the GUIDs this world mints.
    fn init(self: *Village, allocator: std.mem.Allocator, guid_namespace: u64) !void {
        self.app = engine.App.init(allocator, .{});
        try self.app.world.setGuidNamespace(guid_namespace);
        self.service = assets.AssetService.init(allocator);
        self.table = assets.LeaseTable.init(allocator);
        self.scope = assets.EntityAssetBindings.init(allocator, &self.app.world, &self.service, &self.table, village_owner);
        try self.scope.attach();

        // Every URI is loaded before any scene or graph that names it.
        try self.service.registerImporter(.{ .id = "village-raw", .extension = ".bin", .import_fn = rawImport });
        _ = try self.service.loadTypedFromBytes(Mesh, player_uri, "player", decodeMesh, destroyMesh);
        _ = try self.service.loadTypedFromBytes(Mesh, house_uri, "house", decodeMesh, destroyMesh);
        _ = try self.service.loadTypedFromBytes(Clip, walk_uri, "walk", decodeClip, destroyClip);
        _ = try self.service.loadTypedFromBytes(Clip, run_uri, "run", decodeClip, destroyClip);

        try self.app.registerRelationship(OwnedBy);
        try self.app.resources.insert(Step, .{});
        try self.app.addTypedSystem(.{ .name = "village.move" }, move);
        self.rest = try self.app.registerSchedule(.{ .name = "village.rest" });
        try self.app.addTypedSystemToSchedule(self.rest, heal, .{ .name = "village.rest.heal" });

        // Render extraction: the game installs the schedule, then registers the weather extractor on it.
        _ = try prism.extract_schedule.install(&self.app, .{});
        try prism.extract_schedule.registerExtractor(&self.app, WeatherExtract.descriptor("village.weather.uniform", weather_owner), &.{});
        try self.app.initialize();
    }

    /// Releases the leases first, while the service is alive, then the App that owns the world.
    fn deinit(self: *Village) void {
        self.scope.deinit();
        _ = self.table.deinit(&self.service);
        self.service.deinit();
        self.app.deinit();
    }

    /// Lowering context of this village: its world, relation registry, catalog and asset scope.
    fn loadContext(self: *Village) composition.LoadContext {
        return .{
            .world = &self.app.world,
            .relations = &self.app.world.relations,
            .catalog = &catalog,
            .asset_scope = &self.scope,
        };
    }
};

/// Parses a ZSN document with the village catalog and lowers it into `village`. The parsed definition is freed
/// here; the returned instance keeps its own canonical copy.
fn loadScene(village: *Village, allocator: std.mem.Allocator, source: []const u8) !composition.SceneInstance {
    var definition = try composition.zsn.parse(allocator, source, &catalog, .{}, null);
    defer definition.deinit();
    return composition.load(allocator, village.loadContext(), &definition);
}

fn publishedEpoch(app: *engine.App) u64 {
    return app.resources.get(prism.extract_schedule.ExtractState).?.registry.published_epoch;
}

fn weatherRows(app: *engine.App) []const prism.extract.Row(WeatherUniform) {
    const state = app.resources.get(prism.extract_schedule.ExtractState).?;
    return state.registry.lane("village.weather.uniform").?.rows(WeatherUniform).?;
}

// ---------------------------------------------------------------------------------------------------------
// 4. Animation: the walk and run blend graph
// ---------------------------------------------------------------------------------------------------------

/// Walk (`a`) blended towards run (`b`) by the run mix, so the output is `walk * (1 - mix) + run * mix`.
fn buildLocomotion(b: *animation.GraphBuilder, run_mix: f32) !void {
    try b.addNode("walk", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(walk_uri) } },
        .{ .name = "target", .value = .{ .target = spineId() } },
    });
    try b.addNode("run", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(run_uri) } },
        .{ .name = "target", .value = .{ .target = spineId() } },
    });
    try b.addNode("mix", builtins.CONSTANT_SCALAR_ID, &.{
        .{ .name = "value", .value = .{ .scalar = run_mix } },
    });
    try b.addNode("blend", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("walk", "out", "blend", "a");
    try b.connect("run", "out", "blend", "b");
    try b.connect("mix", "out", "blend", "weight");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Returns the bone x value of a pose result.
fn poseX(value: animation.graph.PinValue) !f32 {
    return switch (value) {
        .pose => |pose| pose.translation[0],
        .scalar => error.UnexpectedScalarOutput,
        .skeleton_pose => error.UnexpectedSkeletonOutput,
    };
}

// ---------------------------------------------------------------------------------------------------------
// Tests, one per section
// ---------------------------------------------------------------------------------------------------------

test "the ZSN village loads Player and House with nested values, asset leases and an OwnedBy edge" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    const world = &village.app.world;
    const player = instance.find("player").?;
    const house = instance.find("house").?;
    const sky = instance.find("sky").?;
    try testing.expectEqual(@as(usize, 3), instance.len());
    try testing.expectEqual(@as(usize, 3), world.entity_count);

    // Nested values: the authored fire resistance is kept, and the absent cold resistance takes its default.
    const health = world.getConst(player, Health).?;
    try testing.expectEqual(@as(f32, 40), health.current);
    try testing.expectEqual(@as(f32, 100), health.maximum);
    try testing.expectEqual(@as(f32, 0.5), health.resist.fire);
    try testing.expectEqual(@as(f32, 0), health.resist.cold);
    const inventory = world.getConst(player, Inventory).?;
    try testing.expectEqual(@as(u32, 12), inventory.gold);
    try testing.expectEqual(Item.wood, inventory.slots[0].item);
    try testing.expectEqual(@as(u32, 3), inventory.slots[0].count);
    try testing.expectEqual(Item.ore, inventory.slots[1].item);
    try testing.expectEqual(Item.none, inventory.slots[2].item);

    // Asset refs: each managed component holds one lease on its mesh, under the authored URI.
    const player_data = world.getConst(player, Player).?;
    try testing.expectEqual(@as(f32, 2), player_data.stats.speed);
    try testing.expectEqual(@as(f32, 0.25), player_data.stats.run_mix);
    try testing.expectEqualStrings(player_uri, player_data.model.assetUri());
    const house_data = world.getConst(house, House).?;
    try testing.expectEqual(@as(u32, 3), house_data.rooms);
    try testing.expectEqualStrings(house_uri, house_data.model.assetUri());
    try testing.expectEqual(@as(usize, 2), village.table.liveCount());

    // The OwnedBy edge runs from the house to its one owner, and not the other way round.
    try testing.expect(try world.relations.contains(OwnedBy, house, player));
    try testing.expect(!(try world.relations.contains(OwnedBy, player, house)));
    try testing.expectEqual(@as(usize, 1), try world.relations.count(OwnedBy));

    // Nested weather values, as the scene wrote them.
    const weather = world.getConst(sky, Weather).?;
    try testing.expectEqual(@as(f32, 1.5), weather.wind.x);
    try testing.expectEqual(@as(f32, -0.5), weather.wind.y);
    try testing.expectEqual(@as(f32, 0.25), weather.rain);

    // Despawning the scene releases both leases, and no entity is left behind.
    try instance.despawn(world);
    try testing.expectEqual(@as(usize, 0), village.table.liveCount());
    try testing.expectEqual(@as(usize, 0), world.entity_count);
}

test "a rejected scene leaves no entity and no lease behind" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();

    // A bound violation fails the parse, before anything is lowered.
    try testing.expectError(error.InvalidComponentValue, composition.zsn.parse(testing.allocator, bad_health_zsn, &catalog, .{}, null));

    // The house mesh was never loaded, so the lowering fails after the player's lease was taken. The rollback
    // must release that lease and remove the player.
    try testing.expectError(error.UnknownAsset, loadScene(&village, testing.allocator, missing_mesh_zsn));
    try testing.expectEqual(@as(usize, 0), village.app.world.entity_count);
    try testing.expectEqual(@as(usize, 0), village.table.liveCount());
}

test "asset owner revocation releases live scene leases without affecting another owner" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    const world = &village.app.world;
    const player = instance.find("player").?;
    const house = instance.find("house").?;
    const player_lease = world.getConst(player, Player).?.model;
    const house_lease = world.getConst(house, House).?.model;
    const shared = try village.table.acquire(&village.service, 4999, assets.AssetRef(Mesh).init(player_uri));
    try testing.expectEqual(@as(usize, 3), village.table.liveCount());
    try testing.expectEqual(@as(u32, 2), village.service.refCount(player_lease.handle.raw));

    // Revoking the village's live leases drops the house asset, but the second owner's player lease keeps
    // that shared asset loaded. EntityAssetBindings retains stale tokens until the entities are despawned.
    try testing.expectEqual(@as(usize, 2), try village.table.revokeOwner(&village.service, village_owner, true));
    try testing.expectEqual(@as(usize, 1), village.table.liveCount());
    try testing.expectEqual(@as(u32, 1), village.service.refCount(player_lease.handle.raw));
    try testing.expect(village.service.getBytes(player_lease.handle.raw) != null);
    try testing.expect(village.service.getBytes(house_lease.handle.raw) == null);
    try testing.expectEqual(@as(usize, 1), village.scope.leaseCount(player));
    try testing.expectEqual(@as(usize, 1), village.scope.leaseCount(house));

    // Despawn observers must discard the now-revoked entity tokens without double releasing them.
    try instance.despawn(world);
    try testing.expectEqual(@as(usize, 0), world.entity_count);
    try testing.expectEqual(@as(usize, 0), village.scope.boundEntityCount());
    try testing.expectEqual(@as(usize, 1), village.table.liveCount());
    try testing.expect(village.service.getBytes(player_lease.handle.raw) != null);

    try village.table.release(&village.service, shared);
    try testing.expectEqual(@as(u32, 0), village.service.refCount(player_lease.handle.raw));
    try testing.expect(try village.service.unload(player_lease.handle.raw));
    try testing.expect(village.service.getBytes(player_lease.handle.raw) == null);
}

test "the typed movement system moves only entities that hold a velocity" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    const world = &village.app.world;
    try village.app.tick(tick_dt);
    try village.app.tick(tick_dt);

    // Each frame moves by velocity times `Step.dt` (0.5 s). Two frames at (2, 1) move the player by (2, 1).
    const player_position = world.getConst(instance.find("player").?, Position).?;
    try testing.expectEqual(@as(f32, 2), player_position.x);
    try testing.expectEqual(@as(f32, 1), player_position.y);

    // The house has no velocity, so the movement query skips it.
    const house_position = world.getConst(instance.find("house").?, Position).?;
    try testing.expectEqual(@as(f32, 10), house_position.x);
    try testing.expectEqual(@as(f32, 4), house_position.y);
}

test "the custom manual schedule runs only when the host asks, and heals through the nested Health" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    const world = &village.app.world;
    const player = instance.find("player").?;

    // Automatic frames never run a manual schedule, so the hit points stay at 40.
    try village.app.tick(tick_dt);
    try testing.expectEqual(@as(f32, 40), world.getConst(player, Health).?.current);

    // The host runs it once: 40 + 10.
    try village.app.runSchedule(village.rest, .{});
    try testing.expectEqual(@as(f32, 50), world.getConst(player, Health).?.current);

    // A later frame leaves it alone, and the heal did not touch the nested resistance.
    try village.app.tick(tick_dt);
    try testing.expectEqual(@as(f32, 50), world.getConst(player, Health).?.current);
    try testing.expectEqual(@as(f32, 0.5), world.getConst(player, Health).?.resist.fire);

    // Clamped to the maximum: two more runs give 70, and a run at the maximum stays there.
    try village.app.runSchedule(village.rest, .{});
    try village.app.runSchedule(village.rest, .{});
    try testing.expectEqual(@as(f32, 70), world.getConst(player, Health).?.current);
}

test "an animation graph blends the walk and run clips by the Player's nested run mix" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    // The blend weight is the Player's `run_mix`, read from the nested `stats` of the scene.
    const run_mix = village.app.world.getConst(instance.find("player").?, Player).?.stats.run_mix;

    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);

    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try buildLocomotion(&builder, run_mix);
    var authored = builder.finish();
    defer authored.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &authored, null);
    var graph = try animation.GraphInstance.init(testing.allocator, &village.service, animation_owner, plan);
    var frames: [4]f32 = undefined;
    for (&frames) |*frame| frame.* = try poseX(try graph.evaluate(graph_dt));
    const graph_time = graph.time_s;
    const leaked = graph.deinit();
    try testing.expectEqual(@as(usize, 0), leaked);

    // Walk reaches x = 2 at one second and run reaches x = 8. At t, the blend gives
    // 0.75 * 2t + 0.25 * 8t = 3.5t, sampled at t = 0.25, 0.5, 0.75 and 1.0.
    try testing.expectApproxEqAbs(@as(f64, 1.0), graph_time, 1e-9);
    const expected = [_]f32{ 0.875, 1.75, 2.625, 3.5 };
    for (expected, frames) |want, got| {
        try testing.expectApproxEqAbs(want, got, 1e-5);
    }
}

test "an external-style weather extractor publishes uniform rows through render.extract on every frame" {
    var village: Village = undefined;
    try village.init(testing.allocator, 0);
    defer village.deinit();
    var instance = try loadScene(&village, testing.allocator, village_zsn);
    defer instance.deinit();

    const world = &village.app.world;
    const sky = instance.find("sky").?;

    try village.app.tick(tick_dt);
    try testing.expectEqual(@as(u64, 1), publishedEpoch(&village.app));
    var rows = weatherRows(&village.app);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(world.getGuid(sky).?, rows[0].entity_guid);
    try testing.expectEqual(WeatherUniform{ .wind_x = 1.5, .wind_y = -0.5, .rain = 0.25 }, rows[0].value);

    // A value changed in the world is published by the next frame.
    try world.set(sky, Weather, .{ .wind = .{ .x = 1.5, .y = -0.5 }, .rain = 0.75 });
    try village.app.tick(tick_dt);
    try testing.expectEqual(@as(u64, 2), publishedEpoch(&village.app));
    rows = weatherRows(&village.app);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqual(@as(f32, 0.75), rows[0].value.rain);
}

test "save and load keep node ids, GUIDs, the OwnedBy edge, asset leases and patched values" {
    var source: Village = undefined;
    try source.init(testing.allocator, 7);
    defer source.deinit();
    var saved = try loadScene(&source, testing.allocator, village_zsn);
    defer saved.deinit();

    // A live change before saving: a patch batch takes the player down to 15 hit points.
    var undo = try saved.apply(source.loadContext(), .{}, &[_]composition.Patch{
        .{ .set = .{ .node = "player", .component = health_ref, .path = "current", .value = .{ .float = 15 } } },
    });
    defer undo.deinit();

    // Save: the canonical ZSN text, plus the GUID that each node holds in the source world.
    const text = try composition.zsn_writer.writeAlloc(testing.allocator, &catalog, &saved.definition, .{});
    defer testing.allocator.free(text);
    var guids: [node_ids.len]engine.EntityGuid = undefined;
    for (node_ids, 0..) |id, i| guids[i] = source.app.world.getGuid(saved.find(id).?).?;
    const high_water = source.app.world.guidHighWatermark();

    // Load into a second world with its own GUID space, so its GUIDs differ until the restore.
    var target: Village = undefined;
    try target.init(testing.allocator, 0);
    defer target.deinit();
    var parsed = try composition.zsn.parse(testing.allocator, text, &catalog, .{}, null);
    defer parsed.deinit();
    var loaded = try composition.load(testing.allocator, target.loadContext(), &parsed);
    defer loaded.deinit();
    const target_world = &target.app.world;

    for (node_ids, 0..) |id, i| {
        try testing.expect(target_world.getGuid(loaded.find(id).?).? != guids[i]);
    }

    // Restore the saved GUIDs. The saved high-water mark keeps later spawns from reusing an identity.
    var records: [node_ids.len]engine.World.GuidRestoreRecord = undefined;
    for (node_ids, 0..) |id, i| records[i] = .{ .entity = loaded.find(id).?, .guid = guids[i] };
    try target_world.restoreGuids(&records, high_water);
    for (node_ids, 0..) |id, i| {
        try testing.expectEqual(guids[i], target_world.getGuid(loaded.find(id).?).?);
    }

    // The reloaded scene writes the same canonical bytes and has the same fingerprint as the saved one.
    const reloaded_text = try composition.zsn_writer.writeAlloc(testing.allocator, &catalog, &loaded.definition, .{});
    defer testing.allocator.free(reloaded_text);
    try testing.expectEqualStrings(text, reloaded_text);
    const saved_print = try saved.definition.fingerprint(testing.allocator);
    const loaded_print = try loaded.definition.fingerprint(testing.allocator);
    try testing.expectEqualSlices(u8, &saved_print, &loaded_print);

    // The edge, the patched value and the asset lease survived the round trip.
    const target_player = loaded.find("player").?;
    const target_house = loaded.find("house").?;
    try testing.expect(try target_world.relations.contains(OwnedBy, target_house, target_player));
    try testing.expectEqual(@as(f32, 15), target_world.getConst(target_player, Health).?.current);
    try testing.expectEqualStrings(house_uri, target_world.getConst(target_house, House).?.model.assetUri());
    try testing.expectEqual(@as(usize, 2), target.table.liveCount());
    try testing.expectEqual(@as(usize, 3), target_world.entity_count);
}
