//! Animation graph and Animator integration tests (A08.3).
//!
//! Covers an Animator pose read by a graph (`builtin.animator_pose`), a graph result written into a
//! caller-owned copy of the Animator pose, bit-identical results across two runs, the explicit error
//! paths (Animator without a clip, unusable Animator, non-pose graph output, missing clip, invalid
//! output target or size, missing pose source), and allocation-free steady state after warm-up.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;
const Clip = animation.AnimationClip;
const BonePose = animation.BonePose;
const LocalTransform3D = scene.incremental.LocalTransform3D;

const CapturedGraphTransition = struct {
    count: usize = 0,
    payload: animation.GraphStateTransitionEventPayload = undefined,
};

fn captureGraphTransition(user_data: ?*anyopaque, event: engine.EventEnvelope) void {
    const captured: *CapturedGraphTransition = @ptrCast(@alignCast(user_data.?));
    if (event.payload.len != @sizeOf(animation.GraphStateTransitionEventPayload)) return;
    @memcpy(std.mem.asBytes(&captured.payload), event.payload);
    captured.count += 1;
}

const owner: u64 = 9001;
const dt: f32 = 0.25;
const clip_uri = "project://anim/graph_driver.bin";
const marker_clip_uri = "project://anim/markers.bin";
const missing_uri = "project://anim/missing.bin";

fn spineId() animation.TargetId {
    return animation.targetIdFromName("Spine");
}

fn headId() animation.TargetId {
    return animation.targetIdFromName("Head");
}

fn footId() animation.TargetId {
    return animation.targetIdFromName("Foot");
}

/// Animator clip: Spine moves from x = 0 to x = 2 and Head from y = 0 to y = 4 over one second.
fn makeRigClip(allocator: std.mem.Allocator) !Clip {
    var clip = try Clip.init(allocator, 1.0, "rig_idle");
    errdefer clip.deinit();
    try clip.addVec3Track(spineId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 2, 0, 0 } }, .linear);
    try clip.addVec3Track(headId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 0, 4, 0 } }, .linear);
    return clip;
}

/// Graph clip loaded through the A05 asset service: Spine moves from x = 0 to x = 8 over one second.
fn decodeGraphClip(allocator: std.mem.Allocator, _: []const u8) anyerror!Clip {
    var clip = try Clip.init(allocator, 1.0, "graph_clip");
    errdefer clip.deinit();
    try clip.addVec3Track(spineId(), .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 8, 0, 0 } }, .linear);
    return clip;
}

fn destroyGraphClip(_: std.mem.Allocator, clip: *Clip) void {
    clip.deinit();
}

fn decodeMarkerClip(allocator: std.mem.Allocator, bytes: []const u8) anyerror!Clip {
    if (std.mem.eql(u8, bytes, "empty_tiny")) {
        return try Clip.init(allocator, 1e-30, "empty_tiny");
    }
    if (std.mem.eql(u8, bytes, "one_tiny")) {
        var clip = try Clip.init(allocator, 1e-30, "one_tiny");
        errdefer clip.deinit();
        try clip.addEvent(.{ .time_s = 0, .name = "tick", .payload = "p" });
        return clip;
    }
    if (std.mem.eql(u8, bytes, "one_unit")) {
        var clip = try Clip.init(allocator, 1.0, "one_unit");
        errdefer clip.deinit();
        try clip.addEvent(.{ .time_s = 0, .name = "tick", .payload = "p" });
        return clip;
    }
    var clip = try Clip.init(allocator, 0.5, "markers");
    errdefer clip.deinit();
    if (std.mem.eql(u8, bytes, "many")) {
        for (0..20) |index| {
            const name = try std.fmt.allocPrint(allocator, "marker_{d}", .{index});
            defer allocator.free(name);
            const payload = try std.fmt.allocPrint(allocator, "payload_{d}", .{index});
            defer allocator.free(payload);
            try clip.addEvent(.{ .time_s = 0, .name = name, .payload = payload });
        }
    } else {
        try clip.addEvent(.{ .time_s = 0, .name = "start", .payload = "payload_start" });
        try clip.addEvent(.{ .time_s = 0.25, .name = "step", .payload = "payload_step" });
        try clip.addEvent(.{ .time_s = 0.5, .name = "end", .payload = "payload_end" });
    }
    return clip;
}

const CapturedMarkerEvents = struct {
    names: [8][64]u8 = @splat(@splat(0)),
    name_lens: [8]u8 = @splat(0),
    payloads: [8][128]u8 = @splat(@splat(0)),
    payload_lens: [8]u8 = @splat(0),
    count: usize = 0,
};

fn captureMarkerEvent(user_data: ?*anyopaque, event: engine.EventEnvelope) void {
    const captured: *CapturedMarkerEvents = @ptrCast(@alignCast(user_data.?));
    if (captured.count >= captured.names.len or event.name.len > 64 or event.payload.len > 128) return;
    const index = captured.count;
    @memcpy(captured.names[index][0..event.name.len], event.name);
    @memcpy(captured.payloads[index][0..event.payload.len], event.payload);
    captured.name_lens[index] = @intCast(event.name.len);
    captured.payload_lens[index] = @intCast(event.payload.len);
    captured.count += 1;
}

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn evalScalarSink(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    return null;
}

const RenamedScalarId = "test.renamed_scalar";
const renamed_scalar_params = [_]animation.node_registry.ParamDesc{
    .{ .name = "choice", .kind = .scalar, .default = .{ .scalar = 0 } },
};
const renamed_scalar_desc: animation.NodeDescriptor = .{
    .id = RenamedScalarId,
    .output = .{ .name = "out", .pin_type = .scalar },
    .params = &renamed_scalar_params,
    .evaluate = evalNamedScalar,
};

fn evalNamedScalar(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    return switch (ctx.params[0]) {
        .scalar => |value| animation.graph.PinValue{ .scalar = value },
        else => error.ValueTypeMismatch,
    };
}

const OffsetSkeletonId = "test.offset_skeleton";
const TimePoseId = "test.time_pose";
const offset_skeleton_inputs = [_]animation.node_registry.PinDesc{
    .{ .name = "in", .pin_type = .skeleton_pose },
};
const offset_skeleton_desc: animation.NodeDescriptor = .{
    .id = OffsetSkeletonId,
    .inputs = &offset_skeleton_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .evaluate = evalOffsetSkeleton,
};
const time_pose_desc: animation.NodeDescriptor = .{
    .id = TimePoseId,
    .output = .{ .name = "out", .pin_type = .pose },
    .evaluate = evalTimePose,
};

/// Root pose at x = graph time. It opts in to root motion and reports the matching delta (1 unit per second).
fn evalTimePose(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    ctx.reportRootMotion(.{ .translation = .{ ctx.delta_s, 0, 0 } });
    return animation.graph.PinValue{ .pose = .{ .translation = .{ @floatCast(ctx.time_s), 0, 0 } } };
}

fn evalOffsetSkeleton(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const source = ctx.inputs[0] orelse return error.MissingInput;
    const source_poses = switch (source) {
        .skeleton_pose => |poses| poses,
        else => return error.ValueTypeMismatch,
    };
    const output = ctx.skeleton_out orelse return error.ValueTypeMismatch;
    if (source_poses.len != output.len) return error.ValueTypeMismatch;
    @memcpy(output, source_poses);
    for (output) |*pose| pose.translation[0] += 1;
    return animation.graph.PinValue{ .skeleton_pose = output };
}

