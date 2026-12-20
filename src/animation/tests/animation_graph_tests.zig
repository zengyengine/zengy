//! Animation graph framework tests (A08.1 compilation, A08.2 registry and evaluator, A05 references).
//!
//! Covers valid evaluation, cycle / unknown type / pin type / missing input / structural rejection,
//! deterministic plans, allocation-free evaluator reuse, clip references to missing or loaded
//! assets (including lease release on failure and at teardown), additive and BlendSpace1D weights,
//! compile-time parameter validation, and the custom-node validator hook.

const std = @import("std");
const engine = @import("engine");
const animation = @import("animation");
const assets = @import("assets");

const testing = std.testing;
const builtins = animation.graph_builtins;
const Clip = animation.AnimationClip;
const owner: u64 = 4242;

const clip_uri = "project://anim/hand.bin";
const missing_uri = "project://anim/missing.bin";

fn poseAt(x: f32) animation.BonePose {
    return .{ .translation = .{ x, 0, 0 } };
}

fn dummyEvaluate(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
    return null;
}

const OwnerCallbacks = struct {
    var evaluations: usize = 0;
    var validations: usize = 0;

    fn evaluate(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
        evaluations += 1;
        return .{ .pose = poseAt(3) };
    }

    fn validate(_: []const animation.graph.ParamValue) animation.node_registry.ValidateError!void {
        validations += 1;
    }
};

test "revoked node owners block validators and existing plans after registry teardown" {
    OwnerCallbacks.evaluations = 0;
    OwnerCallbacks.validations = 0;
    const lifetime = try animation.NodeLifetime.create(testing.allocator);
    defer lifetime.release();
    var registry = try builtinRegistry();
    var registry_live = true;
    defer if (registry_live) registry.deinit();
    _ = try registry.register(.{
        .id = "game.owned_pose",
        .lifetime = lifetime,
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = OwnerCallbacks.evaluate,
        .validate = OwnerCallbacks.validate,
    });
    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("custom", "game.owned_pose", &.{});
    try builder.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder.connect("custom", "out", "result", "in");
    try builder.setOutput("result");
    var asset = builder.finish();
    defer asset.deinit();
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &service, owner, try animation.compileGraph(testing.allocator, &registry, &asset, null));
    defer _ = instance.deinit();
    _ = try instance.evaluate(0.25);
    try testing.expectEqual(@as(usize, 1), OwnerCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), OwnerCallbacks.validations);
    lifetime.revoke();
    try testing.expectError(error.NodeOwnerRevoked, animation.compileGraph(testing.allocator, &registry, &asset, null));
    try testing.expectError(error.NodeOwnerRevoked, registry.register(.{ .id = "game.other", .lifetime = lifetime, .evaluate = dummyEvaluate }));
    registry.deinit();
    registry_live = false;
    try testing.expectError(error.NodeOwnerRevoked, instance.evaluate(0.25));
    try testing.expectEqual(@as(f64, 0.25), instance.time_s);
    try testing.expectEqual(@as(usize, 1), OwnerCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), OwnerCallbacks.validations);
}

fn ownerAllocationFailure(allocator: std.mem.Allocator) !void {
    const lifetime = try animation.NodeLifetime.create(testing.allocator);
    defer lifetime.release();
    {
        var registry = animation.NodeRegistry.init(allocator);
        defer registry.deinit();
        _ = try registry.register(.{
            .id = "game.owned_pose",
            .lifetime = lifetime,
            .output = .{ .name = "out", .pin_type = .pose },
            .evaluate = OwnerCallbacks.evaluate,
        });
        // A sink without a callback output is required by compileGraph.
        _ = try registry.register(.{
            .id = "game.sink",
            .inputs = &.{.{ .name = "in", .pin_type = .pose }},
            .evaluate = dummyEvaluate,
        });
        var builder = animation.GraphBuilder.init(testing.allocator);
        defer builder.deinit();
        try builder.addNode("custom", "game.owned_pose", &.{});
        try builder.addNode("result", "game.sink", &.{});
        try builder.connect("custom", "out", "result", "in");
        try builder.setOutput("result");
        var asset = builder.finish();
        defer asset.deinit();
        var plan = try animation.compileGraph(allocator, &registry, &asset, null);
        defer plan.deinit();
    }
    try testing.expectEqual(@as(usize, 1), lifetime.references);
}

test "callback lifetime references roll back under registration and compilation OOM" {
    try testing.checkAllAllocationFailures(testing.allocator, ownerAllocationFailure, .{});
}

fn buildCustomPoseGraph(allocator: std.mem.Allocator, node_type: []const u8) !animation.AnimationGraphAsset {
    var builder = animation.GraphBuilder.init(allocator);
    defer builder.deinit();
    try builder.addNode("custom", node_type, &.{});
    try builder.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder.connect("custom", "out", "result", "in");
    try builder.setOutput("result");
    return builder.finish();
}

test "plugin unload automatically revokes NodeLifetime and rejects late registration, compilation, and evaluation" {
    const State = struct {
        var evaluations: usize = 0;
        var validations: usize = 0;
        var captured_lifetime: ?*animation.NodeLifetime = null;

        fn evaluate(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
            evaluations += 1;
            return .{ .pose = poseAt(7) };
        }

        fn validate(_: []const animation.graph.ParamValue) animation.node_registry.ValidateError!void {
            validations += 1;
        }
    };
    const CustomNodePlugin = struct {
        pub const id = "test.a08.auto_revoke_plugin";
        pub const required_capabilities = &.{"engine.animation/1"};

        pub fn build(app: *engine.App) !void {
            const idx = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.auto_pose",
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = State.evaluate,
                .validate = State.validate,
            });
            const svc = app.resources.get(animation.AnimationService).?;
            const lifetime = svc.graph_nodes.get(idx).lifetime.?;
            lifetime.retain();
            State.captured_lifetime = lifetime;
        }
    };

    State.evaluations = 0;
    State.validations = 0;
    State.captured_lifetime = null;
    defer if (State.captured_lifetime) |lt| lt.release();

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.addPlugin(CustomNodePlugin);
    try app.initialize();

    const lifetime = State.captured_lifetime.?;
    try testing.expect(lifetime.isActive());

    var asset = try buildCustomPoseGraph(testing.allocator, "plugin.auto_pose");
    defer asset.deinit();
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();

    // Keep an independent registry holding the same descriptor/lifetime to test post-unload compilation and registration.
    var standalone_registry = try builtinRegistry();
    defer standalone_registry.deinit();
    _ = try standalone_registry.register(.{
        .id = "plugin.auto_pose",
        .lifetime = lifetime,
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = State.evaluate,
        .validate = State.validate,
    });

    const anim_svc = app.resources.get(animation.AnimationService).?;
    var instance = try animation.GraphInstance.init(
        testing.allocator,
        &service,
        owner,
        try animation.compileGraph(testing.allocator, &anim_svc.graph_nodes, &asset, null),
    );
    defer _ = instance.deinit();

    _ = try instance.evaluate(0.25);
    try testing.expectEqual(@as(usize, 1), State.evaluations);
    try testing.expectEqual(@as(usize, 1), State.validations);

    // Unloading the plugin via App.shutdown automatically revokes its NodeLifetime without invoking provider callbacks.
    app.shutdown();
    try testing.expect(!lifetime.isActive());

    try testing.expectError(
        error.NodeOwnerRevoked,
        standalone_registry.register(.{
            .id = "plugin.late_node",
            .lifetime = lifetime,
            .evaluate = State.evaluate,
        }),
    );
    try testing.expectError(
        error.NodeOwnerRevoked,
        animation.compileGraph(testing.allocator, &standalone_registry, &asset, null),
    );
    try testing.expectError(error.NodeOwnerRevoked, instance.evaluate(0.25));
    try testing.expectEqual(@as(f64, 0.25), instance.time_s);
    try testing.expectEqual(@as(usize, 1), State.evaluations);
    try testing.expectEqual(@as(usize, 1), State.validations);
}

