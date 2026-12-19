//! Graph root-motion tests: every clip-sampling node reports its own loop-aware root delta, and the graph
//! combines those deltas with the weights it uses for poses. The Animator then accumulates the combined delta.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;
const Clip = animation.AnimationClip;
const LocalTransform3D = scene.incremental.LocalTransform3D;

const owner: u64 = 4242;
const dt: f32 = 0.125;
const walk_uri = "project://anim/root_walk.bin";
const run_uri = "project://anim/root_run.bin";

fn rootId() animation.TargetId {
    return animation.targetIdFromName("Root");
}

fn spineId() animation.TargetId {
    return animation.targetIdFromName("Spine");
}

/// Controller clip that never moves the root, so the controller contributes no root motion.
fn makeIdleClip(allocator: std.mem.Allocator) !Clip {
    var clip = try Clip.init(allocator, 1.0, "idle");
    errdefer clip.deinit();
    try clip.addVec3Track(spineId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 0, 1, 0 } }, .linear);
    return clip;
}

/// Root walk clip: the root moves linearly from x = 0 to x = 1 over one second (1 unit/s).
fn decodeWalkClip(allocator: std.mem.Allocator, _: []const u8) anyerror!Clip {
    var clip = try Clip.init(allocator, 1.0, "walk");
    errdefer clip.deinit();
    try clip.addVec3Track(rootId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    return clip;
}

/// Root run clip: the root moves linearly from z = 0 to z = 3 over half a second (6 units/s).
fn decodeRunClip(allocator: std.mem.Allocator, _: []const u8) anyerror!Clip {
    var clip = try Clip.init(allocator, 0.5, "run");
    errdefer clip.deinit();
    try clip.addVec3Track(rootId(), .translation, &.{ 0.0, 0.5 }, &.{ .{ 0, 0, 0 }, .{ 0, 0, 3 } }, .linear);
    return clip;
}

fn destroyClip(_: std.mem.Allocator, clip: *Clip) void {
    clip.deinit();
}

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

const Harness = struct {
    app: engine.App,
    asset_svc: assets.AssetService,
    registry: animation.NodeRegistry,
    rig: engine.EntityHandle = undefined,

    /// Initializes in place. `self` must not move afterwards.
    fn init(self: *Harness, allocator: std.mem.Allocator) !void {
        self.app = engine.App.init(allocator, .{});
        errdefer self.app.deinit();
        try self.app.registerModule(animation.module());
        try self.app.initialize();

        self.asset_svc = assets.AssetService.init(allocator);
        errdefer self.asset_svc.deinit();
        try self.asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
        _ = try self.asset_svc.loadTypedFromBytes(Clip, walk_uri, "walk", decodeWalkClip, destroyClip);
        _ = try self.asset_svc.loadTypedFromBytes(Clip, run_uri, "run", decodeRunClip, destroyClip);

        self.registry = animation.NodeRegistry.init(allocator);
        errdefer self.registry.deinit();
        try builtins.registerBuiltins(&self.registry);

        const svc = self.service();
        const clip_id = try svc.registerClip(try makeIdleClip(allocator));
        const states = [_]animation.AnimationState{
            .{ .id = 1, .name = "idle", .kind = .{ .clip = clip_id }, .looping = true },
        };
        const sms = [_]animation.AnimationStateMachine{
            .{ .states = &states, .transitions = &.{}, .initial_state_id = 1 },
        };
        const ctrl = try svc.registerController(.{ .name = "rig_idle", .state_machines = &sms });

        self.rig = try self.app.world.spawn();
        try self.app.world.set(self.rig, animation.Animator, .{ .controller_id = ctrl, .root_bone_target = rootId() });
        _ = try self.spawnBone(rootId());
        _ = try self.spawnBone(spineId());
    }

    fn deinit(self: *Harness) void {
        self.app.deinit();
        self.registry.deinit();
        self.asset_svc.deinit();
    }

    fn spawnBone(self: *Harness, target: animation.TargetId) !engine.EntityHandle {
        const bone = try self.app.world.spawn();
        try self.app.world.set(bone, LocalTransform3D, .{});
        try self.app.world.set(bone, animation.AnimationTarget, .{ .id = target, .player = self.rig });
        return bone;
    }

    fn service(self: *Harness) *animation.AnimationService {
        return self.app.resources.get(animation.AnimationService).?;
    }

    fn animator(self: *Harness) *animation.Animator {
        return self.app.world.get(self.rig, animation.Animator).?;
    }

    /// Compiles `asset` with the harness registry and assigns it to the rig's Animator.
    fn assign(self: *Harness, asset: *const animation.AnimationGraphAsset) !animation.GraphHandle {
        var instance = try animation.GraphInstance.init(
            testing.allocator,
            &self.asset_svc,
            owner,
            try animation.compileGraph(testing.allocator, &self.registry, asset, null),
        );
        const handle = try self.service().registerGraphInstance(&instance);
        self.animator().graph_handle = handle;
        return handle;
    }

    fn tick(self: *Harness) !void {
        try self.app.tick(dt);
    }
};

/// Adds a clip sampler of the root bone named `name`.
fn addRootClip(b: *animation.GraphBuilder, name: []const u8, uri: []const u8, loop: f32, speed: f32) !void {
    try b.addNode(name, builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(uri) } },
        .{ .name = "target", .value = .{ .target = rootId() } },
        .{ .name = "loop", .value = .{ .scalar = loop } },
        .{ .name = "speed", .value = .{ .scalar = speed } },
    });
}

