//! Game State Machine & Run-Condition Helpers (`official.state`).
//!
//! Provides Bevy-inspired typed `StateMachine(StateEnum)`, `inState(...)`
//! run conditions for `Scheduler`, and deterministic `.pre_update` transitions
//! with `state.exited` / `state.entered` `EventBus` notifications.

const std = @import("std");
const engine = @import("engine");

/// Typed finite state machine resource for game/app flow (`Menu`, `Playing`, `Paused`, ...).
pub fn StateMachine(comptime StateEnum: type) type {
    return struct {
        const Self = @This();

        current: StateEnum,
        previous: ?StateEnum = null,
        pending: ?StateEnum = null,
        changed_this_frame: bool = false,
        guard: ?*const fn (?*anyopaque, StateEnum, StateEnum) bool = null,
        guard_ctx: ?*anyopaque = null,

        /// Initializes the state machine at `initial`.
        pub fn init(initial: StateEnum) Self {
            return .{ .current = initial };
        }

        /// Queues a transition to `next`, applied at the next `.pre_update` barrier.
        pub fn set(self: *Self, next: StateEnum) void {
            self.pending = next;
        }

        /// Installs an optional transition guard. A rejected transition is consumed and emits no events.
        pub fn setGuard(self: *Self, ctx: ?*anyopaque, guard: ?*const fn (?*anyopaque, StateEnum, StateEnum) bool) void {
            self.guard_ctx = ctx;
            self.guard = guard;
        }

        /// Returns `true` when `current == state`.
        pub fn is(self: *const Self, state: StateEnum) bool {
            return self.current == state;
        }

        /// Returns `true` during the frame in which `state` became active.
        pub fn justEntered(self: *const Self, state: StateEnum) bool {
            return self.changed_this_frame and self.current == state;
        }

        /// Returns `true` during the frame in which `state` was exited.
        pub fn justExited(self: *const Self, state: StateEnum) bool {
            return self.changed_this_frame and self.previous != null and self.previous.? == state;
        }

        /// Flushes any pending transition. Returns `true` if the active state changed.
        pub fn applyTransition(self: *Self) bool {
            self.changed_this_frame = false;
            const next = self.pending orelse return self.changed_this_frame;
            self.pending = null;
            if (next == self.current) return false;
            if (self.guard) |guard| if (!guard(self.guard_ctx, self.current, next)) return false;
            self.previous = self.current;
            self.current = next;
            self.changed_this_frame = true;
            return true;
        }
    };
}

/// Adds a transition-barrier system after the state flush and before fixed/gameplay updates.
pub fn addOnEnterSystem(app: *engine.App, comptime StateEnum: type, comptime expected: StateEnum, name: []const u8, run: *const fn (ctx: *engine.SystemContext) anyerror!void) !void {
    try app.addSystem(.{
        .name = name,
        .sets = &.{"state.enter." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.transition.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = run,
        .run_if = justEntered(StateEnum, expected),
    });
}

/// Adds a transition-barrier system after the state flush and before fixed/gameplay updates.
pub fn addOnExitSystem(app: *engine.App, comptime StateEnum: type, comptime expected: StateEnum, name: []const u8, run: *const fn (ctx: *engine.SystemContext) anyerror!void) !void {
    try app.addSystem(.{
        .name = name,
        .sets = &.{"state.exit." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = run,
        .run_if = justExited(StateEnum, expected),
    });
}

/// Returns a run condition that is true only for the frame entering `expected`.
pub fn justEntered(comptime StateEnum: type, comptime expected: StateEnum) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const sm = ctx.resources.getConst(StateMachine(StateEnum)) orelse return false;
            return sm.justEntered(expected);
        }
    }.check;
}

/// Returns a run condition that is true only for the frame exiting `expected`.
pub fn justExited(comptime StateEnum: type, comptime expected: StateEnum) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const sm = ctx.resources.getConst(StateMachine(StateEnum)) orelse return false;
            return sm.justExited(expected);
        }
    }.check;
}