test "unloading one plugin revokes only its NodeLifetime while non-unloaded plugins remain active" {
    const BaseCallbacks = struct {
        var evaluations: usize = 0;
        var validations: usize = 0;

        fn evaluate(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
            evaluations += 1;
            return .{ .pose = poseAt(1) };
        }

        fn validate(_: []const animation.graph.ParamValue) animation.node_registry.ValidateError!void {
            validations += 1;
        }
    };
    const DepCallbacks = struct {
        var evaluations: usize = 0;
        var validations: usize = 0;

        fn evaluate(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
            evaluations += 1;
            return .{ .pose = poseAt(2) };
        }

        fn validate(_: []const animation.graph.ParamValue) animation.node_registry.ValidateError!void {
            validations += 1;
        }
    };

    const Shared = struct {
        var base_lifetime: ?*animation.NodeLifetime = null;
        var dep_lifetime: ?*animation.NodeLifetime = null;
        var base_instance: ?*animation.GraphInstance = null;
        var dep_instance: ?*animation.GraphInstance = null;
        var base_asset: ?*animation.AnimationGraphAsset = null;
        var dep_asset: ?*animation.AnimationGraphAsset = null;
        var checked_during_base_stop: bool = false;
        var base_stop_failed: bool = false;
    };

    const BasePlugin = struct {
        pub const id = "test.a08.base_plugin";
        pub const required_capabilities = &.{"engine.animation/1"};

        pub fn build(app: *engine.App) !void {
            const idx = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.base_pose",
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = BaseCallbacks.evaluate,
                .validate = BaseCallbacks.validate,
            });
            const svc = app.resources.get(animation.AnimationService).?;
            const lt = svc.graph_nodes.get(idx).lifetime.?;
            lt.retain();
            Shared.base_lifetime = lt;
        }

        pub fn stop(app: *engine.App) void {
            // DependentPlugin depends on BasePlugin, so DependentPlugin has already unloaded
            // while BasePlugin and AnimationService are still active.
            const svc = app.resources.get(animation.AnimationService) orelse {
                Shared.base_stop_failed = true;
                return;
            };
            const base_lt = Shared.base_lifetime orelse {
                Shared.base_stop_failed = true;
                return;
            };
            const dep_lt = Shared.dep_lifetime orelse {
                Shared.base_stop_failed = true;
                return;
            };
            if (!base_lt.isActive() or dep_lt.isActive()) {
                Shared.base_stop_failed = true;
                return;
            }

            // DependentPlugin's callbacks must already be blocked for both compile and evaluate.
            if (animation.compileGraph(testing.allocator, &svc.graph_nodes, Shared.dep_asset.?, null)) |plan_val| {
                var plan = plan_val;
                plan.deinit();
                Shared.base_stop_failed = true;
                return;
            } else |err| {
                if (err != error.NodeOwnerRevoked) {
                    Shared.base_stop_failed = true;
                    return;
                }
            }
            if (Shared.dep_instance.?.evaluate(0.25)) |_| {
                Shared.base_stop_failed = true;
                return;
            } else |err| {
                if (err != error.NodeOwnerRevoked) {
                    Shared.base_stop_failed = true;
                    return;
                }
            }

            // BasePlugin is still loaded, so compiling and evaluating its node continues to work.
            var base_plan = animation.compileGraph(testing.allocator, &svc.graph_nodes, Shared.base_asset.?, null) catch {
                Shared.base_stop_failed = true;
                return;
            };
            base_plan.deinit();
            _ = Shared.base_instance.?.evaluate(0.25) catch {
                Shared.base_stop_failed = true;
                return;
            };
            Shared.checked_during_base_stop = true;
        }
    };

    const DependentPlugin = struct {
        pub const id = "test.a08.dependent_plugin";
        pub const dependencies = &.{BasePlugin};
        pub const required_capabilities = &.{"engine.animation/1"};

        pub fn build(app: *engine.App) !void {
            const idx = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.dep_pose",
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = DepCallbacks.evaluate,
                .validate = DepCallbacks.validate,
            });
            const svc = app.resources.get(animation.AnimationService).?;
            const lt = svc.graph_nodes.get(idx).lifetime.?;
            lt.retain();
            Shared.dep_lifetime = lt;
        }
    };

    BaseCallbacks.evaluations = 0;
    BaseCallbacks.validations = 0;
    DepCallbacks.evaluations = 0;
    DepCallbacks.validations = 0;
    Shared.base_lifetime = null;
    Shared.dep_lifetime = null;
    Shared.base_instance = null;
    Shared.dep_instance = null;
    Shared.base_asset = null;
    Shared.dep_asset = null;
    Shared.checked_during_base_stop = false;
    Shared.base_stop_failed = false;
    defer if (Shared.base_lifetime) |lt| lt.release();
    defer if (Shared.dep_lifetime) |lt| lt.release();

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.addPlugin(BasePlugin);
    try app.addPlugin(DependentPlugin);
    try app.initialize();

    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    var base_asset = try buildCustomPoseGraph(testing.allocator, "plugin.base_pose");
    defer base_asset.deinit();
    var dep_asset = try buildCustomPoseGraph(testing.allocator, "plugin.dep_pose");
    defer dep_asset.deinit();
    Shared.base_asset = &base_asset;
    Shared.dep_asset = &dep_asset;

    const anim_svc = app.resources.get(animation.AnimationService).?;
    var base_inst = try animation.GraphInstance.init(
        testing.allocator,
        &service,
        owner,
        try animation.compileGraph(testing.allocator, &anim_svc.graph_nodes, &base_asset, null),
    );
    defer _ = base_inst.deinit();
    var dep_inst = try animation.GraphInstance.init(
        testing.allocator,
        &service,
        owner,
        try animation.compileGraph(testing.allocator, &anim_svc.graph_nodes, &dep_asset, null),
    );
    defer _ = dep_inst.deinit();
    Shared.base_instance = &base_inst;
    Shared.dep_instance = &dep_inst;

    _ = try base_inst.evaluate(0.25);
    _ = try dep_inst.evaluate(0.25);
    try testing.expectEqual(@as(usize, 1), BaseCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), BaseCallbacks.validations);
    try testing.expectEqual(@as(usize, 1), DepCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), DepCallbacks.validations);

    app.shutdown();
    try testing.expect(Shared.checked_during_base_stop);
    try testing.expect(!Shared.base_stop_failed);
    // During BasePlugin.stop, BasePlugin compiled + evaluated once more while DependentPlugin did not.
    try testing.expectEqual(@as(usize, 2), BaseCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 2), BaseCallbacks.validations);
    try testing.expectEqual(@as(usize, 1), DepCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), DepCallbacks.validations);

    // After full shutdown, BasePlugin is also revoked.
    try testing.expect(!Shared.base_lifetime.?.isActive());
    try testing.expect(!Shared.dep_lifetime.?.isActive());
    try testing.expectError(error.NodeOwnerRevoked, base_inst.evaluate(0.25));
    try testing.expectError(error.NodeOwnerRevoked, dep_inst.evaluate(0.25));
    try testing.expectEqual(@as(usize, 2), BaseCallbacks.evaluations);
    try testing.expectEqual(@as(usize, 1), DepCallbacks.evaluations);
}