/// Connects `pose_node.out` into the root bone of the Animator skeleton and makes that the graph output.
fn finishRootGraph(b: *animation.GraphBuilder, pose_node: []const u8) !void {
    try b.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("root", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = rootId() } }});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("base", "out", "root", "base");
    try b.connect(pose_node, "out", "root", "pose");
    try b.connect("root", "out", "result", "in");
    try b.setOutput("result");
}

test "looping graph clip accumulates root motion across wraps without a backward jump" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 1, 1);
    try finishRootGraph(&b, "walk");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);

    // 1 unit/s for 0.125 s per frame; 40 frames cross the 1 s loop boundary four times.
    var total: f32 = 0;
    for (0..40) |frame| {
        try h.tick();
        const delta = h.animator().root_motion.translation[0];
        if (@abs(delta - dt) > 1e-4) {
            std.debug.print("frame {d}: root delta {d}, expected {d}\n", .{ frame, delta, dt });
            return error.TestUnexpectedResult;
        }
        total += delta;
        // The visual root displacement is removed, so the motion is never applied twice.
        try testing.expectApproxEqAbs(@as(f32, 0), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 1e-5);
    }
    try testing.expectApproxEqAbs(@as(f32, 40 * dt), total, 1e-3);
}

test "blend of two looping clips reports the weighted root delta across wraps" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 1, 1);
    try addRootClip(&b, "run", run_uri, 1, 1);
    try b.addNode("mix", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.25 } }});
    try b.connect("walk", "out", "mix", "a");
    try b.connect("run", "out", "mix", "b");
    try finishRootGraph(&b, "mix");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);

    // Walk moves x at 1 unit/s with weight 0.75; run moves z at 6 units/s with weight 0.25. Run wraps every
    // fourth frame and walk every eighth, and neither wrap shows up in the delta.
    for (0..24) |_| {
        try h.tick();
        const delta = h.animator().root_motion;
        try testing.expectApproxEqAbs(@as(f32, 0.75 * 1 * dt), delta.translation[0], 1e-4);
        try testing.expectApproxEqAbs(@as(f32, 0), delta.translation[1], 1e-5);
        try testing.expectApproxEqAbs(@as(f32, 0.25 * 6 * dt), delta.translation[2], 1e-4);
    }
}

test "reverse playback of a looping clip moves the root backwards across a wrap" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 1, -1);
    try finishRootGraph(&b, "walk");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);

    // The first frame already wraps from clip time 0 back to 0.875; later wraps follow every eight frames.
    var total: f32 = 0;
    for (0..20) |_| {
        try h.tick();
        const delta = h.animator().root_motion.translation[0];
        try testing.expectApproxEqAbs(@as(f32, -dt), delta, 1e-4);
        total += delta;
    }
    try testing.expectApproxEqAbs(@as(f32, -20 * dt), total, 1e-3);
}

