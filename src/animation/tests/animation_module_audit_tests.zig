//! Regression tests from the 0.5 module audit: asset name resolution, graph failure isolation and graph ownership.

const std = @import("std");
const engine = @import("engine");
const animation = @import("animation");
const assets = @import("assets");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;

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

const pass_node_id = "test.skeleton_pass";
const fail_node_id = "test.skeleton_fail";
var fail_node_active = true;

fn skeletonPass(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const source = ctx.pose_source orelse return error.MissingPoseSource;
    const out = ctx.skeleton_out orelse return error.MissingPoseSource;
    @memcpy(out, source.poses[0..source.bone_count]);
    return .{ .skeleton_pose = out };
}

fn skeletonFail(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    if (fail_node_active) return error.InvalidParamValue;
    return skeletonPass(ctx);
}

/// Builds a skeleton graph whose single source is the node type `source_id`.
fn makeSkeletonGraph(asset_svc: *assets.AssetService, source_id: []const u8) !animation.GraphInstance {
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    _ = try registry.register(.{ .id = pass_node_id, .output = .{ .name = "out", .pin_type = .skeleton_pose }, .evaluate = skeletonPass });
    _ = try registry.register(.{ .id = fail_node_id, .output = .{ .name = "out", .pin_type = .skeleton_pose }, .evaluate = skeletonFail });
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("source", source_id, &.{});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("source", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    return animation.GraphInstance.init(testing.allocator, asset_svc, 77, try animation.compileGraph(testing.allocator, &registry, &asset, null));
}

/// Registers a one-state controller whose clip moves `target` from x = 0 to x = 1 in one second.
fn makeController(f: *Fixture, target: animation.TargetId) !u64 {
    var clip = try animation.AnimationClip.init(testing.allocator, 1.0, "move");
    try clip.addVec3Track(target, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    const clip_id = try f.service().registerClip(clip);
    const states = [_]animation.AnimationState{.{ .id = 1, .name = "move", .kind = .{ .clip = clip_id } }};
    const machines = [_]animation.AnimationStateMachine{.{ .states = &states, .initial_state_id = 1 }};
    return f.service().registerController(.{ .name = "move", .state_machines = &machines });
}

const Rig = struct { animator: engine.EntityHandle, bone: engine.EntityHandle };

fn spawnRig(f: *Fixture, controller: u64, target: animation.TargetId) !Rig {
    const world = &f.app.world;
    const rig: Rig = .{ .animator = try world.spawn(), .bone = try world.spawn() };
    try world.set(rig.animator, animation.Animator, .{ .controller_id = controller });
    try world.set(rig.bone, LocalTransform3D, .{});
    try world.set(rig.bone, animation.AnimationTarget, .{ .id = target, .player = rig.animator });
    return rig;
}

test "an Animator with a broken graph is skipped and every other Animator keeps running" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const world = &f.app.world;
    const target = animation.targetIdFromName("Root");
    const controller = try makeController(&f, target);
    var rigs: [5]Rig = undefined;
    for (&rigs) |*rig| rig.* = try spawnRig(&f, controller, target);

    fail_node_active = true;
    var good = try makeSkeletonGraph(f.assetService(), pass_node_id);
    const good_handle = try f.service().assignGraphInstance(world, rigs[0].animator, &good);
    try f.app.tick(0.25);
    world.get(rigs[1].animator, animation.Animator).?.graph_handle = 777; // Unknown.
    world.get(rigs[2].animator, animation.Animator).?.graph_handle = good_handle; // Bound to rig 0.
    var bad = try makeSkeletonGraph(f.assetService(), fail_node_id);
    _ = try f.service().assignGraphInstance(world, rigs[3].animator, &bad);

    try f.app.tick(0.25);
    const logs = f.app.diagnostics.total_logs;
    try f.app.tick(0.25);

    // The broken ones keep the pose of their controller; the bound graph still advances once per frame.
    for (rigs) |rig| {
        try testing.expectApproxEqAbs(@as(f32, 0.75), world.getConst(rig.bone, LocalTransform3D).?.translation[0], 1e-4);
    }
    try testing.expectEqual(@as(f64, 0.75), f.service().graphTime(good_handle).?);
    // Each failure is logged once, not once per frame.
    try testing.expectEqual(logs, f.app.diagnostics.total_logs);

    const svc = f.service();
    try testing.expectEqual(error.UnknownGraphHandle, svc.graphFailure(rigs[1].animator).?.err);
    try testing.expectEqual(error.GraphHandleAlreadyBound, svc.graphFailure(rigs[2].animator).?.err);
    try testing.expectEqual(error.InvalidParamValue, svc.graphFailure(rigs[3].animator).?.err);
    try testing.expect(svc.graphFailure(rigs[0].animator) == null);
    try testing.expect(svc.graphFailure(rigs[4].animator) == null);

    // The state clears when the graph recovers, and a flapping graph is still logged once.
    fail_node_active = false;
    try f.app.tick(0);
    try testing.expect(svc.graphFailure(rigs[3].animator) == null);
    fail_node_active = true;
    try f.app.tick(0);
    try testing.expect(svc.graphFailure(rigs[3].animator) != null);
    try testing.expectEqual(logs, f.app.diagnostics.total_logs);
}

test "a graph assigned to an Animator is released when the Animator goes away" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const world = &f.app.world;
    const svc = f.service();
    const target = animation.targetIdFromName("Root");
    const controller = try makeController(&f, target);

    // Spawn and despawn does not accumulate graphs, whether or not the Animator ever advanced.
    for (0..20) |round| {
        const rig = try spawnRig(&f, controller, target);
        var instance = try makeSkeletonGraph(f.assetService(), pass_node_id);
        const handle = try svc.assignGraphInstance(world, rig.animator, &instance);
        if (round % 2 == 0) try f.app.tick(0.1);
        try testing.expect(try world.despawn(rig.bone));
        try testing.expect(try world.despawn(rig.animator));
        try f.app.tick(0.1);
        try testing.expectEqual(@as(usize, 0), svc.graph_instances.count());
        try testing.expectError(error.UnknownGraphHandle, svc.unregisterGraphInstance(handle));
    }

    // Removing only the component releases the graph too.
    const rig = try spawnRig(&f, controller, target);
    var removed = try makeSkeletonGraph(f.assetService(), pass_node_id);
    _ = try svc.assignGraphInstance(world, rig.animator, &removed);
    try f.app.tick(0.1);
    try testing.expect(try world.remove(rig.animator, animation.Animator));
    try f.app.tick(0.1);
    try testing.expectEqual(@as(usize, 0), svc.graph_instances.count());

    // An Animator removed and added again before the next advance keeps its new graph and loses the old one.
    try world.set(rig.animator, animation.Animator, .{ .controller_id = controller });
    var old = try makeSkeletonGraph(f.assetService(), pass_node_id);
    const old_handle = try svc.assignGraphInstance(world, rig.animator, &old);
    try f.app.tick(0.1);
    try testing.expect(try world.remove(rig.animator, animation.Animator));
    try world.set(rig.animator, animation.Animator, .{ .controller_id = controller });
    var new = try makeSkeletonGraph(f.assetService(), pass_node_id);
    const new_handle = try svc.assignGraphInstance(world, rig.animator, &new);
    try f.app.tick(0.1);
    try testing.expect(svc.graphTime(old_handle) == null);
    try testing.expect(svc.graphTime(new_handle).? > 0);

    // The caller may still release an assigned graph early; the later removal does nothing.
    world.get(rig.animator, animation.Animator).?.graph_handle = null;
    try svc.unregisterGraphInstance(new_handle);
    try testing.expect(try world.despawn(rig.animator));
    try f.app.tick(0.1);
    try testing.expectEqual(@as(usize, 0), svc.graph_instances.count());
}

test "a graph registered by the caller survives its Animator and can be attached to another one" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const world = &f.app.world;
    const svc = f.service();
    const target = animation.targetIdFromName("Root");
    const controller = try makeController(&f, target);
    var instance = try makeSkeletonGraph(f.assetService(), pass_node_id);
    const handle = try svc.registerGraphInstance(&instance);

    for (1..4) |round| {
        const rig = try spawnRig(&f, controller, target);
        world.get(rig.animator, animation.Animator).?.graph_handle = handle;
        try f.app.tick(0.25);
        try testing.expectEqual(@as(f64, 0.25) * @as(f64, @floatFromInt(round)), svc.graphTime(handle).?);
        try testing.expect(try world.despawn(rig.bone));
        try testing.expect(try world.despawn(rig.animator));
        try f.app.tick(0.25);
    }
    try svc.unregisterGraphInstance(handle);
}