const scalar_sink_inputs = [_]animation.node_registry.PinDesc{
    .{ .name = "in", .pin_type = .scalar },
};

/// One App with a rig entity (Animator) and two bones (Spine, Head). The Animator starts on a controller
/// with one clip state; `empty_ctrl` is a controller without any state machine.
const Harness = struct {
    app: engine.App,
    rig: engine.EntityHandle = undefined,
    spine: engine.EntityHandle = undefined,
    head: engine.EntityHandle = undefined,
    clip_ctrl: u64 = 0,
    empty_ctrl: u64 = 0,

    /// Initializes in place. `self` must not move afterwards. Allocates through `allocator`.
    fn init(self: *Harness, allocator: std.mem.Allocator) !void {
        self.app = engine.App.init(allocator, .{});
        errdefer self.app.deinit();
        try self.app.registerModule(animation.module());
        try self.app.initialize();

        const svc = self.service();
        const clip_id = try svc.registerClip(try makeRigClip(allocator));
        const states = [_]animation.AnimationState{
            .{ .id = 1, .name = "idle", .kind = .{ .clip = clip_id } },
        };
        const sms = [_]animation.AnimationStateMachine{
            .{ .states = &states, .transitions = &.{}, .initial_state_id = 1 },
        };
        self.clip_ctrl = try svc.registerController(.{ .name = "rig_idle", .state_machines = &sms });
        self.empty_ctrl = try svc.registerController(.{ .name = "rig_empty" });

        self.rig = try self.app.world.spawn();
        try self.app.world.set(self.rig, animation.Animator, .{ .controller_id = self.clip_ctrl });
        self.spine = try self.spawnBone(spineId());
        self.head = try self.spawnBone(headId());
    }

    fn deinit(self: *Harness) void {
        self.app.deinit();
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

    fn tick(self: *Harness) !void {
        try self.app.tick(dt);
    }

    fn tickFrames(self: *Harness, frames: usize) !void {
        for (0..frames) |_| try self.tick();
    }

    fn source(self: *Harness) !*const animation.PoseBuffer {
        return animation.animatorPoseSource(self.service(), &self.app.world, self.rig);
    }
};

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

/// Builds `result = blend(animator_pose(target), constant_pose(constant), 0.5)`.
fn buildBlendOverAnimator(b: *animation.GraphBuilder, target: animation.TargetId, constant: BonePose) !void {
    try b.addNode("src", builtins.ANIMATOR_POSE_ID, &.{.{ .name = "target", .value = .{ .target = target } }});
    try b.addNode("cst", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = constant } }});
    try b.addNode("blend", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("src", "out", "blend", "a");
    try b.connect("cst", "out", "blend", "b");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Builds `result = animator_pose(target)`.
fn buildSourceOnly(b: *animation.GraphBuilder, target: animation.TargetId) !void {
    try b.addNode("src", builtins.ANIMATOR_POSE_ID, &.{.{ .name = "target", .value = .{ .target = target } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("src", "out", "result", "in");
    try b.setOutput("result");
}

fn expectSameBits(expected: BonePose, actual: BonePose) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

test "animator pose source node returns the Animator bone bit-for-bit" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(3);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSourceOnly(&b, spineId());
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    const value = try instance.evaluateWithPose(1.0 / 60.0, source);
    const bone = source.findBoneByTargetId(spineId()).?;
    try expectSameBits(source.getPose(bone), value.pose);
    // The Animator has advanced, so the bone is no longer at its rest pose.
    try testing.expect(value.pose.translation[0] > 0.0);
}

test "graph output drives the Animator pose and leaves the other bones alone" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(2);

    var registry = try builtinRegistry();
    defer registry.deinit();
    const constant: BonePose = .{ .translation = .{ 10, 0, 0 } };
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendOverAnimator(&b, spineId(), constant);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    const spine_idx = source.findBoneByTargetId(spineId()).?;
    const head_idx = source.findBoneByTargetId(headId()).?;
    const before_spine = source.getPose(spine_idx);
    const before_head = source.getPose(head_idx);

    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    try animation.evaluateGraphForAnimator(&instance, source, spineId(), &out, dt);

    // The overlaid bone is the blend of the Animator value and the constant, computed by the same function.
    try expectSameBits(animation.blendPose(before_spine, constant, 0.5), out.getPose(spine_idx));
    try testing.expect(out.written[spine_idx]);
    // The other bone keeps the Animator value bit-for-bit.
    try expectSameBits(before_head, out.getPose(head_idx));
    // The Animator's own pose is not modified by the overlay.
    try expectSameBits(before_spine, source.getPose(spine_idx));
}

test "skeleton graph result replaces the existing Animator runtime pose" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tick();

    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(offset_skeleton_desc);

    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("animator", builtins.ANIMATOR_SKELETON_ID, &.{});
    try builder.addNode("offset", OffsetSkeletonId, &.{});
    try builder.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try builder.connect("animator", "out", "offset", "in");
    try builder.connect("offset", "out", "result", "in");
    try builder.setOutput("result");
    var graph_asset = builder.finish();
    defer graph_asset.deinit();

    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &graph_asset, null),
    );
    defer _ = instance.deinit();

    const before = try h.source();
    const before_spine_x = before.getPose(before.findBoneByTargetId(spineId()).?).translation[0];
    const root_motion_before = h.animator().root_motion;
    try animation.evaluateGraphIntoAnimator(&instance, h.service(), &h.app.world, h.rig, dt);

    const after = h.service().getAnimatorPose(h.rig).?;
    const spine_pose = after.getPose(after.findBoneByTargetId(spineId()).?);
    const head_pose = after.getPose(after.findBoneByTargetId(headId()).?);
    try testing.expectApproxEqAbs(before_spine_x + 1, spine_pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1), head_pose.translation[0], 1e-5);
    try testing.expectEqual(root_motion_before, h.animator().root_motion);
    try testing.expectEqual(@as(f64, dt), instance.time_s);
}