test "plugin build rollback revokes bound NodeLifetime and manual revoke stays compatible" {
    const State = struct {
        var rollback_lt: ?*animation.NodeLifetime = null;
        var manual_lt: ?*animation.NodeLifetime = null;
        var revoked_bind_err: ?anyerror = null;
    };

    const FailingBuildPlugin = struct {
        pub const id = "test.a08.failing_build_plugin";
        pub const required_capabilities = &.{"engine.animation/1"};

        pub fn build(app: *engine.App) !void {
            State.rollback_lt = try animation.NodeLifetime.createForPlugin(testing.allocator, app);
            _ = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.rollback_node",
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = OwnerCallbacks.evaluate,
            });
            return error.SimulatedBuildFailure;
        }
    };

    State.rollback_lt = null;
    defer if (State.rollback_lt) |lt| lt.release();
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try app.registerModule(animation.module());
        try app.addPlugin(FailingBuildPlugin);
        try testing.expectError(error.SimulatedBuildFailure, app.initialize());
    }
    try testing.expect(State.rollback_lt != null);
    try testing.expect(!State.rollback_lt.?.isActive());
    try testing.expectEqual(@as(usize, 1), State.rollback_lt.?.references);

    // Manual revoke before unload + rejecting already-revoked tokens on bindToPlugin.
    const ManualRevokePlugin = struct {
        pub const id = "test.a08.manual_revoke_plugin";

        pub fn build(app: *engine.App) !void {
            const lt = try animation.NodeLifetime.create(testing.allocator);
            errdefer lt.release();
            try lt.bindToPlugin(app);
            State.manual_lt = lt;

            const already_revoked = try animation.NodeLifetime.create(testing.allocator);
            defer already_revoked.release();
            already_revoked.revoke();
            State.revoked_bind_err = if (already_revoked.bindToPlugin(app)) |_| null else |err| err;
            try testing.expectEqual(@as(usize, 1), already_revoked.references);
        }
    };

    State.manual_lt = null;
    State.revoked_bind_err = null;
    defer if (State.manual_lt) |lt| lt.release();
    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();

        // Calling bindToPlugin or registerPluginGraphNode outside a plugin hook fails cleanly.
        const outside_lt = try animation.NodeLifetime.create(testing.allocator);
        defer outside_lt.release();
        try testing.expectError(error.NotBuildingPlugin, outside_lt.bindToPlugin(&app));
        try testing.expectEqual(@as(usize, 1), outside_lt.references);
        try testing.expectError(
            error.AnimationServiceUnavailable,
            animation.registerPluginGraphNode(&app, .{ .id = "plugin.outside", .evaluate = dummyEvaluate }),
        );

        try app.addPlugin(ManualRevokePlugin);
        try app.initialize();
        try testing.expectEqual(@as(?anyerror, error.NodeOwnerRevoked), State.revoked_bind_err);

        // Manual revoke before shutdown remains idempotent and leak-free.
        State.manual_lt.?.revoke();
        try testing.expect(!State.manual_lt.?.isActive());
        app.shutdown();
    }
    try testing.expectEqual(@as(usize, 1), State.manual_lt.?.references);
}

fn pluginUnloadAllocationFailure(allocator: std.mem.Allocator) !void {
    const OomPlugin = struct {
        pub const id = "test.a08.oom_plugin";
        pub const required_capabilities = &.{"engine.animation/1"};

        pub fn build(app: *engine.App) !void {
            const lt = try animation.NodeLifetime.createForPlugin(app.allocator, app);
            defer lt.release();
            _ = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.oom_pose",
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = OwnerCallbacks.evaluate,
            });
            _ = try animation.registerPluginGraphNode(app, .{
                .id = "plugin.oom_pose_2",
                .lifetime = lt,
                .output = .{ .name = "out", .pin_type = .pose },
                .evaluate = OwnerCallbacks.evaluate,
            });
        }
    };

    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.addPlugin(OomPlugin);
    try app.initialize();

    const svc = app.resources.get(animation.AnimationService).?;
    var asset = try buildCustomPoseGraph(allocator, "plugin.oom_pose");
    defer asset.deinit();
    var plan = try animation.compileGraph(allocator, &svc.graph_nodes, &asset, null);
    defer plan.deinit();

    app.shutdown();
}

test "plugin-bound NodeLifetime rolls back cleanly under all allocation failures" {
    try testing.checkAllAllocationFailures(testing.allocator, pluginUnloadAllocationFailure, .{});
}

fn builtinRegistry() !animation.NodeRegistry {
    var registry = animation.NodeRegistry.init(testing.allocator);
    errdefer registry.deinit();
    try builtins.registerBuiltins(&registry);
    return registry;
}

fn addConstPose(b: *animation.GraphBuilder, name: []const u8, x: f32) !void {
    try b.addNode(name, builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(x) } }});
}

/// Two constant poses (x = 0 and x = 10) blended by `default_weight`, then the result node.
fn buildBlendGraph(b: *animation.GraphBuilder, weight: f32) !void {
    try addConstPose(b, "pose_a", 0);
    try addConstPose(b, "pose_b", 10);
    try b.addNode("blend", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = weight } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_a", "out", "blend", "a");
    try b.connect("pose_b", "out", "blend", "b");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
}

/// Clip sampler on `uri` (target "Hand") feeding the result node.
fn buildClipGraph(b: *animation.GraphBuilder, uri: []const u8) !void {
    try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(uri) } },
        .{ .name = "target", .value = .{ .target = animation.targetIdFromName("Hand") } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("clip", "out", "result", "in");
    try b.setOutput("result");
}

test "blend of two constant poses evaluates to the expected value" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b, 0.25);
    var asset = b.finish();
    defer asset.deinit();

    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);

    const value = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0);
    try testing.expectApproxEqAbs(@as(f32, 2.5), value.pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.0), value.pose.translation[1], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 1.0), value.pose.scale[0], 1e-5);
}

test "graph event signal emits once per rising edge and preserves evaluation time" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();

    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("trigger", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try builder.addNode("signal", builtins.EVENT_SIGNAL_ID, &.{.{ .name = "event_id", .value = .{ .scalar = 42 } }});
    try addConstPose(&builder, "pose", 0);
    try builder.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder.connect("trigger", "out", "signal", "trigger");
    try builder.connect("pose", "out", "result", "in");
    try builder.setOutput("result");
    var asset = builder.finish();
    defer asset.deinit();
    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &service, owner, plan);
    defer _ = instance.deinit();

    _ = try instance.evaluate(0);
    try testing.expect(instance.popEvent() == null);
    try instance.setParam("trigger", "value", .{ .scalar = 1 });
    _ = try instance.evaluate(0.25);
    _ = try instance.evaluate(0.25);
    const first = instance.popEvent().?;
    try testing.expect(first == .graph_signal);
    try testing.expectEqual(@as(u32, 42), first.graph_signal.event_id);
    try testing.expectApproxEqAbs(@as(f64, 0.25), first.graph_signal.time_s, 1e-9);
    try testing.expect(instance.popEvent() == null);

    try instance.setParam("trigger", "value", .{ .scalar = 0 });
    _ = try instance.evaluate(0.1);
    try instance.setParam("trigger", "value", .{ .scalar = 1 });
    _ = try instance.evaluate(0.1);
    const second = instance.popEvent().?;
    try testing.expect(second == .graph_signal);
    try testing.expectApproxEqAbs(@as(f64, 0.7), second.graph_signal.time_s, 1e-7);
    try testing.expect(instance.popEvent() == null);
}

test "graph instance parameters are mutable per instance and validated by node and parameter name" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b, 0.25);
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &svc, owner, plan);
    defer _ = instance.deinit();

    try instance.setParam("blend", "default_weight", .{ .scalar = 0.75 });
    const value = try instance.evaluate(1.0 / 60.0);
    try testing.expectApproxEqAbs(@as(f32, 7.5), value.pose.translation[0], 1e-5);
    try testing.expectError(error.UnknownParam, instance.setParam("missing", "default_weight", .{ .scalar = 0.5 }));
    try testing.expectError(error.UnknownParam, instance.setParam("blend", "missing", .{ .scalar = 0.5 }));
    try testing.expectError(error.ParamKindMismatch, instance.setParam("blend", "default_weight", .{ .pose = .{} }));
}

