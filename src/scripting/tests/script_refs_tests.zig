//! Tests for asset references and scene node handles (`scripting/script_refs`, A09): loading and reading
//! through the script API, stale and unknown references, a missing asset service and scene GUID resolution.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");
const scripting_host = @import("scripting_host");
const api = scripting_host.api;

const Fixture = struct {
    app: engine.App,
    arena_state: std.heap.ArenaAllocator,

    /// The arena is not reset between calls: values returned by one call stay valid for the test.
    fn init(with_assets: bool) !*Fixture {
        const self = try testing.allocator.create(Fixture);
        self.app = engine.App.init(testing.allocator, .{});
        self.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        try self.app.registerModule(scripting_host.module());
        try self.app.initialize();
        if (with_assets) try self.app.resources.insert(assets.AssetService, assets.AssetService.init(testing.allocator));
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.arena_state.deinit();
        self.app.deinit();
        testing.allocator.destroy(self);
    }

    fn registry(self: *Fixture) *api.ApiRegistry {
        return self.app.resources.get(api.ApiRegistry).?;
    }

    fn service(self: *Fixture) *assets.AssetService {
        return self.app.resources.get(assets.AssetService).?;
    }

    fn call(self: *Fixture, qualified: []const u8, args: []const api.Value) api.CallOutcome {
        return self.registry().call(self.arena_state.allocator(), .{}, api.stableId(qualified), args);
    }
};

fn expectErr(outcome: api.CallOutcome, code: api.ErrorCode) !void {
    switch (outcome) {
        .ok => return error.ExpectedFailure,
        .err => |e| try testing.expectEqual(code, e.code),
    }
}

fn expectOk(outcome: api.CallOutcome) !api.Value {
    switch (outcome) {
        .ok => |value| return value,
        .err => |e| {
            std.debug.print("unexpected script error {s}: {s}\n", .{ @tagName(e.code), e.message });
            return error.UnexpectedFailure;
        },
    }
}

/// Loader for `.txt` assets: the payload is the source text itself.
const TextLoader = struct {
    fn load(ctx: *assets.AssetLoadContext, source: []const u8) !void {
        try ctx.setPrimaryBytes("test/text", source);
    }
};
const text_loader = assets.AssetLoaderVTable{ .load = TextLoader.load };

// ---------------------------------------------------------------- asset references

test "asset references load, read and report stale after the asset is unloaded" {
    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("crate.txt", "crate");

    const fx = try Fixture.init(true);
    defer fx.deinit();
    try fx.service().registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try fx.service().registerLoader(.{ .id = "txt", .extension = ".txt", .vtable = &text_loader });

    const loaded = try expectOk(fx.call("engine.asset_load", &.{.{ .string = "memory://crate.txt" }}));
    try testing.expectEqual(@as(usize, 1), loaded.record.len);
    try testing.expectEqualStrings("memory://crate.txt", (try expectOk(fx.call("engine.asset_uri", &.{loaded}))).string);
    try testing.expectEqualStrings("ready", (try expectOk(fx.call("engine.asset_state", &.{loaded}))).string);

    const found = try expectOk(fx.call("engine.asset_find", &.{.{ .string = "memory://crate.txt" }}));
    try testing.expectEqual(loaded.record[0].int, found.record[0].int);
    const missing = try expectOk(fx.call("engine.asset_find", &.{.{ .string = "memory://none.txt" }}));
    try testing.expect(std.meta.activeTag(missing) == .nil);

    // Unloading the asset makes the held reference stale. Reading it fails with a clear error, not a crash.
    const handle: assets.AssetHandle = @bitCast(@as(u64, @bitCast(loaded.record[0].int)));
    try testing.expect(try fx.service().unload(handle));
    try expectErr(fx.call("engine.asset_uri", &.{loaded}), .stale_reference);
    try expectErr(fx.call("engine.asset_state", &.{loaded}), .stale_reference);

    // Loading the URI again yields a fresh reference. The old one stays stale.
    const reloaded = try expectOk(fx.call("engine.asset_load", &.{.{ .string = "memory://crate.txt" }}));
    try testing.expect(reloaded.record[0].int != loaded.record[0].int);
    try expectErr(fx.call("engine.asset_state", &.{loaded}), .stale_reference);
    try testing.expectEqualStrings("ready", (try expectOk(fx.call("engine.asset_state", &.{reloaded}))).string);
}