test "non-looping graph clip stops contributing root motion after its end" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 0, 1);
    try finishRootGraph(&b, "walk");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);

    // The one-second clip covers exactly eight frames; after its end both sample times clamp to the end pose.
    var total: f32 = 0;
    for (0..16) |frame| {
        try h.tick();
        const delta = h.animator().root_motion.translation[0];
        const expected: f32 = if (frame < 8) dt else 0;
        try testing.expectApproxEqAbs(expected, delta, 1e-4);
        total += delta;
    }
    try testing.expectApproxEqAbs(@as(f32, 1), total, 1e-4);
}

/// Custom root sampler written against the original node contract: it wraps the clip itself and never reports
/// root motion.
fn evalSilentWrappedRoot(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const clip = ctx.clip orelse return error.MissingClipPayload;
    const t: f32 = @floatCast(@mod(ctx.time_s, @as(f64, clip.duration_s)));
    return animation.graph.PinValue{ .pose = .{ .translation = clip.sampleTarget(rootId(), t).translation } };
}

/// Custom node that opts in: a constant pose that reports a fixed delta per second of graph time.
fn evalReportingRoot(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const half_turn_per_s = std.math.pi * ctx.delta_s / 2.0;
    ctx.reportRootMotion(.{
        .translation = .{ 2 * ctx.delta_s, 0, -ctx.delta_s },
        .rotation = .{ 0, @sin(half_turn_per_s / 2.0), 0, @cos(half_turn_per_s / 2.0) },
    });
    return animation.graph.PinValue{ .pose = .{ .translation = .{ 5, 0, 0 } } };
}

const silent_params = [_]animation.node_registry.ParamDesc{.{ .name = "clip", .kind = .clip }};
const silent_desc: animation.NodeDescriptor = .{
    .id = "test.silent_wrapped_root",
    .output = .{ .name = "out", .pin_type = .pose },
    .params = &silent_params,
    .evaluate = evalSilentWrappedRoot,
};
const reporting_desc: animation.NodeDescriptor = .{
    .id = "test.reporting_root",
    .output = .{ .name = "out", .pin_type = .pose },
    .evaluate = evalReportingRoot,
};

/// Builds `custom -> output` and returns an instance that tracks root motion for the root bone.
fn customRootInstance(h: *Harness, type_id: []const u8, with_clip: bool) !animation.GraphInstance {
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    if (with_clip) {
        try b.addNode("custom", type_id, &.{.{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(walk_uri) } }});
    } else {
        try b.addNode("custom", type_id, &.{});
    }
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("custom", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &h.asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &h.registry, &asset, null),
    );
    instance.root_motion_target = rootId();
    return instance;
}

test "custom node that reports no root motion keeps its pose and contributes a zero delta" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    _ = try h.registry.register(silent_desc);

    var instance = try customRootInstance(&h, silent_desc.id, true);
    defer _ = instance.deinit();
    for (1..20) |frame| {
        const value = try instance.evaluate(dt);
        const expected_x: f32 = @floatCast(@mod(@as(f64, @floatFromInt(frame)) * dt, 1.0));
        try testing.expectApproxEqAbs(expected_x, value.pose.translation[0], 1e-5);
        try testing.expectEqual(animation.RootMotionDelta.zero, instance.root_motion);
    }

    // Through the Animator the same node leaves the controller's root motion alone (zero here) and never
    // reintroduces the backward jump of differencing the wrapped pose.
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("custom", silent_desc.id, &.{.{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(walk_uri) } }});
    try finishRootGraph(&b, "custom");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);
    for (0..12) |_| {
        try h.tick();
        try testing.expectEqual(animation.RootMotionDelta.zero, h.animator().root_motion);
    }
}