test "state machine graph node keeps per-instance state and crossfades selected poses" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addConstPose(&b, "idle", 0);
    try addConstPose(&b, "walk", 10);
    try b.addNode("selection", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0 } }});
    try b.addNode("machine", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("idle", "out", "machine", "state0");
    try b.connect("walk", "out", "machine", "state1");
    try b.connect("selection", "out", "machine", "selection");
    try b.connect("machine", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var first = try animation.GraphInstance.init(testing.allocator, &svc, owner, try animation.compileGraph(testing.allocator, &registry, &asset, null));
    defer _ = first.deinit();
    var second = try animation.GraphInstance.init(testing.allocator, &svc, owner + 1, try animation.compileGraph(testing.allocator, &registry, &asset, null));
    defer _ = second.deinit();

    try testing.expectApproxEqAbs(@as(f32, 0), (try first.evaluate(0)).pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), (try second.evaluate(0)).pose.translation[0], 1e-5);
    try first.setParam("machine", "crossfade_duration", .{ .scalar = -1 });
    try testing.expectError(error.InvalidParamValue, first.evaluate(0.1));
    try testing.expectEqual(@as(f64, 0), first.time_s);
    try first.setParam("machine", "crossfade_duration", .{ .scalar = 0.5 });
    try first.setParam("selection", "value", .{ .scalar = 1 });
    try testing.expectApproxEqAbs(@as(f32, 5), (try first.evaluate(0.25)).pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0), (try second.evaluate(0.25)).pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 10), (try first.evaluate(0.25)).pose.translation[0], 1e-5);
}

test "declarative threshold condition selects a state and drives its crossfade" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addConstPose(&b, "idle", 0);
    try addConstPose(&b, "walk", 10);
    try b.addNode("speed", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0.25 } }});
    try b.addNode("condition", builtins.STATE_CONDITION_ID, &.{
        .{ .name = "threshold", .value = .{ .scalar = 0.5 } },
        .{ .name = "below_state", .value = .{ .scalar = 0 } },
        .{ .name = "at_or_above_state", .value = .{ .scalar = 1 } },
    });
    try b.addNode("machine", builtins.STATE_MACHINE_ID, &.{.{ .name = "crossfade_duration", .value = .{ .scalar = 0.5 } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("idle", "out", "machine", "state0");
    try b.connect("walk", "out", "machine", "state1");
    try b.connect("speed", "out", "condition", "value");
    try b.connect("condition", "out", "machine", "selection");
    try b.connect("machine", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &svc, owner, plan);
    defer _ = instance.deinit();

    try testing.expectApproxEqAbs(@as(f32, 0), (try instance.evaluate(0)).pose.translation[0], 1e-5);
    try instance.setParam("speed", "value", .{ .scalar = 0.75 });
    try testing.expectApproxEqAbs(@as(f32, 5), (try instance.evaluate(0.25)).pose.translation[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 10), (try instance.evaluate(0.25)).pose.translation[0], 1e-5);

    try instance.setParam("condition", "at_or_above_state", .{ .scalar = 7 });
    try testing.expectError(error.InvalidParamValue, instance.evaluate(0.1));
}

test "scalar weight pin overrides the default_weight parameter" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b, 0.25);
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = 0.75 } }});
    try b.connect("weight", "out", "blend", "weight");
    var asset = b.finish();
    defer asset.deinit();

    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);

    const value = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0);
    try testing.expectApproxEqAbs(@as(f32, 7.5), value.pose.translation[0], 1e-5);
}

test "compiling the same graph twice gives identical plans" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b, 0.25);
    var asset = b.finish();
    defer asset.deinit();

    var first = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer first.deinit();
    var second = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer second.deinit();

    try testing.expectEqual(first.fingerprint(), second.fingerprint());
    try testing.expectEqual(first.steps.len, second.steps.len);
    try testing.expectEqual(first.slot_count, second.slot_count);
    try testing.expectEqual(first.output_slot, second.output_slot);
    for (first.steps, second.steps) |a, c| {
        try testing.expectEqual(a.node_index, c.node_index);
        try testing.expectEqual(a.descriptor_index, c.descriptor_index);
        try testing.expectEqual(a.output_slot, c.output_slot);
        try testing.expectEqualSlices(u32, a.input_slots, c.input_slots);
        try testing.expectEqual(a.params.len, c.params.len);
    }

    // Declaration order breaks ties between ready nodes: both sources come before the blend.
    try testing.expectEqual(@as(u32, 0), first.steps[0].node_index);
    try testing.expectEqual(@as(u32, 1), first.steps[1].node_index);
    try testing.expectEqual(@as(u32, 2), first.steps[2].node_index);
    try testing.expect(first.slot_count <= first.steps.len);

    // A changed parameter changes the plan.
    var other_b = animation.GraphBuilder.init(testing.allocator);
    defer other_b.deinit();
    try buildBlendGraph(&other_b, 0.5);
    var other_asset = other_b.finish();
    defer other_asset.deinit();
    var other = try animation.compileGraph(testing.allocator, &registry, &other_asset, null);
    defer other.deinit();
    try testing.expect(first.fingerprint() != other.fingerprint());
}