test "two bone IK rejects disconnected skeleton targets and accepts a direct chain" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    const foot = try h.spawnBone(footId());
    try h.app.world.set(h.head, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try h.app.world.set(foot, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try h.tick();

    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var registry = try builtinRegistry();
    defer registry.deinit();
    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try builder.addNode("target", builtins.CONSTANT_POSE_ID, &.{.{
        .name = "value",
        .value = .{ .pose = .{ .translation = .{ 1, 1, 0 } } },
    }});
    try builder.addNode("pole", builtins.CONSTANT_POSE_ID, &.{.{
        .name = "value",
        .value = .{ .pose = .{ .translation = .{ 0, 0, 1 } } },
    }});
    try builder.addNode("ik", builtins.TWO_BONE_IK_ID, &.{
        .{ .name = "root", .value = .{ .target = spineId() } },
        .{ .name = "mid", .value = .{ .target = headId() } },
        .{ .name = "end", .value = .{ .target = footId() } },
        .{ .name = "default_weight", .value = .{ .scalar = 1 } },
    });
    try builder.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try builder.connect("base", "out", "ik", "base");
    try builder.connect("target", "out", "ik", "target");
    try builder.connect("pole", "out", "ik", "pole");
    try builder.connect("ik", "out", "result", "in");
    try builder.setOutput("result");
    var asset = builder.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    defer _ = instance.deinit();

    const source = try h.source();
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    try testing.expectError(error.InvalidPoseHierarchy, animation.evaluateGraphSkeletonForAnimator(&instance, source, &out, dt));

    try scene.graph.registerHierarchy(&h.app.world);
    try scene.graph.restoreParent(&h.app.world, h.head, h.spine);
    try scene.graph.restoreParent(&h.app.world, foot, h.head);
    try h.tick();
    const linked_source = try h.source();
    const mid_index = linked_source.findBoneByTargetId(headId()).?;
    const end_index = linked_source.findBoneByTargetId(footId()).?;
    try testing.expect(linked_source.hasParentInfo(mid_index));
    try testing.expectEqual(linked_source.findBoneByTargetId(spineId()), linked_source.parentIndex(mid_index));
    try testing.expectEqual(linked_source.findBoneByTargetId(headId()), linked_source.parentIndex(end_index));
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    try testing.expect(out.hasParentInfo(mid_index));
    try testing.expectEqual(linked_source.parentIndex(mid_index), out.parentIndex(mid_index));

    // The modifier is a weighted layer over the source skeleton: weight zero is a bit-exact
    // pass-through, while full weight changes the selected joints and leaves the chain end intact.
    try instance.setParam("ik", "default_weight", .{ .scalar = 0 });
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    for (0..linked_source.bone_count) |bone| {
        try testing.expectEqual(linked_source.getPose(bone), out.getPose(bone));
    }

    try instance.setParam("ik", "default_weight", .{ .scalar = 1 });
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    const root_index = linked_source.findBoneByTargetId(spineId()).?;
    const root_before = linked_source.getPose(root_index);
    const root_after = out.getPose(root_index);
    const mid_before = linked_source.getPose(mid_index);
    const mid_after = out.getPose(mid_index);
    try testing.expect(!std.mem.eql(f32, root_before.rotation[0..], root_after.rotation[0..]));
    try testing.expect(!std.mem.eql(f32, mid_before.rotation[0..], mid_after.rotation[0..]));
    try testing.expectEqual(linked_source.getPose(end_index), out.getPose(end_index));

    // Finite weights outside the blend range clamp to its endpoints. Partial
    // blending preserves bone translations/scales and produces unit quaternions.
    const full_root = out.getPose(root_index);
    const full_mid = out.getPose(mid_index);
    try instance.setParam("ik", "default_weight", .{ .scalar = 2 });
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    try testing.expectEqual(full_root, out.getPose(root_index));
    try testing.expectEqual(full_mid, out.getPose(mid_index));
    try instance.setParam("ik", "default_weight", .{ .scalar = -1 });
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    for (0..linked_source.bone_count) |bone| {
        try testing.expectEqual(linked_source.getPose(bone), out.getPose(bone));
    }
    try instance.setParam("ik", "default_weight", .{ .scalar = 0.5 });
    try animation.evaluateGraphSkeletonForAnimator(&instance, linked_source, &out, dt);
    for ([_]usize{ root_index, mid_index }) |bone| {
        const before = linked_source.getPose(bone);
        const after = out.getPose(bone);
        try testing.expectEqual(before.translation, after.translation);
        try testing.expectEqual(before.scale, after.scale);
        var norm_squared: f32 = 0;
        for (after.rotation) |component| norm_squared += component * component;
        try testing.expectApproxEqAbs(@as(f32, 1), norm_squared, 1e-5);
        try testing.expect(!std.mem.eql(f32, before.rotation[0..], after.rotation[0..]));
    }
    try testing.expectEqual(linked_source.getPose(end_index), out.getPose(end_index));
}

test "graph clip sample overlays one bone of the Animator pose at graph time" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    _ = try asset_svc.loadTypedFromBytes(Clip, clip_uri, "clip-bytes", decodeGraphClip, destroyGraphClip);

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(clip_uri) } },
        .{ .name = "target", .value = .{ .target = spineId() } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("clip", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    // Two evaluations of 0.25 s give graph time 0.5 s, so the graph clip (0 to 8 over 1 s) is at x = 4.
    try animation.evaluateGraphForAnimator(&instance, source, spineId(), &out, dt);
    try animation.evaluateGraphForAnimator(&instance, source, spineId(), &out, dt);
    try testing.expectApproxEqAbs(@as(f32, 4.0), out.getPose(source.findBoneByTargetId(spineId()).?).translation[0], 1e-4);
}

test "two runs of the same Animator and graph give bit-identical poses every frame" {
    var a: Harness = undefined;
    try a.init(testing.allocator);
    defer a.deinit();
    var b: Harness = undefined;
    try b.init(testing.allocator);
    defer b.deinit();

    var registry = try builtinRegistry();
    defer registry.deinit();
    const constant: BonePose = .{ .translation = .{ 10, 0, 0 }, .rotation = .{ 0, 0.7071068, 0, 0.7071068 } };
    var graph_a = animation.GraphBuilder.init(testing.allocator);
    defer graph_a.deinit();
    try buildBlendOverAnimator(&graph_a, spineId(), constant);
    var asset_a = graph_a.finish();
    defer asset_a.deinit();
    var graph_b = animation.GraphBuilder.init(testing.allocator);
    defer graph_b.deinit();
    try buildBlendOverAnimator(&graph_b, spineId(), constant);
    var asset_b = graph_b.finish();
    defer asset_b.deinit();
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();

    var instance_a = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_a, null));
    defer _ = instance_a.deinit();
    var instance_b = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_b, null));
    defer _ = instance_b.deinit();

    try a.tick();
    try b.tick();
    var out_a = try animation.initGraphOutputPose(testing.allocator, try a.source());
    defer out_a.deinit();
    var out_b = try animation.initGraphOutputPose(testing.allocator, try b.source());
    defer out_b.deinit();

    const spine_idx = out_a.findBoneByTargetId(spineId()).?;
    var first_x: f32 = 0;
    var last_x: f32 = 0;
    for (0..8) |frame| {
        if (frame > 0) {
            try a.tick();
            try b.tick();
        }
        try animation.evaluateGraphForAnimator(&instance_a, try a.source(), spineId(), &out_a, dt);
        try animation.evaluateGraphForAnimator(&instance_b, try b.source(), spineId(), &out_b, dt);

        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(out_a.poses), std.mem.sliceAsBytes(out_b.poses));
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(out_a.rest_poses), std.mem.sliceAsBytes(out_b.rest_poses));
        try testing.expectEqualSlices(bool, out_a.written, out_b.written);
        if (frame == 0) first_x = out_a.getPose(spine_idx).translation[0];
        last_x = out_a.getPose(spine_idx).translation[0];
    }
    // The compared poses really change over the run, so equality is not trivial.
    try testing.expect(first_x != last_x);
}

test "an Animator without a clip reports AnimatorWithoutClip and stays usable" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    h.animator().controller_id = h.empty_ctrl;
    try h.tick();
    try testing.expectError(error.AnimatorWithoutClip, h.source());
    try testing.expectEqual(@as(usize, 0), h.animator().layer_count);

    // The Animator still advances and keeps a pose; it is only unusable as a graph source.
    try h.tick();
    try testing.expect(h.service().getAnimatorPose(h.rig) != null);

    // Giving it a clip again makes it usable as a graph source.
    h.animator().controller_id = h.clip_ctrl;
    try h.tick();
    _ = try h.source();
}

