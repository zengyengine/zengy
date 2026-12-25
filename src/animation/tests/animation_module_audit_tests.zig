//! Regression tests from the 0.5 module audit: asset name resolution, graph failure isolation and graph ownership.

const std = @import("std");
const engine = @import("engine");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;

/// App with the asset service, an in-memory source and the animation module.
const Fixture = struct {
    app: engine.App,
    memory: assets.MemoryAssetSource,
    pool: engine.TaskPool,

    fn init(self: *Fixture) !void {
        self.app = engine.App.init(testing.allocator, .{});
        errdefer self.app.deinit();
        try self.app.resources.insert(assets.AssetService, assets.AssetService.init(testing.allocator));
        self.memory = assets.MemoryAssetSource.init(testing.allocator);
        errdefer self.memory.deinit();
        try self.assetService().registerSource(self.memory.descriptor("mem", "memory", 100, 9999));
        try self.app.registerModule(animation.module());
        try self.app.initialize();
        self.pool = try engine.TaskPool.init(testing.allocator, testing.io, .{});
    }

    fn deinit(self: *Fixture) void {
        self.pool.deinit();
        self.app.deinit();
        self.memory.deinit();
    }

    fn assetService(self: *Fixture) *assets.AssetService {
        return self.app.resources.get(assets.AssetService).?;
    }

    fn service(self: *Fixture) *animation.AnimationService {
        return self.app.resources.get(animation.AnimationService).?;
    }

    fn registerClip(self: *Fixture, name: []const u8) !u64 {
        return self.service().registerClip(try animation.AnimationClip.init(testing.allocator, 1.0, name));
    }
};

const controller_json =
    \\{
    \\  "name": "hero",
    \\  "blend_spaces_1d": [ { "id": 1, "samples": [ { "position": 0, "clip_uri": "walk" }, { "position": 1, "clip_id": "run" } ] } ],
    \\  "blend_spaces_2d": [ { "id": 2, "samples": [ { "x": 0, "y": 0, "clip_id": "run" } ] } ],
    \\  "state_machines": [ { "initial_state_id": 1, "states": [
    \\    { "id": 1, "name": "walk", "clip_id": "walk" },
    \\    { "id": 2, "name": "move", "blend_space_1d": 1 }
    \\  ] } ]
    \\}
;

const unknown_clip_json =
    \\{ "name": "hero", "state_machines": [ { "initial_state_id": 1, "states": [
    \\  { "id": 1, "name": "walk", "clip_id": "walk" }, { "id": 2, "name": "gone", "clip_uri": "missing" } ] } ] }
;

test "an .animctrl loaded on a worker resolves clip names when it commits on the main thread" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.memory.put("hero.animctrl", controller_json);

    var request = try f.assetService().requestLoad(&f.pool, "memory://hero.animctrl");
    defer request.deinit();
    try testing.expect(try f.pool.runOne());

    // The worker is done. Names registered since then are visible, so the worker cannot have read the clip table.
    const walk = try f.registerClip("walk");
    const run = try f.registerClip("run");
    const handle = (try request.complete()).?;

    const loaded = f.assetService().getTyped(animation.LoadedControllerAsset, handle).?;
    const controller = f.service().getController(loaded.controller_id).?;
    try testing.expectEqual(walk, controller.blend_spaces_1d[0].samples[0].clip_id);
    try testing.expectEqual(run, controller.blend_spaces_1d[0].samples[1].clip_id);
    try testing.expectEqual(run, controller.blend_spaces_2d[0].samples[0].clip_id);
    try testing.expectEqual(walk, controller.state_machines[0].states[0].kind.clip);
}

