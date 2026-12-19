//! Regression tests for clip events fired twice when a looping clip wraps exactly onto its start.

const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const animation = @import("animation");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const GlobalTransform3D = scene.incremental.GlobalTransform3D;

const StartCounter = struct {
    var count: usize = 0;
    fn onEv(_: ?*anyopaque, _: engine.events.EventEnvelope) void {
        count += 1;
    }
};

test "AnimationPlayer looping event at t=0 fires once per loop when wrap lands exactly on the boundary" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "loop");
    try clip.addEvent(.{ .time_s = 0.0, .name = "loop_start" });
    const cid = try svc.registerClip(clip);

    StartCounter.count = 0;
    _ = try app.events.subscribe(9101, "loop_start", StartCounter.onEv, null);

    const pe = try app.world.spawn();
    var p = animation.AnimationPlayer{};
    p.play(cid, .looping);
    try app.world.set(pe, animation.AnimationPlayer, p);

    // 0 -> 0.25 -> 0.5 -> 0.75 -> 1.0 (wraps to exactly 0) -> 0.25
    // Time 0 is crossed twice: at start and at the wrap to 1.0.
    for (0..5) |_| try app.tick(0.25);
    try std.testing.expectEqual(@as(usize, 2), StartCounter.count);
}

test "Animator looping state event at t=0 fires once per loop when wrap lands exactly on the boundary" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    const tid = animation.targetIdFromName("Foot");
    var clip = try animation.AnimationClip.init(std.testing.allocator, 1.0, "loop");
    try clip.addVec3Track(tid, .translation, &.{ 0.0, 1.0 }, &.{ .{ 0, 0, 0 }, .{ 1, 0, 0 } }, .linear);
    const cid = try svc.registerClip(clip);
    try svc.addClipEvent(cid, .{ .time_s = 0.0, .name = "loop_start" });

    const states = [_]animation.AnimationState{.{ .id = 1, .name = "loop", .kind = .{ .clip = cid } }};
    const sms = [_]animation.AnimationStateMachine{.{ .states = &states, .transitions = &.{}, .initial_state_id = 1 }};
    const ctrl_id = try svc.registerController(.{ .name = "loop_ctrl", .state_machines = &sms });

    const rig = try app.world.spawn();
    const bone = try app.world.spawn();
    try app.world.set(rig, animation.Animator, .{ .controller_id = ctrl_id });
    try app.world.set(bone, LocalTransform3D, .{});
    try app.world.set(bone, animation.AnimationTarget, .{ .id = tid, .player = rig });

    StartCounter.count = 0;
    _ = try app.events.subscribe(9102, "loop_start", StartCounter.onEv, null);

    for (0..5) |_| try app.tick(0.25);
    try std.testing.expectEqual(@as(usize, 2), StartCounter.count);
}

test "ECS two-bone IK places the end bone on a reachable target from a bent pose" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();
    try scene.graph.registerHierarchy(&app.world);

    const root = try app.world.spawn();
    const mid = try app.world.spawn();
    const end = try app.world.spawn();
    const rig = try app.world.spawn();
    try app.world.set(root, LocalTransform3D, .{});
    try app.world.set(mid, LocalTransform3D, .{ .translation = .{ 0, 1, 0 } });
    try app.world.set(end, LocalTransform3D, .{ .translation = .{ 1, 0, 0 } }); // elbow bent 90 degrees
    for ([_]engine.EntityHandle{ root, mid, end }) |e| try app.world.set(e, GlobalTransform3D, .{});
    try scene.graph.reparent(&app.world, mid, root, .{});
    try scene.graph.reparent(&app.world, end, mid, .{});
    try app.world.set(rig, animation.TwoBoneIKConstraint, .{
        .root_entity = root,
        .mid_entity = mid,
        .end_entity = end,
        .target_position = .{ 0, 1.2, 0 },
        .pole_position = .{ 1, 0.5, 0 },
    });

    // The first tick only brings GlobalTransform3D up to date (no transform propagation module is registered).
    try app.tick(0.016);
    try app.tick(0.016);
    const g = app.world.getConst(end, GlobalTransform3D).?.m;
    const p = [3]f32{ g[12], g[13], g[14] };
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), p[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 1.2), p[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), p[2], 1e-3);
}