test "animator pose source reports each unusable Animator state explicitly" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    // Before the first advance there is no pose yet.
    try testing.expectError(error.AnimatorNotEvaluated, h.source());

    // An entity without an Animator component.
    const bare = try h.app.world.spawn();
    try testing.expectError(error.NoAnimator, animation.animatorPoseSource(h.service(), &h.app.world, bare));

    // A controller id that is not registered.
    h.animator().controller_id = 0;
    try h.tick();
    try testing.expectError(error.AnimatorWithoutController, h.source());

    // A disabled Animator is not updated, so its pose must not feed a graph.
    h.animator().controller_id = h.clip_ctrl;
    h.animator().enabled = false;
    try h.tick();
    try testing.expectError(error.AnimatorDisabled, h.source());

    h.animator().enabled = true;
    try h.tick();
    _ = try h.source();
}

test "a graph output that is not a pose is rejected before evaluation and leaves the Animator usable" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(.{
        .id = "test.scalar_sink",
        .inputs = &scalar_sink_inputs,
        .evaluate = evalScalarSink,
    });
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("value", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0.5 } }});
    try b.addNode("sink", "test.scalar_sink", &.{});
    try b.connect("value", "out", "sink", "in");
    try b.setOutput("sink");
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();
    try testing.expectEqual(animation.graph.PinType.scalar, instance.plan.output_type);

    const source = try h.source();
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    try testing.expectError(error.OutputTypeMismatch, animation.evaluateGraphForAnimator(&instance, source, spineId(), &out, dt));
    try testing.expectEqual(@as(f64, 0), instance.time_s);
    try testing.expectError(error.OutputTypeMismatch, animation.writeGraphBonePose(&out, spineId(), .{ .scalar = 1 }));

    try h.tick();
    _ = try h.source();
}

test "a graph that references a missing clip fails with UnknownAsset and the Animator keeps running" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(missing_uri) } },
        .{ .name = "target", .value = .{ .target = spineId() } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("clip", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    // On error the instance frees the plan itself, so `plan` must not be deinitialized here.
    try testing.expectError(error.UnknownAsset, animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan));

    try h.tick();
    _ = try h.source();
}

test "invalid output target or output size is rejected before the graph is evaluated" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("cst", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{} } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("cst", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    const missing = animation.targetIdFromName("Missing");
    try testing.expectError(error.UnknownPoseTarget, animation.evaluateGraphForAnimator(&instance, source, missing, &out, dt));
    try testing.expectEqual(@as(f64, 0), instance.time_s);
    try testing.expectError(error.UnknownPoseTarget, animation.writeGraphBonePose(&out, missing, .{ .pose = .{} }));

    var small = try animation.PoseBuffer.init(testing.allocator, 1);
    defer small.deinit();
    try testing.expectError(error.PoseSizeMismatch, animation.evaluateGraphForAnimator(&instance, source, spineId(), &small, dt));
    try testing.expectEqual(@as(f64, 0), instance.time_s);
}

test "animator pose node reports MissingPoseSource without a pose and UnknownPoseTarget for an absent bone" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();

    var b_present = animation.GraphBuilder.init(testing.allocator);
    defer b_present.deinit();
    try buildSourceOnly(&b_present, spineId());
    var asset_present = b_present.finish();
    defer asset_present.deinit();
    var present = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_present, null));
    defer _ = present.deinit();
    try testing.expectError(error.MissingPoseSource, present.evaluate(dt));

    var b_absent = animation.GraphBuilder.init(testing.allocator);
    defer b_absent.deinit();
    try buildSourceOnly(&b_absent, animation.targetIdFromName("Missing"));
    var asset_absent = b_absent.finish();
    defer asset_absent.deinit();
    var absent = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_absent, null));
    defer _ = absent.deinit();
    // The node fails during evaluation, after the checks; the failed call must still leave graph time unchanged.
    try testing.expectError(error.UnknownPoseTarget, absent.evaluateWithPose(dt, try h.source()));
    try testing.expectEqual(@as(f64, 0), absent.time_s);
}

test "steady state: graph evaluation and output copy do not allocate after warm-up" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();

    var h: Harness = undefined;
    try h.init(alloc);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try builtinRegistry();
    defer registry.deinit();
    const constant: BonePose = .{ .translation = .{ 10, 0, 0 } };
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendOverAnimator(&b, spineId(), constant);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(alloc, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    var out = try animation.initGraphOutputPose(alloc, try h.source());
    defer out.deinit();
    // Warm-up: the first evaluation may size storage; everything after must reuse it.
    try animation.evaluateGraphForAnimator(&instance, try h.source(), spineId(), &out, dt);
    const allocations_after_warmup = failing.alloc_index;

    for (0..500) |_| {
        try h.tick();
        try animation.evaluateGraphForAnimator(&instance, try h.source(), spineId(), &out, dt);
    }
    try testing.expectEqual(allocations_after_warmup, failing.alloc_index);
}

/// Test skeleton node `test.skeleton_offset`: moves every bone along x by `10 * (bone index + 1)`, so each
/// bone gets a distinct result. It uses the same custom-node contract as any third-party node.
const SKELETON_OFFSET_ID = "test.skeleton_offset";

fn evalSkeletonOffset(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    const in = ctx.inputs[0] orelse return error.MissingInput;
    const poses = switch (in) {
        .skeleton_pose => |p| p,
        else => return error.ValueTypeMismatch,
    };
    const out = ctx.skeleton_out orelse return error.MissingPoseSource;
    for (poses, out, 0..) |pose, *dst, bone| {
        dst.* = pose;
        dst.translation[0] += @as(f32, @floatFromInt(bone + 1)) * 10.0;
    }
    return animation.graph.PinValue{ .skeleton_pose = out };
}

const skeleton_offset_inputs = [_]animation.node_registry.PinDesc{
    .{ .name = "in", .pin_type = .skeleton_pose },
};
const skeleton_offset_desc: animation.node_registry.NodeDescriptor = .{
    .id = SKELETON_OFFSET_ID,
    .inputs = &skeleton_offset_inputs,
    .output = .{ .name = "out", .pin_type = .skeleton_pose },
    .evaluate = evalSkeletonOffset,
};

/// Builtins plus the custom skeleton node above.
fn skeletonRegistry() !animation.NodeRegistry {
    var registry = try builtinRegistry();
    errdefer registry.deinit();
    _ = try registry.register(skeleton_offset_desc);
    return registry;
}

fn rootMotionRegistry() !animation.NodeRegistry {
    var registry = try builtinRegistry();
    errdefer registry.deinit();
    _ = try registry.register(time_pose_desc);
    return registry;
}

fn makeHotReloadGraph(allocator: std.mem.Allocator, crossfade_name: []const u8) !animation.AnimationGraphAsset {
    var b = animation.GraphBuilder.init(allocator);
    defer b.deinit();
    try b.addNode("pose_idle", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{ .translation = .{ 0, 0, 0 } } } }});
    try b.addNode("pose_run", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{ .translation = .{ 8, 0, 0 } } } }});
    try b.addNode("selection", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode(crossfade_name, builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.4 } }});
    try b.addNode("output", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_idle", "out", crossfade_name, "state0");
    try b.connect("pose_run", "out", crossfade_name, "state1");
    try b.connect("selection", "out", crossfade_name, "selection");
    try b.connect(crossfade_name, "out", "output", "in");
    try b.setOutput("output");
    return b.finish();
}