test "cycles in the dataflow are rejected, including self-loops" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addConstPose(&b, "src", 0);
    try b.addNode("loop_a", builtins.BLEND_ID, &.{});
    try b.addNode("loop_b", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("src", "out", "loop_a", "b");
    try b.connect("src", "out", "loop_b", "b");
    try b.connect("loop_b", "out", "loop_a", "a");
    try b.connect("loop_a", "out", "loop_b", "a");
    try b.connect("loop_a", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var diag: animation.graph.Diagnostics = .{};
    try testing.expectError(error.CycleDetected, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
    try testing.expectEqualStrings("loop_a", diag.node);

    var s = animation.GraphBuilder.init(testing.allocator);
    defer s.deinit();
    try addConstPose(&s, "src", 0);
    try s.addNode("self", builtins.BLEND_ID, &.{});
    try s.addNode("result", builtins.OUTPUT_ID, &.{});
    try s.connect("src", "out", "self", "b");
    try s.connect("self", "out", "self", "a");
    try s.connect("self", "out", "result", "in");
    try s.setOutput("result");
    var self_asset = s.finish();
    defer self_asset.deinit();
    try testing.expectError(error.CycleDetected, animation.compileGraph(testing.allocator, &registry, &self_asset, null));
}

test "unknown node types are rejected at compile time with the node named" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("mystery", "builtin.does_not_exist", &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var diag: animation.graph.Diagnostics = .{};
    try testing.expectError(error.UnknownNodeType, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
    try testing.expectEqualStrings("mystery", diag.node);
}

test "registry rejects invalid, duplicate and malformed descriptors and keeps its state" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    const before = registry.count();

    try testing.expectError(error.InvalidNodeId, registry.register(.{ .id = "has space", .evaluate = dummyEvaluate }));
    try testing.expectError(error.InvalidNodeVersion, registry.register(.{ .id = "test.v0", .version = 0, .evaluate = dummyEvaluate }));
    try testing.expectError(error.DuplicateNodeType, registry.register(.{ .id = builtins.BLEND_ID, .evaluate = dummyEvaluate }));
    try testing.expectError(error.DuplicatePinName, registry.register(.{
        .id = "test.pins",
        .inputs = &.{ .{ .name = "a", .pin_type = .pose }, .{ .name = "a", .pin_type = .pose } },
        .evaluate = dummyEvaluate,
    }));
    try testing.expectError(error.ParamTypeMismatch, registry.register(.{
        .id = "test.param",
        .params = &.{.{ .name = "p", .kind = .scalar, .default = .{ .pose = .{} } }},
        .evaluate = dummyEvaluate,
    }));
    try testing.expectError(error.TooManyClipParams, registry.register(.{
        .id = "test.clips",
        .params = &.{ .{ .name = "a", .kind = .clip }, .{ .name = "b", .kind = .clip } },
        .evaluate = dummyEvaluate,
    }));
    try testing.expectEqual(before, registry.count());

    const index = try registry.register(.{ .id = "test.ok", .evaluate = dummyEvaluate });
    try testing.expectEqual(@as(?u32, index), registry.find("test.ok"));
    try testing.expectEqual(@as(?u32, null), registry.find("test.missing"));
}

test "pin type mismatch is rejected with the destination pin named" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{});
    try addConstPose(&b, "src", 0);
    try b.addNode("blend", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("weight", "out", "blend", "a");
    try b.connect("src", "out", "blend", "b");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var diag: animation.graph.Diagnostics = .{};
    try testing.expectError(error.PinTypeMismatch, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
    try testing.expectEqualStrings("blend", diag.node);
    try testing.expectEqualStrings("a", diag.pin);
}

test "missing required input is rejected with the pin named" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try addConstPose(&b, "src", 0);
    try b.addNode("blend", builtins.BLEND_ID, &.{});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("src", "out", "blend", "a");
    try b.connect("blend", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    var diag: animation.graph.Diagnostics = .{};
    try testing.expectError(error.MissingRequiredInput, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
    try testing.expectEqualStrings("blend", diag.node);
    try testing.expectEqualStrings("b", diag.pin);
}

test "structural graph errors are reported with their specific error" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try addConstPose(&b, "src", 1);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        var diag: animation.graph.Diagnostics = .{};
        try testing.expectError(error.DuplicateNodeName, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
        try testing.expectEqualStrings("src", diag.node);
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("ghost", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.UnknownNode, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "nope", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.UnknownPin, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try addConstPose(&b, "other", 1);
        try b.addNode("blend", builtins.BLEND_ID, &.{});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "blend", "a");
        try b.connect("other", "out", "blend", "a");
        try b.connect("src", "out", "blend", "b");
        try b.connect("blend", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.DuplicateInputEdge, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.MissingOutput, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "src", 0);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        try b.setOutput("src");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.InvalidOutputNode, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("src", builtins.CONSTANT_POSE_ID, &.{.{ .name = "nope", .value = .{ .pose = poseAt(0) } }});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.UnknownParam, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("src", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .pose = poseAt(0) } }});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("src", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.ParamTypeMismatch, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{.{ .name = "target", .value = .{ .target = 1 } }});
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("clip", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.MissingRequiredParam, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try addConstPose(&b, "bad name", 0);
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        try testing.expectError(error.InvalidNodeName, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try buildBlendGraph(&b, 0.5);
        var asset = b.finish();
        defer asset.deinit();
        asset.schema_version = 2;
        try testing.expectError(error.UnsupportedSchemaVersion, animation.compileGraph(testing.allocator, &registry, &asset, null));
    }
    {
        var b = animation.GraphBuilder.init(testing.allocator);
        defer b.deinit();
        try b.addNode("clip", builtins.CLIP_SAMPLE_ID, &.{
            .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init("project://") } },
            .{ .name = "target", .value = .{ .target = 1 } },
        });
        try b.addNode("result", builtins.OUTPUT_ID, &.{});
        try b.connect("clip", "out", "result", "in");
        try b.setOutput("result");
        var asset = b.finish();
        defer asset.deinit();
        var diag: animation.graph.Diagnostics = .{};
        try testing.expectError(error.InvalidAssetUri, animation.compileGraph(testing.allocator, &registry, &asset, &diag));
        try testing.expectEqualStrings("clip", diag.node);
    }
}

test "evaluator reuses its slots: no allocation per frame after prepare" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendGraph(&b, 0.25);
    var asset = b.finish();
    defer asset.deinit();

    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var eval = animation.GraphEvaluator.init(failing.allocator());
    defer eval.deinit();
    try eval.prepare(&plan);
    const allocations_after_prepare = failing.alloc_index;
    try eval.prepare(&plan);
    try testing.expectEqual(allocations_after_prepare, failing.alloc_index);

    var frame: usize = 0;
    while (frame < 1000) : (frame += 1) {
        const time_s: f64 = @as(f64, @floatFromInt(frame)) / 60.0;
        const value = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, time_s);
        try testing.expectApproxEqAbs(@as(f32, 2.5), value.pose.translation[0], 1e-5);
    }
    try testing.expectEqual(allocations_after_prepare, failing.alloc_index);
}

test "clip reference to a missing asset reports UnknownAsset and compile accepts the syntax" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, missing_uri);
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    // On error the instance frees the plan itself, so `plan` must not be deinitialized here.
    try testing.expectError(error.UnknownAsset, animation.GraphInstance.init(testing.allocator, &svc, owner, plan));
}

test "missing clip releases the leases already acquired by the same instance" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const handle = try svc.loadTypedFromBytes(Clip, clip_uri, "clip-bytes", decodeHandClip, destroyHandClip);

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try b.addNode("present", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(clip_uri) } },
        .{ .name = "target", .value = .{ .target = animation.targetIdFromName("Hand") } },
    });
    try b.addNode("absent", builtins.CLIP_SAMPLE_ID, &.{
        .{ .name = "clip", .value = .{ .clip = assets.AssetRef(Clip).init(missing_uri) } },
        .{ .name = "target", .value = .{ .target = animation.targetIdFromName("Hand") } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("present", "out", "result", "in");
    try b.setOutput("result");
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    try testing.expectError(error.UnknownAsset, animation.GraphInstance.init(testing.allocator, &svc, owner, plan));
    // The lease for "present" was acquired before the failure and must have been released.
    try testing.expectEqual(@as(u32, 0), svc.refCount(handle.raw));
}

test "clip sample reads a leased clip and releases it on deinit" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const handle = try svc.loadTypedFromBytes(Clip, clip_uri, "clip-bytes", decodeHandClip, destroyHandClip);

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, clip_uri);
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &svc, owner, plan);
    try testing.expectEqual(@as(usize, 1), instance.table.liveCount());
    try testing.expectEqual(@as(u32, 1), svc.refCount(handle.raw));

    // The clip goes from x = 0 at t = 0 to x = 4 at t = 2, linearly.
    const first = try instance.evaluate(1.0);
    try testing.expectApproxEqAbs(@as(f32, 2.0), first.pose.translation[0], 1e-5);
    const second = try instance.evaluate(1.0);
    try testing.expectApproxEqAbs(@as(f32, 4.0), second.pose.translation[0], 1e-5);
    try testing.expectError(error.InvalidDelta, instance.evaluate(-1.0));

    try testing.expectEqual(@as(usize, 0), instance.deinit());
    try testing.expectEqual(@as(u32, 0), svc.refCount(handle.raw));
    try testing.expect(handle.get(&svc) != null);
}

test "a released clip fails evaluation with ReleasedAsset and leaves graph time unchanged" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerImporter(.{ .id = "test-raw", .extension = ".bin", .import_fn = rawImport });
    const handle = try svc.loadTypedFromBytes(Clip, clip_uri, "clip-bytes", decodeHandClip, destroyHandClip);

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildClipGraph(&b, clip_uri);
    var asset = b.finish();
    defer asset.deinit();

    const plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    var instance = try animation.GraphInstance.init(testing.allocator, &svc, owner, plan);
    defer _ = instance.deinit();

    _ = try instance.evaluate(1.0);
    try testing.expectEqual(@as(f64, 1.0), instance.time_s);

    // Force-unloading the clip while the instance still leases it makes the next evaluation fail.
    try testing.expect(svc.forceUnload(handle.raw));
    try testing.expectError(error.ReleasedAsset, instance.evaluate(1.0));
    try testing.expectEqual(@as(f64, 1.0), instance.time_s);
}