test "asset references to unknown URIs and forged handles fail with reference errors" {
    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();

    const fx = try Fixture.init(true);
    defer fx.deinit();
    try fx.service().registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try fx.service().registerLoader(.{ .id = "txt", .extension = ".txt", .vtable = &text_loader });

    try expectErr(fx.call("engine.asset_load", &.{.{ .string = "memory://absent.txt" }}), .unknown_reference);
    try expectErr(fx.call("engine.asset_load", &.{.{ .string = "memory://../escape.txt" }}), .unknown_reference);

    // A record whose id names no slot is stale, whatever its bits are.
    const forged: api.Value = .{ .record = &.{.{ .int = 0x7fff_ffff }} };
    try expectErr(fx.call("engine.asset_uri", &.{forged}), .stale_reference);
    try expectErr(fx.call("engine.asset_state", &.{forged}), .stale_reference);
}

test "asset functions fail with capability_unavailable when no asset service is installed" {
    const fx = try Fixture.init(false);
    defer fx.deinit();

    try expectErr(fx.call("engine.asset_load", &.{.{ .string = "memory://x.txt" }}), .capability_unavailable);
    try expectErr(fx.call("engine.asset_find", &.{.{ .string = "memory://x.txt" }}), .capability_unavailable);
    const ref: api.Value = .{ .record = &.{.{ .int = 1 }} };
    try expectErr(fx.call("engine.asset_uri", &.{ref}), .capability_unavailable);
}

test "asset references must match the AssetRef record shape" {
    const fx = try Fixture.init(true);
    defer fx.deinit();

    try expectErr(fx.call("engine.asset_uri", &.{.{ .int = 1 }}), .type_mismatch);
    try expectErr(fx.call("engine.asset_uri", &.{.{ .record = &.{ .{ .int = 1 }, .{ .int = 2 } } }}), .type_mismatch);
}

// ---------------------------------------------------------------- scene nodes

test "scene nodes keep their GUID and go stale when the entity is destroyed" {
    const fx = try Fixture.init(false);
    defer fx.deinit();

    const e = try fx.app.world.spawn();
    const node = try expectOk(fx.call("engine.scene_node", &.{.{ .entity = e.toU64() }}));
    var buf: [32]u8 = undefined;
    const expected = try std.fmt.bufPrint(&buf, "{x:0>32}", .{fx.app.world.getGuid(e).?});
    try testing.expectEqualStrings(expected, node.record[0].string);

    const resolved = try expectOk(fx.call("engine.scene_resolve", &.{node}));
    try testing.expectEqual(e.toU64(), resolved.entity);

    try testing.expect(try fx.app.world.despawn(e));
    try expectErr(fx.call("engine.scene_resolve", &.{node}), .stale_reference);
    try expectErr(fx.call("engine.scene_node", &.{.{ .entity = e.toU64() }}), .stale_entity);
}

test "scene_resolve rejects malformed and unassigned GUIDs" {
    const fx = try Fixture.init(false);
    defer fx.deinit();

    try expectErr(fx.call("engine.scene_resolve", &.{.{ .record = &.{.{ .string = "short" }} }}), .unknown_reference);
    try expectErr(fx.call("engine.scene_resolve", &.{.{ .record = &.{.{ .string = "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz" }} }}), .unknown_reference);
    try expectErr(fx.call("engine.scene_resolve", &.{.{ .record = &.{.{ .string = "00000000000000000000000000000000" }} }}), .unknown_reference);
    // A well-formed GUID that no live entity carries is stale, not unknown.
    try expectErr(fx.call("engine.scene_resolve", &.{.{ .record = &.{.{ .string = "ffffffffffffffffffffffffffffffff" }} }}), .stale_reference);
}

test "scene_resolve does not resolve a GUID owned by another World" {
    const fx = try Fixture.init(false);
    defer fx.deinit();

    var other = engine.App.init(testing.allocator, .{});
    defer other.deinit();
    try other.world.setGuidNamespace(0xBEEF);
    const foreign = try other.world.spawn();
    const guid = other.world.getGuid(foreign).?;
    var buf: [32]u8 = undefined;
    const foreign_node: api.Value = .{ .record = &.{.{ .string = try std.fmt.bufPrint(&buf, "{x:0>32}", .{guid}) }} };

    try expectErr(fx.call("engine.scene_resolve", &.{foreign_node}), .stale_reference);
}