fn makeRenamedHotReloadGraph(allocator: std.mem.Allocator) !animation.AnimationGraphAsset {
    var b = animation.GraphBuilder.init(allocator);
    defer b.deinit();
    try b.addNode("pose_idle", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{ .translation = .{ 0, 0, 0 } } } }});
    try b.addNode("pose_run", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{ .translation = .{ 8, 0, 0 } } } }});
    try b.addNode("chooser", RenamedScalarId, &.{.{ .name = "choice", .value = .{ .scalar = 0 } }});
    try b.addNode("renamed_crossfade", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.4 } }});
    try b.addNode("output", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_idle", "out", "renamed_crossfade", "state0");
    try b.connect("pose_run", "out", "renamed_crossfade", "state1");
    try b.connect("chooser", "out", "renamed_crossfade", "selection");
    try b.connect("renamed_crossfade", "out", "output", "in");
    try b.setOutput("output");
    return b.finish();
}

/// Builds `result = skeleton_output(skeleton_offset(animator_skeleton()))`.
fn buildSkeletonOverAnimator(b: *animation.GraphBuilder) !void {
    try b.addNode("src", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("shift", SKELETON_OFFSET_ID, &.{});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("src", "out", "shift", "in");
    try b.connect("shift", "out", "result", "in");
    try b.setOutput("result");
}

/// The value `buildSkeletonOverAnimator` must produce for `bone`: the Animator bone moved along x by the same amount.
fn shiftedBone(source: *const animation.PoseBuffer, bone: usize) BonePose {
    var pose = source.getPose(bone);
    pose.translation[0] += @as(f32, @floatFromInt(bone + 1)) * 10.0;
    return pose;
}

test "skeleton pose output drives the Animator whole pose and every bone matches the graph result" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(2);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    const bones = source.bone_count;
    try testing.expectEqual(@as(usize, 2), bones);
    const before = [_]BonePose{ source.getPose(0), source.getPose(1) };
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();

    try animation.evaluateGraphSkeletonForAnimator(&instance, source, &out, dt);
    for (0..bones) |bone| {
        try testing.expect(out.written[bone]);
        try expectSameBits(shiftedBone(source, bone), out.getPose(bone));
        // The shift is visible on every bone, so the match is not a pass-through of the Animator pose.
        try testing.expect(out.getPose(bone).translation[0] != before[bone].translation[0]);
    }
    // The Animator's own pose is not modified by the overlay.
    for (before, 0..) |pose, bone| try expectSameBits(pose, source.getPose(bone));
}

test "Animator graph_handle evaluates once in the runtime advance and owns one entity instance" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(2);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    var asset = b.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    var spare_instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner + 1,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    defer _ = spare_instance.deinit();
    const bare = try h.app.world.spawn();
    try testing.expectError(error.NoAnimator, h.service().assignGraphInstance(&h.app.world, bare, &spare_instance));
    try testing.expectEqual(@as(f64, 0), spare_instance.time_s);

    const handle = try h.service().assignGraphInstance(&h.app.world, h.rig, &instance);
    try testing.expectEqual(handle, h.animator().graph_handle.?);
    try testing.expectError(error.AnimatorAlreadyHasGraph, h.service().assignGraphInstance(&h.app.world, h.rig, &spare_instance));

    try h.tick();
    try testing.expectEqual(@as(f64, dt), h.service().graphTime(handle).?);
    const pose = h.service().getAnimatorPose(h.rig).?;
    try testing.expectEqual(@as(usize, 2), pose.bone_count);
    // At t=0.75 the controller puts Spine at x=1.5; the graph adds ten to each bone slot.
    try testing.expectApproxEqAbs(@as(f32, 11.5), pose.getPose(0).translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 20.0), pose.getPose(1).translation[0], 0.0001);

    const second_owner = try h.app.world.spawn();
    try h.app.world.set(second_owner, animation.Animator, .{ .controller_id = h.clip_ctrl, .graph_handle = handle });
    try h.tick();
    try testing.expectEqual(@as(?animation.GraphFailure, .{ .handle = handle, .err = error.GraphHandleAlreadyBound }), h.service().graphFailure(second_owner));
    // The first Animator still receives its one evaluation; the rejected second owner cannot advance the shared graph.
    try testing.expectEqual(@as(f64, 2 * dt), h.service().graphTime(handle).?);
}

test "Animator graph clip markers emit in deterministic order across loop boundaries without duplicates" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    _ = try asset_svc.loadTypedFromBytes(Clip, marker_clip_uri, "timeline", decodeMarkerClip, destroyGraphClip);
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    try b.addNode("markers", builtins.CLIP_EVENTS_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(marker_clip_uri) } },
        .{ .name = "loop", .value = .{ .scalar = 1 } },
    });
    var asset = b.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    const handle = try h.service().assignGraphInstance(&h.app.world, h.rig, &instance);
    var captured: CapturedMarkerEvents = .{};
    _ = try h.app.events.subscribe(owner, "*", captureMarkerEvent, &captured);

    try h.tick();
    try h.tick();
    try h.tick();
    const expected_names = [_][]const u8{ "start", "step", "end", "start", "step" };
    const expected_payloads = [_][]const u8{ "payload_start", "payload_step", "payload_end", "payload_start", "payload_step" };
    try testing.expectEqual(expected_names.len, captured.count);
    for (expected_names, expected_payloads, 0..) |name, payload, index| {
        try testing.expectEqualStrings(name, captured.names[index][0..captured.name_lens[index]]);
        try testing.expectEqualStrings(payload, captured.payloads[index][0..captured.payload_lens[index]]);
    }
    try testing.expectEqual(@as(f64, 3 * dt), h.service().graphTime(handle).?);
}

test "graph marker queue owns bounded names and payloads and drops newest on overflow" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const marker_asset = try asset_svc.loadTypedFromBytes(Clip, marker_clip_uri, "many", decodeMarkerClip, destroyGraphClip);
    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("pose", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{} } }});
    try b.addNode("markers", builtins.CLIP_EVENTS_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(marker_clip_uri) } },
        .{ .name = "loop", .value = .{ .scalar = 0 } },
    });
    try b.addNode("output", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "output", "in");
    try b.setOutput("output");
    var asset = b.finish();
    defer asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &asset, null),
    );
    var instance_live = true;
    defer if (instance_live) {
        _ = instance.deinit();
    };

    _ = try instance.evaluate(0);
    try testing.expectEqual(@as(u64, 4), instance.dropped_events);
    var copied_events: [16]animation.GraphInstance.ClipMarkerEvent = undefined;
    for (0..16) |index| {
        const event = instance.popEvent().?;
        const marker = switch (event) {
            .clip_marker => |payload| payload,
            else => return error.TestUnexpectedResult,
        };
        copied_events[index] = marker;
    }
    try testing.expect(instance.popEvent() == null);
    _ = instance.deinit();
    instance_live = false;
    try testing.expect(try asset_svc.unload(marker_asset.raw));

    // The popped records are inline copies and remain readable after their instance and clip are gone.
    for (copied_events, 0..) |marker, index| {
        const expected_name = try std.fmt.allocPrint(testing.allocator, "marker_{d}", .{index});
        defer testing.allocator.free(expected_name);
        const expected_payload = try std.fmt.allocPrint(testing.allocator, "payload_{d}", .{index});
        defer testing.allocator.free(expected_payload);
        try testing.expectEqualStrings(expected_name, marker.name[0..marker.name_len]);
        try testing.expectEqualStrings(expected_payload, marker.payload[0..marker.payload_len]);
    }
}