test "an .animctrl naming an unknown clip fails sync, async and reload without partial state" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const walk = try f.registerClip("walk");
    _ = try f.registerClip("run");
    try f.memory.put("bad.animctrl", unknown_clip_json);

    try testing.expectError(error.InvalidAnimCtrlJson, f.assetService().loadUri("memory://bad.animctrl"));
    {
        var request = try f.assetService().requestLoad(&f.pool, "memory://bad.animctrl");
        defer request.deinit();
        try testing.expect(try f.pool.runOne());
        try testing.expectError(error.InvalidAnimCtrlJson, request.complete());
    }
    try testing.expectEqual(@as(usize, 0), f.service().controllers.count());
    try testing.expectEqual(@as(u32, 1), f.service().clips.get(walk).?.ref_count);

    // A refused reload keeps the committed controller and reports the error.
    try f.memory.put("hero.animctrl", controller_json);
    const handle = try f.assetService().loadUri("memory://hero.animctrl");
    const controller_id = f.assetService().getTyped(animation.LoadedControllerAsset, handle).?.controller_id;
    const refs = f.service().clips.get(walk).?.ref_count;
    try f.memory.put("hero.animctrl", unknown_clip_json);
    try testing.expectError(error.InvalidAnimCtrlJson, f.assetService().reloadUri("memory://hero.animctrl"));
    try testing.expectEqual(@as(?anyerror, error.InvalidAnimCtrlJson), f.assetService().getReloadError(handle));
    try testing.expectEqual(controller_id, f.assetService().getTyped(animation.LoadedControllerAsset, handle).?.controller_id);
    try testing.expectEqual(@as(usize, 1), f.service().controllers.count());
    try testing.expectEqual(refs, f.service().clips.get(walk).?.ref_count);
}

fn customPose(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    return .{ .pose = .{} };
}

const custom_node: animation.NodeDescriptor = .{
    .id = "test.late_pose",
    .output = .{ .name = "out", .pin_type = .pose },
    .evaluate = customPose,
};

/// Encodes a graph whose pose source is `custom_node`. The caller frees the text.
fn customGraphText() ![]u8 {
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    _ = try registry.register(custom_node);
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("pose", custom_node.id, &.{});
    try b.addNode("output", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "output", "in");
    try b.setOutput("output");
    var asset = b.finish();
    defer asset.deinit();
    return animation.graph_format.write(testing.allocator, &registry, &asset);
}

test "a .zanim loaded on a worker is checked against the node registry when it commits" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const text = try customGraphText();
    defer testing.allocator.free(text);
    try f.memory.put("late.zanim", text);

    {
        // The type is still unknown at commit, so the error reaches the caller.
        var request = try f.assetService().requestLoad(&f.pool, "memory://late.zanim");
        defer request.deinit();
        try testing.expect(try f.pool.runOne());
        try testing.expectError(error.UnknownNodeType, request.complete());
    }
    try testing.expectError(error.UnknownNodeType, f.assetService().loadUri("memory://late.zanim"));

    var request = try f.assetService().requestLoad(&f.pool, "memory://late.zanim");
    defer request.deinit();
    try testing.expect(try f.pool.runOne());
    _ = try f.service().registerGraphNode(custom_node);
    const handle = (try request.complete()).?;
    const asset = f.assetService().getTyped(animation.AnimationGraphAsset, handle).?;
    try testing.expectEqualStrings(custom_node.id, asset.nodes[0].type_id);
}

test "a .zanim whose declared pins do not match the registered node fails every load path" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    _ = try f.service().registerGraphNode(custom_node);
    const good = try customGraphText();
    defer testing.allocator.free(good);
    const cases = [_]struct { pin: []const u8, err: anyerror }{
        .{ .pin = "", .err = error.DeclaredPinMismatch },
        .{ .pin = "pin out other pose\n", .err = error.DeclaredPinMismatch },
        .{ .pin = "pin in out pose\n", .err = error.DeclaredPinMismatch },
        .{ .pin = "pin out out pose\npin out out pose\n", .err = error.DeclaredPinMismatch },
        .{ .pin = "pin out out scalar\n", .err = error.DeclaredPinTypeMismatch },
    };
    for (cases) |case| {
        const text = try std.mem.replaceOwned(u8, testing.allocator, good, "pin out out pose\n", case.pin);
        defer testing.allocator.free(text);
        try f.memory.put("pins.zanim", text);
        try testing.expectError(case.err, f.assetService().loadUri("memory://pins.zanim"));
        var request = try f.assetService().requestLoad(&f.pool, "memory://pins.zanim");
        defer request.deinit();
        try testing.expect(try f.pool.runOne());
        try testing.expectError(case.err, request.complete());
    }

    // A refused reload keeps the committed graph.
    try f.memory.put("pins.zanim", good);
    const handle = try f.assetService().loadUri("memory://pins.zanim");
    const broken = try std.mem.replaceOwned(u8, testing.allocator, good, "pin out out pose\n", "");
    defer testing.allocator.free(broken);
    try f.memory.put("pins.zanim", broken);
    try testing.expectError(error.DeclaredPinMismatch, f.assetService().reloadUri("memory://pins.zanim"));
    try testing.expectEqual(@as(usize, 2), f.assetService().getTyped(animation.AnimationGraphAsset, handle).?.nodes.len);
}