const half_sqrt2: f32 = @sqrt(@as(f32, 0.5));

/// Additive base: translation (1, 2, 3), rotation 90 degrees about Z, uniform scale 2.
fn additiveBase() animation.BonePose {
    return .{ .translation = .{ 1, 2, 3 }, .rotation = .{ 0, 0, half_sqrt2, half_sqrt2 }, .scale = .{ 2, 2, 2 } };
}

/// Additive delta: translation (1, 0, 0), rotation 90 degrees about Z, scale (3, 1, 1).
fn additiveDelta() animation.BonePose {
    return .{ .translation = .{ 1, 0, 0 }, .rotation = .{ 0, 0, half_sqrt2, half_sqrt2 }, .scale = .{ 3, 1, 1 } };
}

fn expectSameBonePose(expected: animation.BonePose, actual: animation.BonePose) !void {
    try testing.expectEqualSlices(u8, std.mem.asBytes(&expected), std.mem.asBytes(&actual));
}

fn expectNearBonePose(expected: animation.BonePose, actual: animation.BonePose) !void {
    for (expected.translation, actual.translation) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
    for (expected.rotation, actual.rotation) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
    for (expected.scale, actual.scale) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
}

/// `result = additive(base, delta)`. The weight comes from `default_weight`, unless `weight_pin` names a
/// scalar that is wired to the `weight` input.
fn buildAdditiveGraph(b: *animation.GraphBuilder, default_weight: f32, weight_pin: ?f32) !void {
    try b.addNode("base", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = additiveBase() } }});
    try b.addNode("delta", builtins.CONSTANT_POSE_ID, &.{.{ .name = "value", .value = .{ .pose = additiveDelta() } }});
    try b.addNode("add", builtins.ADDITIVE_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = default_weight } }});
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("base", "out", "add", "base");
    try b.connect("delta", "out", "add", "additive");
    if (weight_pin) |w| {
        try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = w } }});
        try b.connect("weight", "out", "add", "weight");
    }
    try b.connect("add", "out", "result", "in");
    try b.setOutput("result");
}

/// Compiles `asset` against the builtins and evaluates it once at graph time zero.
fn evaluateOnce(asset: *const animation.AnimationGraphAsset) !animation.graph.PinValue {
    var registry = try builtinRegistry();
    defer registry.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, asset, null);
    defer plan.deinit();
    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan);
    return eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0);
}

test "additive with weight 0 returns the base pose bit for bit" {
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditiveGraph(&b, 0.0, null);
    var asset = b.finish();
    defer asset.deinit();
    try expectSameBonePose(additiveBase(), (try evaluateOnce(&asset)).pose);
}

test "additive composes translation, rotation and scale; weight 1 gives the hand-computed pose" {
    // Hand computation at weight 1: translation = (1, 2, 3) + rotate90z((2, 0, 0)) = (1, 4, 3),
    // rotation = 90z * 90z = 180z = (0, 0, 1, 0), scale = (2, 2, 2) * (3, 1, 1) = (6, 2, 2).
    const composed: animation.BonePose = .{ .translation = .{ 1, 4, 3 }, .rotation = .{ 0, 0, 1, 0 }, .scale = .{ 6, 2, 2 } };

    var from_default = animation.GraphBuilder.init(testing.allocator);
    defer from_default.deinit();
    try buildAdditiveGraph(&from_default, 1.0, null);
    var asset_default = from_default.finish();
    defer asset_default.deinit();
    try expectNearBonePose(composed, (try evaluateOnce(&asset_default)).pose);

    // The weight pin overrides `default_weight`: a default of 0 with a connected weight of 1 gives the same pose.
    var from_pin = animation.GraphBuilder.init(testing.allocator);
    defer from_pin.deinit();
    try buildAdditiveGraph(&from_pin, 0.0, 1.0);
    var asset_pin = from_pin.finish();
    defer asset_pin.deinit();
    try expectNearBonePose(composed, (try evaluateOnce(&asset_pin)).pose);
}

test "additive at weight 0.5 scales the delta: translation rotated by the base, rotation half-way, scale lerped" {
    // Half the delta: translation (1, 3, 3), the delta rotation is 45 degrees so the total is 135 degrees
    // (half-angle 67.5 degrees: sin 0.9238795, cos 0.3826834), scale (2 * 2, 2 * 1, 2 * 1) = (4, 2, 2).
    const half: animation.BonePose = .{
        .translation = .{ 1, 3, 3 },
        .rotation = .{ 0, 0, 0.9238795, 0.3826834 },
        .scale = .{ 4, 2, 2 },
    };
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildAdditiveGraph(&b, 0.5, null);
    var asset = b.finish();
    defer asset.deinit();
    try expectNearBonePose(half, (try evaluateOnce(&asset)).pose);
}

test "additive clamps the weight to [0, 1] and treats a non-finite weight as 0" {
    const composed: animation.BonePose = .{ .translation = .{ 1, 4, 3 }, .rotation = .{ 0, 0, 1, 0 }, .scale = .{ 6, 2, 2 } };
    var above = animation.GraphBuilder.init(testing.allocator);
    defer above.deinit();
    try buildAdditiveGraph(&above, 2.0, null);
    var asset_above = above.finish();
    defer asset_above.deinit();
    try expectNearBonePose(composed, (try evaluateOnce(&asset_above)).pose);

    var nan_weight = animation.GraphBuilder.init(testing.allocator);
    defer nan_weight.deinit();
    try buildAdditiveGraph(&nan_weight, std.math.nan(f32), null);
    var asset_nan = nan_weight.finish();
    defer asset_nan.deinit();
    try expectSameBonePose(additiveBase(), (try evaluateOnce(&asset_nan)).pose);
}

/// Blend space graph (`builtin.blend_space_1d`): constant poses `pose_a` (x = 0) and `pose_b` (x = 10) on pins
/// `a` and `b`, a constant scalar `weight` on pin `p`, thresholds `t0` and `t1` as parameters, then the output.
/// The thresholds are not checked here, so the same builder also produces graphs that must be rejected.
fn buildBlendSpaceGraph(b: *animation.GraphBuilder, p: f32, t0: f32, t1: f32) !void {
    try addConstPose(b, "pose_a", 0);
    try addConstPose(b, "pose_b", 10);
    try b.addNode("weight", builtins.CONSTANT_SCALAR_ID, &.{.{ .name = "value", .value = .{ .scalar = p } }});
    try b.addNode("space", builtins.BLEND_SPACE_1D_ID, &.{
        .{ .name = "t0", .value = .{ .scalar = t0 } },
        .{ .name = "t1", .value = .{ .scalar = t1 } },
    });
    try b.addNode("result", builtins.OUTPUT_ID, &.{});
    try b.connect("pose_a", "out", "space", "a");
    try b.connect("pose_b", "out", "space", "b");
    try b.connect("weight", "out", "space", "p");
    try b.connect("space", "out", "result", "in");
    try b.setOutput("result");
}

/// Evaluates the blend space graph of `buildBlendSpaceGraph` once and returns its output pose.
fn evaluateBlendSpace(p: f32, t0: f32, t1: f32) !animation.BonePose {
    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendSpaceGraph(&b, p, t0, t1);
    var asset = b.finish();
    defer asset.deinit();
    return (try evaluateOnce(&asset)).pose;
}

