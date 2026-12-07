//! Headless tests for `official.state` (`src/core/state`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const state = @import("state");

const GameState = enum {
    menu,
    playing,
    paused,
};

test "StateMachine transitions in pre_update, gates systems with inState, and emits events" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(state.module());
    try state.registerState(&app, GameState, .menu);

    const Counters = struct {
        menu_ticks: u32 = 0,
        play_ticks: u32 = 0,
        entered_playing: bool = false,
        exited_menu: bool = false,
    };
    try app.resources.insert(Counters, .{});

    const EventCatcher = struct {
        fn onEvent(raw: ?*anyopaque, env: engine.EventEnvelope) void {
            const c: *Counters = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, env.name, "state.exited") and std.mem.eql(u8, env.payload, "menu")) {
                c.exited_menu = true;
            } else if (std.mem.eql(u8, env.name, "state.entered") and std.mem.eql(u8, env.payload, "playing")) {
                c.entered_playing = true;
            }
        }
    };
    _ = try app.events.subscribe(1, "*", EventCatcher.onEvent, app.resources.get(Counters).?);

    const menu_sys = struct {
        fn run(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Counters).?.menu_ticks += 1;
        }
    }.run;
    const play_sys = struct {
        fn run(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Counters).?.play_ticks += 1;
        }
    }.run;

    try app.addSystem(.{ .name = "menu.tick", .run = menu_sys, .run_if = state.inState(GameState, .menu) });
    try app.addSystem(.{ .name = "play.tick", .run = play_sys, .run_if = state.inState(GameState, .playing) });

    try app.tick(1.0 / 60.0);
    const c = app.resources.getConst(Counters).?;
    try testing.expectEqual(@as(u32, 1), c.menu_ticks);
    try testing.expectEqual(@as(u32, 0), c.play_ticks);

    // Queue transition to .playing; applied in next .pre_update.
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), c.menu_ticks);
    try testing.expectEqual(@as(u32, 1), c.play_ticks);
    try testing.expect(c.exited_menu);
    try testing.expect(c.entered_playing);
    try testing.expect(app.resources.getConst(state.StateMachine(GameState)).?.justEntered(.playing));
    try testing.expect(app.resources.getConst(state.StateMachine(GameState)).?.justExited(.menu));
}

test "guarded transitions and on-enter/on-exit systems run at the state barrier" {
    const Lifecycle = struct { entered: u32 = 0, exited: u32 = 0 };
    const TransitionCount = struct { value: u32 = 0 };
    const Systems = struct {
        fn allow(_: ?*anyopaque, _: GameState, to: GameState) bool {
            return to != .paused;
        }
        fn enter(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Lifecycle).?.entered += 1;
        }
        fn exit(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Lifecycle).?.exited += 1;
        }
        fn transitioned(ctx: *engine.SystemContext) !void {
            ctx.resources.get(TransitionCount).?.value += 1;
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try app.resources.insert(Lifecycle, .{});
    try app.resources.insert(TransitionCount, .{});
    try state.addOnEnterSystem(&app, GameState, .playing, "test.on_enter_playing", Systems.enter);
    try state.addOnExitSystem(&app, GameState, .menu, "test.on_exit_menu", Systems.exit);
    try state.addOnTransitionSystem(&app, GameState, .menu, .playing, "test.on_transition_playing", Systems.transitioned);
    app.resources.get(state.StateMachine(GameState)).?.setGuard(null, Systems.allow);

    app.resources.get(state.StateMachine(GameState)).?.set(.paused);
    try app.tick(1.0 / 60.0);
    try testing.expect(app.resources.getConst(state.StateMachine(GameState)).?.is(.menu));
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Lifecycle).?.entered);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Lifecycle).?.exited);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(TransitionCount).?.value);
}

test "substates defer while inactive and transition under the active parent" {
    const ChildState = enum { idle, attacking };
    const ChildTicks = struct { attack: u32 = 0 };
    const run_attack = struct {
        fn run(ctx: *engine.SystemContext) !void {
            ctx.resources.get(ChildTicks).?.attack += 1;
        }
    }.run;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try state.registerSubState(&app, GameState, ChildState, .playing, .idle);
    try app.resources.insert(ChildTicks, .{});
    try app.addSystem(.{ .name = "test.child.attacking", .run = run_attack, .run_if = state.inSubState(GameState, ChildState, .playing, .attacking) });

    app.resources.get(state.SubStateMachine(GameState, ChildState)).?.set(.attacking);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 0), app.resources.getConst(ChildTicks).?.attack);
    try testing.expectEqual(ChildState.idle, app.resources.getConst(state.SubStateMachine(GameState, ChildState)).?.current);

    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(ChildState.attacking, app.resources.getConst(state.SubStateMachine(GameState, ChildState)).?.current);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(ChildTicks).?.attack);

    app.resources.get(state.StateMachine(GameState)).?.set(.menu);
    try app.tick(1.0 / 60.0);
    try testing.expect(app.resources.getConst(state.SubStateMachine(GameState, ChildState)).?.justExited(.attacking));
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expect(app.resources.getConst(state.SubStateMachine(GameState, ChildState)).?.justEntered(.attacking));
}

test "substate flush dependency works when registered before its parent state" {
    const ChildState = enum { idle, active };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerSubState(&app, GameState, ChildState, .playing, .idle);
    try state.registerState(&app, GameState, .menu);
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expect(app.resources.getConst(state.SubStateMachine(GameState, ChildState)).?.parent_active);
}