/// Returns a run condition that matches one exact state transition.
pub fn justTransitioned(comptime StateEnum: type, comptime from: StateEnum, comptime to: StateEnum) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const sm = ctx.resources.getConst(StateMachine(StateEnum)) orelse return false;
            return sm.changed_this_frame and sm.previous != null and sm.previous.? == from and sm.current == to;
        }
    }.check;
}

fn hasTransition(comptime StateEnum: type) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const sm = ctx.resources.getConst(StateMachine(StateEnum)) orelse return false;
            return sm.changed_this_frame;
        }
    }.check;
}

/// Adds a system that runs once for the exact `from` to `to` transition.
pub fn addOnTransitionSystem(app: *engine.App, comptime StateEnum: type, comptime from: StateEnum, comptime to: StateEnum, name: []const u8, run: *const fn (ctx: *engine.SystemContext) anyerror!void) !void {
    try app.addSystem(.{
        .name = name,
        .sets = &.{"state.transition." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.exit.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = run,
        .run_if = justTransitioned(StateEnum, from, to),
    });
}

/// Component tag for entities that should despawn on entry to `expected`.
pub fn DespawnOnEnter(comptime StateEnum: type, comptime expected: StateEnum) type {
    return struct {
        pub const state_type = StateEnum;
        pub const expected_state = expected;
    };
}

/// Component tag for entities that should despawn on exit from `expected`.
pub fn DespawnOnExit(comptime StateEnum: type, comptime expected: StateEnum) type {
    return struct {
        pub const state_type = StateEnum;
        pub const expected_state = expected;
    };
}

/// Adds a deferred despawn system for entities carrying `DespawnOnEnter(StateEnum, expected)`.
pub fn addDespawnOnEnterSystem(app: *engine.App, comptime StateEnum: type, comptime expected: StateEnum, name: []const u8) !void {
    const Marker = DespawnOnEnter(StateEnum, expected);
    const run = struct {
        fn execute(ctx: *engine.SystemContext) !void {
            var query = try ctx.query(.{ .read = .{Marker} });
            defer query.deinit();
            while (query.next()) |row| try ctx.commands.despawn(row.entity);
        }
    }.execute;
    try app.addSystem(.{
        .name = name,
        .sets = &.{"state.enter." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.transition.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = run,
        .run_if = justEntered(StateEnum, expected),
    });
}

/// Adds a deferred despawn system for entities carrying `DespawnOnExit(StateEnum, expected)`.
pub fn addDespawnOnExitSystem(app: *engine.App, comptime StateEnum: type, comptime expected: StateEnum, name: []const u8) !void {
    const Marker = DespawnOnExit(StateEnum, expected);
    const run = struct {
        fn execute(ctx: *engine.SystemContext) !void {
            var query = try ctx.query(.{ .read = .{Marker} });
            defer query.deinit();
            while (query.next()) |row| try ctx.commands.despawn(row.entity);
        }
    }.execute;
    try app.addSystem(.{
        .name = name,
        .sets = &.{"state.exit." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = run,
        .run_if = justExited(StateEnum, expected),
    });
}

/// Independent typed child state that is active only under its selected parent state.
pub fn SubStateMachine(comptime ParentState: type, comptime ChildState: type) type {
    return struct {
        /// Parent state that activates this child machine.
        parent_state: ParentState,
        /// Current child state, retained while the parent is inactive.
        current: ChildState,
        /// Previous child state during a child transition or parent exit.
        previous: ?ChildState = null,
        /// Pending child transition; retained until the parent is active.
        pending: ?ChildState = null,
        /// True when this frame changed the child state or its active parent boundary.
        changed_this_frame: bool = false,
        /// Whether the configured parent state was active at the latest flush.
        parent_active: bool = false,
        /// Entry lifecycle flag for the latest flush.
        entered_this_frame: bool = false,
        /// Exit lifecycle flag for the latest flush.
        exited_this_frame: bool = false,

        pub fn init(parent_state: ParentState, initial: ChildState) @This() {
            return .{ .parent_state = parent_state, .current = initial };
        }

        pub fn set(self: *@This(), next: ChildState) void {
            self.pending = next;
        }

        /// Tests whether this child state belongs to the selected parent and is current.
        pub fn is(self: *const @This(), parent: ParentState, child: ChildState) bool {
            return self.parent_state == parent and self.current == child;
        }

        /// Returns true during the frame this child state becomes active.
        pub fn justEntered(self: *const @This(), child: ChildState) bool {
            return self.entered_this_frame and self.current == child;
        }

        /// Returns true during the frame this child state becomes inactive.
        pub fn justExited(self: *const @This(), child: ChildState) bool {
            return self.exited_this_frame and self.previous != null and self.previous.? == child;
        }

        /// Applies one queued child change when the configured parent is active.
        pub fn applyTransition(self: *@This(), parent_active: bool) bool {
            const was_parent_active = self.parent_active;
            self.changed_this_frame = false;
            self.entered_this_frame = false;
            self.exited_this_frame = false;
            if (self.parent_active != parent_active) {
                self.parent_active = parent_active;
                self.changed_this_frame = true;
                if (parent_active) {
                    self.previous = null;
                    self.entered_this_frame = true;
                } else {
                    self.previous = self.current;
                    self.exited_this_frame = true;
                }
            }
            if (!parent_active) return self.changed_this_frame;
            const next = self.pending orelse return self.changed_this_frame;
            self.pending = null;
            if (next == self.current) return self.changed_this_frame;
            self.previous = if (was_parent_active) self.current else null;
            self.current = next;
            self.changed_this_frame = true;
            self.entered_this_frame = true;
            self.exited_this_frame = was_parent_active;
            return self.changed_this_frame;
        }
    };
}

/// Registers a child state machine and advances it after the parent state flush.
pub fn registerSubState(app: *engine.App, comptime ParentState: type, comptime ChildState: type, parent_state: ParentState, initial: ChildState) !void {
    const Machine = SubStateMachine(ParentState, ChildState);
    if (!app.resources.contains(Machine)) try app.resources.insert(Machine, Machine.init(parent_state, initial));
    const run = struct {
        fn flush(ctx: *engine.SystemContext) !void {
            const parent = ctx.resources.getConst(StateMachine(ParentState)) orelse return;
            const child = ctx.resources.get(Machine) orelse return;
            if (child.applyTransition(parent.is(child.parent_state))) {
                if (child.exited_this_frame) if (child.previous) |previous| try ctx.events.post(.{ .name = "state.sub.exited", .payload = @tagName(previous) });
                if (child.entered_this_frame) try ctx.events.post(.{ .name = "state.sub.entered", .payload = @tagName(child.current) });
            }
        }
    }.flush;
    try app.addSystem(.{
        .name = "state.sub.flush." ++ @typeName(ParentState) ++ "." ++ @typeName(ChildState),
        .stage = .pre_update,
        .after = &.{"state.flush." ++ @typeName(ParentState)},
        .run = run,
    });
}

/// Run condition for the frame in which a child state becomes active.
pub fn justEnteredSubState(comptime ParentState: type, comptime ChildState: type, comptime parent_state: ParentState, comptime child_state: ChildState) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const child = ctx.resources.getConst(SubStateMachine(ParentState, ChildState)) orelse return false;
            return child.parent_state == parent_state and child.justEntered(child_state);
        }
    }.check;
}