test "BlendSpace1D weight is 0 at t0, 1 at t1, one half at the midpoint, and clamps outside the interval" {
    // Thresholds 2 and 6: the weight of pose b is (p - 2) / 4, so the output translation x is 10 * weight.
    try expectSameBonePose(poseAt(0), try evaluateBlendSpace(2, 2, 6));
    try expectSameBonePose(poseAt(10), try evaluateBlendSpace(6, 2, 6));
    try expectNearBonePose(poseAt(5), try evaluateBlendSpace(4, 2, 6));
    try expectNearBonePose(poseAt(2.5), try evaluateBlendSpace(3, 2, 6));
    try expectNearBonePose(poseAt(5), try evaluateBlendSpace(0, -1, 1));
    // Below t0 the weight clamps to 0 (pose a), above t1 to 1 (pose b).
    try expectSameBonePose(poseAt(0), try evaluateBlendSpace(-100, 2, 6));
    try expectSameBonePose(poseAt(10), try evaluateBlendSpace(100, 2, 6));
}

test "BlendSpace1D with a degenerate interval returns pose a for every parameter, and a NaN parameter gives pose a" {
    for ([_]f32{ -5, 3, 4, 100 }) |p| {
        try expectSameBonePose(poseAt(0), try evaluateBlendSpace(p, 3, 3));
    }
    try expectSameBonePose(poseAt(0), try evaluateBlendSpace(std.math.nan(f32), 2, 6));
}

test "BlendSpace1D rejects unsorted and non-finite thresholds at compile time, and accepts equal ones" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var unsorted = animation.GraphBuilder.init(testing.allocator);
    defer unsorted.deinit();
    try buildBlendSpaceGraph(&unsorted, 0, 6, 2);
    var asset = unsorted.finish();
    defer asset.deinit();
    var diagnostics: animation.graph.Diagnostics = .{};
    try testing.expectError(error.UnsortedThresholds, animation.compileGraph(testing.allocator, &registry, &asset, &diagnostics));
    try testing.expectEqualStrings("space", diagnostics.node);

    // A NaN threshold, or a span that is infinite, cannot give a finite weight.
    var nan_threshold = animation.GraphBuilder.init(testing.allocator);
    defer nan_threshold.deinit();
    try buildBlendSpaceGraph(&nan_threshold, 0, std.math.nan(f32), 2);
    var asset_nan = nan_threshold.finish();
    defer asset_nan.deinit();
    try testing.expectError(error.InvalidParamValue, animation.compileGraph(testing.allocator, &registry, &asset_nan, null));

    var infinite_span = animation.GraphBuilder.init(testing.allocator);
    defer infinite_span.deinit();
    try buildBlendSpaceGraph(&infinite_span, 0, -std.math.inf(f32), 2);
    var asset_inf = infinite_span.finish();
    defer asset_inf.deinit();
    try testing.expectError(error.InvalidParamValue, animation.compileGraph(testing.allocator, &registry, &asset_inf, null));

    // Equal thresholds are a valid degenerate interval.
    var equal = animation.GraphBuilder.init(testing.allocator);
    defer equal.deinit();
    try buildBlendSpaceGraph(&equal, 0, 3, 3);
    var asset_equal = equal.finish();
    defer asset_equal.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, &asset_equal, null);
    plan.deinit();
}

test "BlendSpace1D steady state: evaluation allocates nothing after warm-up" {
    var registry = try builtinRegistry();
    defer registry.deinit();

    var b = animation.GraphBuilder.init(testing.allocator);
    defer b.deinit();
    try buildBlendSpaceGraph(&b, 0.25, 0, 1);
    var asset = b.finish();
    defer asset.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, &asset, null);
    defer plan.deinit();

    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var eval = animation.GraphEvaluator.init(failing.allocator());
    defer eval.deinit();
    try eval.prepare(&plan);
    // Warm-up: the first evaluation may not allocate; every later evaluation must reuse the slots.
    _ = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, 0.0);
    const allocations_after_warmup = failing.alloc_index;
    for (0..1000) |frame| {
        const time_s: f64 = @as(f64, @floatFromInt(frame)) / 60.0;
        const value = try eval.evaluate(&plan, &.{}, 1.0 / 60.0, time_s);
        try testing.expectApproxEqAbs(@as(f32, 2.5), value.pose.translation[0], 1e-5);
    }
    try testing.expectEqual(allocations_after_warmup, failing.alloc_index);
}

/// Parameter validator for the custom-node test: accepts only a non-negative scalar (a NaN is rejected too).
fn requireNonNegative(params: []const animation.graph.ParamValue) animation.node_registry.ValidateError!void {
    const v = switch (params[0]) {
        .scalar => |x| x,
        else => return error.InvalidParamValue,
    };
    if (!(v >= 0)) return error.InvalidParamValue;
}

test "a custom node's parameter validator runs at compile time and its error names the node" {
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();
    try builtins.registerBuiltins(&registry);
    _ = try registry.register(.{
        .id = "test.amplify",
        .output = .{ .name = "out", .pin_type = .pose },
        .params = &.{.{ .name = "amount", .kind = .scalar, .default = .{ .scalar = 1 } }},
        .evaluate = dummyEvaluate,
        .validate = requireNonNegative,
    });

    var negative = animation.GraphBuilder.init(testing.allocator);
    defer negative.deinit();
    try negative.addNode("amp", "test.amplify", &.{.{ .name = "amount", .value = .{ .scalar = -1 } }});
    try negative.addNode("result", builtins.OUTPUT_ID, &.{});
    try negative.connect("amp", "out", "result", "in");
    try negative.setOutput("result");
    var asset = negative.finish();
    defer asset.deinit();
    var diagnostics: animation.graph.Diagnostics = .{};
    try testing.expectError(error.InvalidParamValue, animation.compileGraph(testing.allocator, &registry, &asset, &diagnostics));
    try testing.expectEqualStrings("amp", diagnostics.node);

    // The default value passes the validator, so the same graph without the override compiles.
    var accepted = animation.GraphBuilder.init(testing.allocator);
    defer accepted.deinit();
    try accepted.addNode("amp", "test.amplify", &.{});
    try accepted.addNode("result", builtins.OUTPUT_ID, &.{});
    try accepted.connect("amp", "out", "result", "in");
    try accepted.setOutput("result");
    var accepted_asset = accepted.finish();
    defer accepted_asset.deinit();
    var plan = try animation.compileGraph(testing.allocator, &registry, &accepted_asset, null);
    plan.deinit();
}

fn rawImport(allocator: std.mem.Allocator, _: []const u8, raw: []const u8) !assets.AssetArtifact {
    return .{
        .kind = try allocator.dupe(u8, "test/raw"),
        .bytes = try allocator.dupe(u8, raw),
    };
}

fn decodeHandClip(allocator: std.mem.Allocator, _: []const u8) anyerror!Clip {
    var clip = try Clip.init(allocator, 2.0, "anim://hand");
    errdefer clip.deinit();
    try clip.addVec3Track(animation.targetIdFromName("Hand"), .translation, &.{ 0.0, 2.0 }, &.{ .{ 0, 0, 0 }, .{ 4, 0, 0 } }, .linear);
    return clip;
}

fn destroyHandClip(_: std.mem.Allocator, clip: *Clip) void {
    clip.deinit();
}

test "a revoked node id can be registered again as a new generation" {
    const first = try animation.NodeLifetime.create(testing.allocator);
    defer first.release();
    const second = try animation.NodeLifetime.create(testing.allocator);
    defer second.release();
    var registry = animation.NodeRegistry.init(testing.allocator);
    defer registry.deinit();

    const old = try registry.register(.{ .id = "game.reload", .lifetime = first, .evaluate = dummyEvaluate });
    try testing.expectError(error.DuplicateNodeType, registry.register(.{ .id = "game.reload", .lifetime = second, .evaluate = dummyEvaluate }));
    first.revoke();
    const new = try registry.register(.{ .id = "game.reload", .lifetime = second, .evaluate = dummyEvaluate });
    try testing.expect(new != old);
    try testing.expectEqual(@as(?u32, new), registry.find("game.reload"));
}