test "Animator graph state adapter follows deterministic controller conditions and crossfades per instance" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();

    const clip_id = try h.service().registerClip(try makeRigClip(testing.allocator));
    const parameters = [_]animation.parameters.ParameterDef{
        .{ .id = 77, .name = "go", .default_value = .{ .bool_ = false } },
    };
    const states = [_]animation.AnimationState{
        .{ .id = 10, .name = "idle", .kind = .{ .clip = clip_id } },
        .{ .id = 20, .name = "run", .kind = .{ .clip = clip_id } },
    };
    const conditions = [_]animation.TransitionCondition{
        .{ .param_id = 77, .op = .is_true },
    };
    const transitions = [_]animation.StateTransition{
        .{ .from_state = 10, .to_state = 20, .duration_s = 0.4, .priority = 1, .conditions = &conditions },
        .{ .from_state = 10, .to_state = 20, .duration_s = 0.8, .mode = .frozen_pose, .conditions = &conditions },
    };
    const state_machines = [_]animation.AnimationStateMachine{
        .{ .states = &states, .transitions = &transitions, .initial_state_id = 10 },
    };
    const controller = try h.service().registerController(.{
        .name = "conditioned_graph_controller",
        .parameters = &parameters,
        .state_machines = &state_machines,
    });
    h.animator().controller_id = controller;
    var captured_transition: CapturedGraphTransition = .{};
    _ = try h.app.events.subscribe(owner, "animation.graph_state_transition", captureGraphTransition, &captured_transition);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    const start_pose = BonePose{ .translation = .{ 0, 0, 0 } };
    const run_pose = BonePose{ .translation = .{ 8, 0, 0 } };
    try b.addNode("idle", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = start_pose } }});
    try b.addNode("run", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = run_pose } }});
    try b.addNode("selected", builtins.ANIMATOR_STATE_ID, &.{
        .{ .name = "layer", .value = .{ .scalar = 0 } },
        .{ .name = "state_index", .value = .{ .scalar = 0 } },
    });
    try b.addNode("crossfade", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.4 } }});
    try b.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("replace", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = spineId() } }});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("idle", "out", "crossfade", "state0");
    try b.connect("run", "out", "crossfade", "state1");
    try b.connect("selected", "out", "crossfade", "selection");
    try b.connect("base", "out", "replace", "base");
    try b.connect("crossfade", "out", "replace", "pose");
    try b.connect("replace", "out", "result", "in");
    try b.setOutput("result");
    var graph_asset = b.finish();
    defer graph_asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &graph_asset, null),
    );
    const handle = try h.service().registerGraphInstance(&instance);
    h.animator().graph_handle = handle;

    try h.tick();
    try testing.expectApproxEqAbs(@as(f32, 0), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 0.0001);
    try testing.expect(h.animator().params.setBool(77, true));

    try h.tick();
    try testing.expectEqual(@as(u32, 20), h.animator().layers[0].state_machine.current_state);
    try testing.expectEqual(@as(usize, 1), captured_transition.count);
    try testing.expectEqual(@as(u32, 10), captured_transition.payload.from_state);
    try testing.expectEqual(@as(u32, 20), captured_transition.payload.to_state);
    try testing.expectEqual(@as(u8, 0), captured_transition.payload.layer);
    try testing.expect(captured_transition.payload.has_transition);
    try testing.expectEqual(@as(u32, 0), captured_transition.payload.transition_index);
    try testing.expectApproxEqAbs(@as(f32, 0.4), captured_transition.payload.transition_duration_s, 0.0001);
    try testing.expectEqual(animation.TransitionMode.crossfade, captured_transition.payload.transition_mode);
    try testing.expectApproxEqAbs(@as(f32, 5), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0), h.service().getAnimatorPose(h.rig).?.getPose(1).translation[0], 0.0001);

    try h.tick();
    try testing.expectApproxEqAbs(@as(f32, 8), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 0.0001);
    try testing.expectEqual(@as(f64, 3 * dt), h.service().graphTime(handle).?);
}

test "graph root motion composes once with controller motion and clears visual root displacement" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    h.animator().root_bone_target = spineId();

    var registry = try rootMotionRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("clock", TimePoseId, &.{});
    try b.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("root", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = spineId() } }});
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("base", "out", "root", "base");
    try b.connect("clock", "out", "root", "pose");
    try b.connect("root", "out", "result", "in");
    try b.setOutput("result");
    var graph_asset = b.finish();
    defer graph_asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &graph_asset, null),
    );
    const handle = try h.service().registerGraphInstance(&instance);
    h.animator().graph_handle = handle;

    try h.tick();
    // The controller extractor has no previous frame yet; the graph node reports its first +0.25.
    try testing.expectApproxEqAbs(@as(f32, 0.25), h.animator().root_motion.translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 0.0001);

    try h.tick();
    // Controller motion is +0.5 on the second frame; the graph node reports another +0.25.
    try testing.expectApproxEqAbs(@as(f32, 0.75), h.animator().root_motion.translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0), h.service().getAnimatorPose(h.rig).?.getPose(0).translation[0], 0.0001);
    try testing.expectEqual(@as(f64, 2 * dt), h.service().graphTime(handle).?);
}

test "graph skeleton layer nodes consume runtime masks and default to full body" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    var mask = animation.AnimationMask{};
    mask.add(spineId());
    h.animator().layers[0].mask = mask;

    var registry = try builtinRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    const spine_pose = BonePose{ .translation = .{ 10, 0, 0 } };
    const head_pose = BonePose{ .translation = .{ 20, 0, 0 } };
    try b.addNode("base", builtins.ANIMATOR_SKELETON_ID, &.{});
    try b.addNode("spine_value", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = spine_pose } }});
    try b.addNode("spine_layer", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = spineId() } }});
    try b.addNode("head_value", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = head_pose } }});
    try b.addNode("layer", builtins.SKELETON_SET_BONE_ID, &.{.{ .name = "target", .value = .{ .target = headId() } }});
    try b.addNode("masked", builtins.SKELETON_LAYER_OVERRIDE_ID, &.{
        .{ .name = "default_weight", .value = .{ .scalar = 1 } },
        .{ .name = "layer_index", .value = .{ .scalar = 0 } },
    });
    try b.addNode("masked_add", builtins.SKELETON_LAYER_ADDITIVE_ID, &.{
        .{ .name = "default_weight", .value = .{ .scalar = 1 } },
        .{ .name = "layer_index", .value = .{ .scalar = 0 } },
    });
    try b.addNode("result", builtins.SKELETON_OUTPUT_ID, &.{});
    try b.connect("base", "out", "spine_layer", "base");
    try b.connect("spine_value", "out", "spine_layer", "pose");
    try b.connect("spine_layer", "out", "layer", "base");
    try b.connect("head_value", "out", "layer", "pose");
    try b.connect("base", "out", "masked", "base");
    try b.connect("layer", "out", "masked", "layer");
    try b.connect("base", "out", "masked_add", "base");
    try b.connect("masked", "out", "masked_add", "layer");
    try b.connect("base", "out", "masked_add", "reference");
    try b.connect("masked_add", "out", "result", "in");
    try b.setOutput("result");
    var graph_asset = b.finish();
    defer graph_asset.deinit();
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &graph_asset, null),
    );
    const handle = try h.service().registerGraphInstance(&instance);
    h.animator().graph_handle = handle;

    try h.tick();
    const pose = h.service().getAnimatorPose(h.rig).?;
    try testing.expectApproxEqAbs(@as(f32, 10), pose.getPose(0).translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0), pose.getPose(1).translation[0], 0.0001);

    h.animator().layers[0].mask = null;
    try h.tick();
    try testing.expectApproxEqAbs(@as(f32, 10), pose.getPose(0).translation[0], 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 20), pose.getPose(1).translation[0], 0.0001);
}