/// Run condition for the frame in which a child state becomes inactive.
pub fn justExitedSubState(comptime ParentState: type, comptime ChildState: type, comptime parent_state: ParentState, comptime child_state: ChildState) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const child = ctx.resources.getConst(SubStateMachine(ParentState, ChildState)) orelse return false;
            return child.parent_state == parent_state and child.justExited(child_state);
        }
    }.check;
}

/// Run condition for a specific child state under its parent state.
pub fn inSubState(comptime ParentState: type, comptime ChildState: type, comptime parent_state: ParentState, comptime child_state: ChildState) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const parent = ctx.resources.getConst(StateMachine(ParentState)) orelse return false;
            const child = ctx.resources.getConst(SubStateMachine(ParentState, ChildState)) orelse return false;
            return parent.is(parent_state) and child.is(parent_state, child_state);
        }
    }.check;
}

/// Builds a run condition from a state derived from another resource instead of stored directly.
pub fn inComputedState(comptime StateEnum: type, comptime Source: type, comptime expected: StateEnum, comptime compute: fn (*const Source) StateEnum) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const source = ctx.resources.getConst(Source) orelse return false;
            return compute(source) == expected;
        }
    }.check;
}

/// Returns a `RunConditionFn` that evaluates to `true` only when `StateMachine(StateEnum).is(expected)`.
pub fn inState(comptime StateEnum: type, comptime expected: StateEnum) engine.RunConditionFn {
    return struct {
        fn check(ctx: *const engine.SystemContext) bool {
            const sm = ctx.resources.getConst(StateMachine(StateEnum)) orelse return false;
            return sm.is(expected);
        }
    }.check;
}