const CountingState = struct {
    var fail = false;
    var seen: u8 = 0;

    fn count(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
        ctx.node_state[0] += 1;
        seen = ctx.node_state[0];
        return .{ .pose = poseAt(0) };
    }

    fn maybeFail(_: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
        if (fail) return error.InvalidParamValue;
        return .{ .pose = poseAt(0) };
    }
};

test "node state is restored when a later node fails" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(.{ .id = "test.count", .state_size = 1, .output = .{ .name = "out", .pin_type = .pose }, .evaluate = CountingState.count });
    _ = try registry.register(.{
        .id = "test.fail",
        .inputs = &.{.{ .name = "in", .pin_type = .pose }},
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = CountingState.maybeFail,
    });
    var builder = animation.GraphBuilder.init(testing.allocator);
    defer builder.deinit();
    try builder.addNode("count", "test.count", &.{});
    try builder.addNode("fail", "test.fail", &.{});
    try builder.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder.connect("count", "out", "fail", "in");
    try builder.connect("fail", "out", "result", "in");
    try builder.setOutput("result");
    var asset = builder.finish();
    defer asset.deinit();
    var service = assets.AssetService.init(testing.allocator);
    defer service.deinit();
    var instance = try animation.GraphInstance.init(testing.allocator, &service, owner, try animation.compileGraph(testing.allocator, &registry, &asset, null));
    defer _ = instance.deinit();

    CountingState.fail = true;
    try testing.expectError(error.InvalidParamValue, instance.evaluate(0.1));
    CountingState.fail = false;
    _ = try instance.evaluate(0.1);
    try testing.expectEqual(@as(u8, 1), CountingState.seen);
}

const PersistentState = struct {
    fn countPose(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
        ctx.node_state[0] += 1;
        return .{ .pose = poseAt(@floatFromInt(ctx.node_state[0])) };
    }

    fn countBigPose(ctx: *const animation.node_registry.NodeContext) animation.node_registry.NodeError!?animation.graph.PinValue {
        ctx.node_state[ctx.node_state.len - 1] += 1;
        return .{ .pose = poseAt(@floatFromInt(ctx.node_state[ctx.node_state.len - 1])) };
    }
};

test "ZG-005 GraphEvaluator rejects plans requiring more node state than prepared" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(.{
        .id = "test.persistent_count",
        .state_size = 1,
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = PersistentState.countPose,
    });

    var builder_a = animation.GraphBuilder.init(testing.allocator);
    defer builder_a.deinit();
    try addConstPose(&builder_a, "pose", 1);
    try builder_a.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder_a.connect("pose", "out", "result", "in");
    try builder_a.setOutput("result");
    var asset_a = builder_a.finish();
    defer asset_a.deinit();
    var plan_a = try animation.compileGraph(testing.allocator, &registry, &asset_a, null);
    defer plan_a.deinit();

    var builder_b = animation.GraphBuilder.init(testing.allocator);
    defer builder_b.deinit();
    try builder_b.addNode("stateful", "test.persistent_count", &.{});
    try builder_b.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder_b.connect("stateful", "out", "result", "in");
    try builder_b.setOutput("result");
    var asset_b = builder_b.finish();
    defer asset_b.deinit();
    var plan_b = try animation.compileGraph(testing.allocator, &registry, &asset_b, null);
    defer plan_b.deinit();

    try testing.expectEqual(plan_a.slot_count, plan_b.slot_count);
    try testing.expectEqual(@as(u32, 0), plan_a.state_bytes);
    try testing.expect(plan_b.state_bytes > 0);

    var eval = animation.GraphEvaluator.init(testing.allocator);
    defer eval.deinit();
    try eval.prepare(&plan_a);
    try testing.expectError(error.PlanNotPrepared, eval.evaluate(&plan_b, &.{}, 0.1, 0.1));
    try testing.expectApproxEqAbs(@as(f32, 1), (try eval.evaluate(&plan_a, &.{}, 0.1, 0.1)).pose.translation[0], 0.0001);
}

test "ZG-005 GraphEvaluator.prepare is transactional on OOM and keeps previously prepared plan and state" {
    var registry = try builtinRegistry();
    defer registry.deinit();
    _ = try registry.register(.{
        .id = "test.small_state",
        .state_size = 1,
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = PersistentState.countPose,
    });
    _ = try registry.register(.{
        .id = "test.big_state",
        .state_size = 64,
        .output = .{ .name = "out", .pin_type = .pose },
        .evaluate = PersistentState.countBigPose,
    });

    var builder_a = animation.GraphBuilder.init(testing.allocator);
    defer builder_a.deinit();
    try builder_a.addNode("small", "test.small_state", &.{});
    try builder_a.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder_a.connect("small", "out", "result", "in");
    try builder_a.setOutput("result");
    var asset_a = builder_a.finish();
    defer asset_a.deinit();
    var plan_a = try animation.compileGraph(testing.allocator, &registry, &asset_a, null);
    defer plan_a.deinit();

    var builder_b = animation.GraphBuilder.init(testing.allocator);
    defer builder_b.deinit();
    try builder_b.addNode("big", "test.big_state", &.{});
    try addConstPose(&builder_b, "p1", 2);
    try addConstPose(&builder_b, "p2", 3);
    try builder_b.addNode("b1", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.5 } }});
    try builder_b.addNode("b2", builtins.BLEND_ID, &.{.{ .name = "default_weight", .value = .{ .scalar = 0.5 } }});
    try builder_b.addNode("result", builtins.OUTPUT_ID, &.{});
    try builder_b.connect("big", "out", "b1", "a");
    try builder_b.connect("p1", "out", "b1", "b");
    try builder_b.connect("b1", "out", "b2", "a");
    try builder_b.connect("p2", "out", "b2", "b");
    try builder_b.connect("b2", "out", "result", "in");
    try builder_b.setOutput("result");
    var asset_b = builder_b.finish();
    defer asset_b.deinit();
    var plan_b = try animation.compileGraph(testing.allocator, &registry, &asset_b, null);
    defer plan_b.deinit();

    try testing.expect(plan_b.slot_count > plan_a.slot_count);
    try testing.expect(plan_b.state_bytes > plan_a.state_bytes);

    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = std.math.maxInt(usize) });
    var eval = animation.GraphEvaluator.init(failing.allocator());
    defer eval.deinit();
    try eval.prepare(&plan_a);

    var expected_count: f32 = 1;
    try testing.expectApproxEqAbs(expected_count, (try eval.evaluate(&plan_a, &.{}, 0.1, 0.1)).pose.translation[0], 0.0001);

    var saw_oom = false;
    var completed = false;
    var fail_offset: usize = 0;
    while (fail_offset < 16 and !completed) : (fail_offset += 1) {
        failing.fail_index = failing.alloc_index + fail_offset;
        if (eval.prepare(&plan_b)) |_| {
            completed = true;
        } else |err| {
            failing.fail_index = std.math.maxInt(usize);
            try testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            expected_count += 1;
            try testing.expectApproxEqAbs(expected_count, (try eval.evaluate(&plan_a, &.{}, 0.1, 0.1)).pose.translation[0], 0.0001);
        }
    }
    try testing.expect(saw_oom);
    try testing.expect(completed);
    try testing.expectApproxEqAbs(@as(f32, 2.25), (try eval.evaluate(&plan_b, &.{}, 0.1, 0.1)).pose.translation[0], 0.0001);
}