test "graph hot reload migrates compatible node state and runtime params with bounded fallback" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var registry = try builtinRegistry();
    defer registry.deinit();

    var old_asset = try makeHotReloadGraph(testing.allocator, "crossfade");
    defer old_asset.deinit();
    var old = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &old_asset, null),
    );
    defer _ = old.deinit();
    const initial = try old.evaluate(0);
    try testing.expectApproxEqAbs(@as(f32, 0), initial.pose.translation[0], 0.0001);
    try old.setParam("selection", "value", .{ .scalar = 1 });
    const first_blend = try old.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 2), first_blend.pose.translation[0], 0.0001);

    var compatible_asset = try makeHotReloadGraph(testing.allocator, "crossfade");
    defer compatible_asset.deinit();
    var compatible = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &compatible_asset, null),
    );
    defer _ = compatible.deinit();
    compatible.migrateCompatibleFrom(&old);
    try testing.expectApproxEqAbs(@as(f64, 0.1), compatible.time_s, 0.000001);
    const continued_blend = try compatible.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 4), continued_blend.pose.translation[0], 0.0001);

    var incompatible_asset = try makeHotReloadGraph(testing.allocator, "renamed_crossfade");
    defer incompatible_asset.deinit();
    var incompatible = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &incompatible_asset, null),
    );
    defer _ = incompatible.deinit();
    incompatible.migrateCompatibleFrom(&old);
    try testing.expectEqual(@as(f64, 0), incompatible.time_s);
    const fresh_state = try incompatible.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 8), fresh_state.pose.translation[0], 0.0001);
}

test "edited graph migration copies only explicitly mapped runtime overrides" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(renamed_scalar_desc);

    var old_asset = try makeHotReloadGraph(testing.allocator, "crossfade");
    defer old_asset.deinit();
    var old = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &old_asset, null));
    defer _ = old.deinit();
    _ = try old.evaluate(0);
    try old.setParam("selection", "value", .{ .scalar = 1 });
    _ = try old.evaluate(0.1);

    var edited_asset = try makeRenamedHotReloadGraph(testing.allocator);
    defer edited_asset.deinit();
    var edited = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &edited_asset, null));
    defer _ = edited.deinit();
    const migration = [_]animation.GraphInstance.ParamMigration{.{
        .from_node = "selection",
        .from_param = "value",
        .to_node = "chooser",
        .to_param = "choice",
    }};
    try edited.migrateEditedFrom(&old, &migration);
    try testing.expectEqual(@as(f64, 0), edited.time_s);
    const migrated = try edited.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 8), migrated.pose.translation[0], 0.0001);

    var rejected_asset = try makeRenamedHotReloadGraph(testing.allocator);
    defer rejected_asset.deinit();
    var rejected = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &rejected_asset, null));
    defer _ = rejected.deinit();
    const invalid = [_]animation.GraphInstance.ParamMigration{.{
        .from_node = "missing",
        .from_param = "value",
        .to_node = "chooser",
        .to_param = "choice",
    }};
    try testing.expectError(error.UnknownSourceParam, rejected.migrateEditedFrom(&old, &invalid));
    try testing.expectEqual(@as(f64, 0), rejected.time_s);
    const untouched = try rejected.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0), untouched.pose.translation[0], 0.0001);
}

test "registered graph replacement rolls back on OOM and preserves handle on success" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    var registry = try builtinRegistry();
    defer registry.deinit();

    var old_asset = try makeHotReloadGraph(testing.allocator, "crossfade");
    defer old_asset.deinit();
    var old = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &old_asset, null),
    );
    _ = try old.evaluate(0.25);
    const service = h.service();
    const handle = try service.registerGraphInstance(&old);
    try testing.expectEqual(@as(u64, 1), service.graphGeneration(handle).?);

    var replacement_asset = try makeHotReloadGraph(testing.allocator, "crossfade");
    defer replacement_asset.deinit();
    var replacement = try animation.GraphInstance.init(
        testing.allocator,
        &asset_svc,
        owner,
        try animation.compileGraph(testing.allocator, &registry, &replacement_asset, null),
    );
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    service.allocator = failing.allocator();
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, service.replaceGraphInstance(handle, &replacement));
    service.allocator = testing.allocator;
    try testing.expectEqual(@as(u64, 1), service.graphGeneration(handle).?);
    try testing.expectEqual(@as(f64, 0.25), service.graphTime(handle).?);
    const replacement_still_owned = try replacement.evaluate(0.1);
    try testing.expectApproxEqAbs(@as(f32, 0), replacement_still_owned.pose.translation[0], 0.0001);

    try service.replaceGraphInstance(handle, &replacement);
    try testing.expectEqual(@as(u64, 2), service.graphGeneration(handle).?);
    try testing.expectEqual(@as(f64, 0.25), service.graphTime(handle).?);
    try service.unregisterGraphInstance(handle);
}

test "skeleton size mismatch returns PoseSizeMismatch and leaves the pose buffer and graph time unchanged" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    const bones = source.bone_count;
    for ([_]usize{ bones - 1, bones + 1 }) |size| {
        var out = try animation.PoseBuffer.init(testing.allocator, size);
        defer out.deinit();
        for (0..size) |bone| out.setPose(bone, .{ .translation = .{ 7, 8, 9 } });
        var before_poses: [8]BonePose = undefined;
        var before_written: [8]bool = undefined;
        @memcpy(before_poses[0..size], out.poses[0..size]);
        @memcpy(before_written[0..size], out.written[0..size]);

        try testing.expectError(error.PoseSizeMismatch, animation.evaluateGraphSkeletonForAnimator(&instance, source, &out, dt));
        try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(before_poses[0..size]), std.mem.sliceAsBytes(out.poses[0..size]));
        try testing.expectEqualSlices(bool, before_written[0..size], out.written[0..size]);
        try testing.expectEqual(@as(f64, 0), instance.time_s);
    }
}