test "state callbacks form an ordered barrier before fixed and gameplay updates" {
    const Trace = struct { values: [5]u8 = .{ 0, 0, 0, 0, 0 }, len: usize = 0 };
    const Systems = struct {
        fn record(ctx: *engine.SystemContext, value: u8) void {
            const trace = ctx.resources.get(Trace).?;
            trace.values[trace.len] = value;
            trace.len += 1;
        }
        fn exited(ctx: *engine.SystemContext) !void {
            record(ctx, 1);
        }
        fn transitioned(ctx: *engine.SystemContext) !void {
            record(ctx, 2);
        }
        fn entered(ctx: *engine.SystemContext) !void {
            record(ctx, 3);
        }
        fn fixed(ctx: *engine.SystemContext) !void {
            record(ctx, 4);
        }
        fn gameplay(ctx: *engine.SystemContext) !void {
            record(ctx, 5);
        }
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try app.resources.insert(Trace, .{});
    try state.addOnExitSystem(&app, GameState, .menu, "test.barrier.exit", Systems.exited);
    try state.addOnTransitionSystem(&app, GameState, .menu, .playing, "test.barrier.transition", Systems.transitioned);
    try state.addOnEnterSystem(&app, GameState, .playing, "test.barrier.enter", Systems.entered);
    try app.addSystem(.{ .name = "test.barrier.fixed", .stage = .fixed_update, .run = Systems.fixed });
    try app.addSystem(.{ .name = "test.barrier.gameplay", .stage = .update, .run = Systems.gameplay });
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    const trace = app.resources.getConst(Trace).?;
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5 }, trace.values[0..trace.len]);
}

test "state lifecycle callbacks observe structural commands from the prior phase" {
    const Visibility = struct {
        entity: ?engine.EntityHandle = null,
        transition_saw_despawn: bool = false,
        enter_saw_despawn: bool = false,
    };
    const Systems = struct {
        fn exited(ctx: *engine.SystemContext) !void {
            try ctx.commands.despawn(ctx.resources.get(Visibility).?.entity.?);
        }
        fn transitioned(ctx: *engine.SystemContext) !void {
            const visibility = ctx.resources.get(Visibility).?;
            visibility.transition_saw_despawn = !ctx.world.isAlive(visibility.entity.?);
        }
        fn entered(ctx: *engine.SystemContext) !void {
            const visibility = ctx.resources.get(Visibility).?;
            visibility.enter_saw_despawn = !ctx.world.isAlive(visibility.entity.?);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try app.resources.insert(Visibility, .{});
    try state.addOnExitSystem(&app, GameState, .menu, "test.structural.exit", Systems.exited);
    try state.addOnTransitionSystem(&app, GameState, .menu, .playing, "test.structural.transition", Systems.transitioned);
    try state.addOnEnterSystem(&app, GameState, .playing, "test.structural.enter", Systems.entered);
    app.resources.get(Visibility).?.entity = try app.world.spawn();
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);

    try app.tick(1.0 / 60.0);

    const visibility = app.resources.getConst(Visibility).?;
    try testing.expect(visibility.transition_saw_despawn);
    try testing.expect(visibility.enter_saw_despawn);
}

test "state barriers do not flush unrelated pre-update commands without a transition" {
    const Observation = struct {
        entity: ?engine.EntityHandle = null,
        alive_during_pre_update: bool = false,
    };
    const Systems = struct {
        fn queue(ctx: *engine.SystemContext) !void {
            try ctx.commands.despawn(ctx.resources.get(Observation).?.entity.?);
        }
        fn observe(ctx: *engine.SystemContext) !void {
            const observation = ctx.resources.get(Observation).?;
            observation.alive_during_pre_update = ctx.world.isAlive(observation.entity.?);
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try app.resources.insert(Observation, .{});
    try app.addSystem(.{
        .name = "test.state.external_command",
        .stage = .pre_update,
        .after_sets = &.{"state.flush." ++ @typeName(GameState)},
        .run = Systems.queue,
    });
    try app.addSystem(.{
        .name = "test.state.external_observer",
        .stage = .pre_update,
        .after = &.{"test.state.external_command"},
        .after_sets = &.{"state.enter.flush." ++ @typeName(GameState)},
        .run = Systems.observe,
    });
    const entity = try app.world.spawn();
    app.resources.get(Observation).?.entity = entity;

    try app.tick(1.0 / 60.0);

    try testing.expect(app.resources.getConst(Observation).?.alive_during_pre_update);
    try testing.expect(!app.world.isAlive(entity));
}

test "state entry cleanup defers entity despawn to the command barrier" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try state.registerState(&app, GameState, .menu);
    try state.addDespawnOnEnterSystem(&app, GameState, .playing, "test.cleanup.enter_playing");
    try state.addDespawnOnExitSystem(&app, GameState, .menu, "test.cleanup.exit_menu");
    const entity = try app.world.spawn();
    try app.world.set(entity, state.DespawnOnEnter(GameState, .playing), .{});
    const exiting = try app.world.spawn();
    try app.world.set(exiting, state.DespawnOnExit(GameState, .menu), .{});
    app.resources.get(state.StateMachine(GameState)).?.set(.playing);
    try app.tick(1.0 / 60.0);
    try testing.expect(!app.world.isAlive(entity));
    try testing.expect(!app.world.isAlive(exiting));
}

test "computed state conditions derive state from an independent resource" {
    const Derived = struct {
        state: GameState,
        fn compute(self: *const @This()) GameState {
            return self.state;
        }
    };
    const Counter = struct { hits: u32 = 0 };
    const run = struct {
        fn execute(ctx: *engine.SystemContext) !void {
            ctx.resources.get(Counter).?.hits += 1;
        }
    }.execute;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(Derived, .{ .state = .playing });
    try app.resources.insert(Counter, .{});
    try app.addSystem(.{ .name = "test.computed.playing", .run = run, .run_if = state.inComputedState(GameState, Derived, .playing, Derived.compute) });
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(@as(u32, 1), app.resources.getConst(Counter).?.hits);
}