test "custom node reports a root delta through the node context" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    _ = try h.registry.register(reporting_desc);

    var instance = try customRootInstance(&h, reporting_desc.id, false);
    defer _ = instance.deinit();
    const value = try instance.evaluate(0.5);
    try testing.expectEqual(@as(f32, 5), value.pose.translation[0]);
    try testing.expectApproxEqAbs(@as(f32, 1), instance.root_motion.translation[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -0.5), instance.root_motion.translation[2], 1e-6);
    // A quarter turn about +Y in half a second.
    try testing.expectApproxEqAbs(@sin(std.math.pi / 8.0), instance.root_motion.rotation[1], 1e-5);
    try testing.expectApproxEqAbs(@cos(std.math.pi / 8.0), instance.root_motion.rotation[3], 1e-5);

    // Without a root target nothing is tracked, the node's report is ignored and the pose is unchanged.
    instance.root_motion_target = null;
    const untracked = try instance.evaluate(0.5);
    try testing.expectEqual(value.pose, untracked.pose);
    try testing.expectEqual(animation.RootMotionDelta.zero, instance.root_motion);

    // Through the Animator the reported delta is accumulated into `Animator.root_motion`.
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("custom", reporting_desc.id, &.{});
    try finishRootGraph(&b, "custom");
    var asset = b.finish();
    defer asset.deinit();
    _ = try h.assign(&asset);
    try h.tick();
    try testing.expectApproxEqAbs(@as(f32, 2 * dt), h.animator().root_motion.translation[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, -dt), h.animator().root_motion.translation[2], 1e-6);
}

test "root-motion tracking never changes the poses a graph produces" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 1, 1);
    try addRootClip(&b, "run", run_uri, 1, -1.5);
    try b.addNode("selection", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode("states", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.5 } }});
    try b.addNode("mix", builtins.ADDITIVE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("walk", "out", "states", "state0");
    try b.connect("run", "out", "states", "state1");
    try b.connect("selection", "out", "states", "selection");
    try b.connect("states", "out", "mix", "base");
    try b.connect("run", "out", "mix", "additive");
    try b.connect("mix", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var tracked = try animation.GraphInstance.init(testing.allocator, &h.asset_svc, owner, try animation.compileGraph(testing.allocator, &h.registry, &asset, null));
    defer _ = tracked.deinit();
    var plain = try animation.GraphInstance.init(testing.allocator, &h.asset_svc, owner, try animation.compileGraph(testing.allocator, &h.registry, &asset, null));
    defer _ = plain.deinit();
    tracked.root_motion_target = rootId();

    var saw_motion = false;
    for (0..24) |frame| {
        if (frame == 6) {
            try tracked.setParam("selection", "value", .{ .scalar = 1 });
            try plain.setParam("selection", "value", .{ .scalar = 1 });
        }
        const a = (try tracked.evaluate(dt)).pose;
        const p = (try plain.evaluate(dt)).pose;
        try testing.expectEqual(std.mem.toBytes(p), std.mem.toBytes(a));
        try testing.expectEqual(animation.RootMotionDelta.zero, plain.root_motion);
        if (tracked.root_motion.translation[0] != 0 or tracked.root_motion.translation[2] != 0) saw_motion = true;
    }
    try testing.expect(saw_motion);
}

test "state machine crossfade fades root motion from the outgoing to the incoming input" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addRootClip(&b, "walk", walk_uri, 1, 1);
    try addRootClip(&b, "run", run_uri, 1, 1);
    try b.addNode("selection", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode("states", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("walk", "out", "states", "state0");
    try b.connect("run", "out", "states", "state1");
    try b.connect("selection", "out", "states", "selection");
    try b.connect("states", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &h.asset_svc, owner, try animation.compileGraph(testing.allocator, &h.registry, &asset, null));
    defer _ = instance.deinit();
    instance.root_motion_target = rootId();

    for (0..4) |_| {
        _ = try instance.evaluate(dt);
        try testing.expectApproxEqAbs(@as(f32, dt), instance.root_motion.translation[0], 1e-4);
    }
    try instance.setParam("selection", "value", .{ .scalar = 1 });
    // A 0.5 s crossfade over four frames: alpha 0.25, 0.5, 0.75, 1.
    for (1..5) |step| {
        _ = try instance.evaluate(dt);
        const alpha: f32 = @as(f32, @floatFromInt(step)) * 0.25;
        try testing.expectApproxEqAbs((1 - alpha) * dt, instance.root_motion.translation[0], 1e-4);
        try testing.expectApproxEqAbs(alpha * 6 * dt, instance.root_motion.translation[2], 1e-4);
    }
    _ = try instance.evaluate(dt);
    try testing.expectApproxEqAbs(@as(f32, 0), instance.root_motion.translation[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 6 * dt), instance.root_motion.translation[2], 1e-4);
}