test "skeleton graph needs an Animator pose, and each output path rejects the other kind of plan" {
    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();

    var b_skeleton = animation.GraphBuilder.init(testing.allocator);
    defer b_skeleton.deinit();
    try buildSkeletonOverAnimator(&b_skeleton);
    var asset_skeleton = b_skeleton.finish();
    defer asset_skeleton.deinit();
    var skeleton = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_skeleton, null));
    defer _ = skeleton.deinit();
    try testing.expectError(error.MissingPoseSource, skeleton.evaluate(dt));
    try testing.expectEqual(@as(f64, 0), skeleton.time_s);

    const source = try h.source();
    var bone_out = try animation.initGraphOutputPose(testing.allocator, source);
    defer bone_out.deinit();
    try testing.expectError(error.OutputTypeMismatch, animation.evaluateGraphForAnimator(&skeleton, source, spineId(), &bone_out, dt));
    try testing.expectEqual(@as(f64, 0), skeleton.time_s);

    var b_bone = animation.GraphBuilder.init(testing.allocator);
    defer b_bone.deinit();
    try buildSourceOnly(&b_bone, spineId());
    var asset_bone = b_bone.finish();
    defer asset_bone.deinit();
    var bone = try animation.GraphInstance.init(testing.allocator, &asset_svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset_bone, null));
    defer _ = bone.deinit();
    var skeleton_out = try animation.initGraphOutputPose(testing.allocator, source);
    defer skeleton_out.deinit();
    try testing.expectError(error.OutputTypeMismatch, animation.evaluateGraphSkeletonForAnimator(&bone, source, &skeleton_out, dt));
    try testing.expectEqual(@as(f64, 0), bone.time_s);
}

test "skeleton storage that fails to grow leaves graph time unchanged and the next evaluation succeeds" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();

    var h: Harness = undefined;
    try h.init(testing.allocator);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(alloc, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    const source = try h.source();
    var out = try animation.initGraphOutputPose(testing.allocator, source);
    defer out.deinit();
    // The next allocation is the first skeleton storage growth, and it fails.
    failing.fail_index = failing.alloc_index;
    try testing.expectError(error.OutOfMemory, animation.evaluateGraphSkeletonForAnimator(&instance, source, &out, dt));
    try testing.expectEqual(@as(f64, 0), instance.time_s);

    failing.fail_index = std.math.maxInt(usize);
    try animation.evaluateGraphSkeletonForAnimator(&instance, source, &out, dt);
    try testing.expectEqual(@as(f64, dt), instance.time_s);
    try expectSameBits(shiftedBone(source, 0), out.getPose(0));
}

test "steady state: skeleton evaluation and output copy do not allocate after warm-up" {
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    const alloc = failing.allocator();

    var h: Harness = undefined;
    try h.init(alloc);
    defer h.deinit();
    try h.tickFrames(1);

    var registry = try skeletonRegistry();
    defer registry.deinit();
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildSkeletonOverAnimator(&b);
    var asset = b.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    var instance = try animation.GraphInstance.init(alloc, &asset_svc, owner, plan);
    defer _ = instance.deinit();

    var out = try animation.initGraphOutputPose(alloc, try h.source());
    defer out.deinit();
    // Warm-up: the first evaluation sizes the skeleton storage for this bone count; everything after must reuse it.
    try animation.evaluateGraphSkeletonForAnimator(&instance, try h.source(), &out, dt);
    const allocations_after_warmup = failing.alloc_index;

    for (0..500) |_| {
        try h.tick();
        try animation.evaluateGraphSkeletonForAnimator(&instance, try h.source(), &out, dt);
    }
    try testing.expectEqual(allocations_after_warmup, failing.alloc_index);
}

test "AnimationService loads, compiles and owns instances from .zanim assets" {
    var memory = assets.MemoryAssetSource.init(testing.allocator);
    defer memory.deinit();

    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerSource(memory.descriptor("animation-memory", "memory", 100, owner));

    var anim_svc = animation.AnimationService.init(testing.allocator);
    defer anim_svc.deinit();
    try animation.registerBuiltinGraphNodes(&anim_svc);
    try animation.registerWithAssetService(assets, &asset_svc, &anim_svc, owner);

    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);

    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("pose", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{} } }});
    try builder.addNode("output", builtins.OUTPUT_ID, &.{});
    try builder.connect("pose", "out", "output", "in");
    try builder.setOutput("output");
    var authored = builder.finish();
    defer authored.deinit();
    const bytes = try animation.graph_format.write(testing.allocator, &registry, &authored);
    defer testing.allocator.free(bytes);
    try memory.put("graphs/idle.zanim", bytes);

    var instance = try anim_svc.loadGraphInstance(assets, &asset_svc, testing.allocator, "memory://graphs/idle.zanim", owner);
    defer _ = instance.deinit();
    const result = try instance.evaluate(0.25);
    try testing.expectEqual(@as(f32, 0), result.pose.translation[0]);
}

fn makeMarkerGraphInstance(
    allocator: std.mem.Allocator,
    asset_svc: *assets.AssetService,
    registry: *animation.NodeRegistry,
    clip_uri_str: []const u8,
) !animation.GraphInstance {
    var b = animation.GraphBuilder.init(allocator);
    defer b.deinit();
    try b.addNode("pose", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = .{} } }});
    try b.addNode("markers", builtins.CLIP_EVENTS_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(clip_uri_str) } },
        .{ .name = "loop", .value = .{ .scalar = 1 } },
    });
    try b.addNode("output", builtins.OUTPUT_ID, &.{});
    try b.connect("pose", "out", "output", "in");
    try b.setOutput("output");
    var authored = b.finish();
    defer authored.deinit();
    return try animation.GraphInstance.init(
        allocator,
        asset_svc,
        owner,
        try animation.compileGraph(allocator, registry, &authored, null),
    );
}

test "ZG-004 looping markerless clip with extreme delta finishes immediately without dropping events" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const uri = "project://anim/empty_tiny.bin";
    _ = try asset_svc.loadTypedFromBytes(Clip, uri, "empty_tiny", decodeMarkerClip, destroyGraphClip);

    var registry = try builtinRegistry();
    defer registry.deinit();
    var instance = try makeMarkerGraphInstance(testing.allocator, &asset_svc, &registry, uri);
    defer _ = instance.deinit();

    _ = try instance.evaluate(1e30);
    try testing.expectEqual(@as(u64, 0), instance.dropped_events);
    try testing.expect(instance.popEvent() == null);
}

test "ZG-004 looping clip markers remain bounded under extreme delta, tiny duration, and large accumulated time" {
    var asset_svc = assets.AssetService.init(testing.allocator);
    defer asset_svc.deinit();
    try asset_svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const tiny_uri = "project://anim/one_tiny.bin";
    const unit_uri = "project://anim/one_unit.bin";
    _ = try asset_svc.loadTypedFromBytes(Clip, tiny_uri, "one_tiny", decodeMarkerClip, destroyGraphClip);
    _ = try asset_svc.loadTypedFromBytes(Clip, unit_uri, "one_unit", decodeMarkerClip, destroyGraphClip);

    var registry = try builtinRegistry();
    defer registry.deinit();

    {
        var tiny = try makeMarkerGraphInstance(testing.allocator, &asset_svc, &registry, tiny_uri);
        defer _ = tiny.deinit();
        _ = try tiny.evaluate(1.0);
        try testing.expect(tiny.dropped_events > 0);
    }

    {
        var extreme = try makeMarkerGraphInstance(testing.allocator, &asset_svc, &registry, unit_uri);
        defer _ = extreme.deinit();
        _ = try extreme.evaluate(1e30);
        try testing.expect(extreme.dropped_events > 0);
    }

    {
        var precision = try makeMarkerGraphInstance(testing.allocator, &asset_svc, &registry, unit_uri);
        defer _ = precision.deinit();
        precision.time_s = 1e20;
        precision.has_evaluated = true;
        _ = try precision.evaluate(0.5);
        try testing.expectEqual(@as(u64, 1), precision.dropped_events);
        try testing.expect(precision.popEvent() == null);
    }
}