/// Registers `StateMachine(StateEnum)` as a resource and schedules its `.pre_update` transition system.
pub fn registerState(app: *engine.App, comptime StateEnum: type, initial: StateEnum) !void {
    if (!app.resources.contains(StateMachine(StateEnum))) {
        try app.resources.insert(StateMachine(StateEnum), StateMachine(StateEnum).init(initial));
    }
    const sys = struct {
        fn run(ctx: *engine.SystemContext) !void {
            const sm = ctx.resources.get(StateMachine(StateEnum)) orelse return;
            if (sm.applyTransition()) {
                if (sm.previous) |prev| {
                    try ctx.events.post(.{
                        .name = "state.exited",
                        .payload = @tagName(prev),
                    });
                }
                try ctx.events.post(.{
                    .name = "state.entered",
                    .payload = @tagName(sm.current),
                });
            }
        }
    }.run;
    try app.addSystem(.{
        .name = "state.flush." ++ @typeName(StateEnum),
        .sets = &.{"state.flush." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = sys,
    });
    const barrier = struct {
        fn run(ctx: *engine.SystemContext) !void {
            // Make structural changes from the preceding lifecycle phase visible to the next.
            try ctx.commands.apply(ctx.world, ctx.events);
        }
    }.run;
    const phase_marker = struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run;
    // Keep each callback set present even when the application registers no callback for it;
    // the following flush can then express a valid schedule dependency in every configuration.
    try app.addSystem(.{
        .name = "state.marker.exit." ++ @typeName(StateEnum),
        .sets = &.{"state.exit." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = phase_marker,
    });
    try app.addSystem(.{
        .name = "state.marker.transition." ++ @typeName(StateEnum),
        .sets = &.{"state.transition." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = phase_marker,
    });
    try app.addSystem(.{
        .name = "state.marker.enter." ++ @typeName(StateEnum),
        .sets = &.{"state.enter." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = phase_marker,
    });
    try app.addSystem(.{
        .name = "state.barrier.exit." ++ @typeName(StateEnum),
        .sets = &.{"state.exit.flush." ++ @typeName(StateEnum)},
        .after_sets = &.{"state.exit." ++ @typeName(StateEnum)},
        .stage = .pre_update,
        .run = barrier,
        .exclusive = true,
        .run_if = hasTransition(StateEnum),
    });
    try app.addSystem(.{
        .name = "state.barrier.transition." ++ @typeName(StateEnum),
        .sets = &.{"state.transition.flush." ++ @typeName(StateEnum)},
        .after_sets = &.{ "state.transition." ++ @typeName(StateEnum), "state.exit.flush." ++ @typeName(StateEnum) },
        .stage = .pre_update,
        .run = barrier,
        .exclusive = true,
        .run_if = hasTransition(StateEnum),
    });
    try app.addSystem(.{
        .name = "state.barrier.enter." ++ @typeName(StateEnum),
        .sets = &.{"state.enter.flush." ++ @typeName(StateEnum)},
        .after_sets = &.{ "state.enter." ++ @typeName(StateEnum), "state.transition.flush." ++ @typeName(StateEnum) },
        .stage = .pre_update,
        .run = barrier,
        .exclusive = true,
        .run_if = hasTransition(StateEnum),
    });
}

fn buildStateModule(_: *anyopaque) !void {}
fn startStateModule(_: *anyopaque) !void {}
fn stopStateModule(_: *anyopaque) void {}

/// Returns the `official.state` module providing `engine.state/1`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.state",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.state/1"},
        },
        .build = buildStateModule,
        .start = startStateModule,
        .stop = stopStateModule,
    };
}
