//! Animation state machine definitions, validation, and deterministic runtime evaluation.

const std = @import("std");
const parameters = @import("parameters.zig");
const ParamValue = parameters.ParamValue;
const ParameterSet = parameters.ParameterSet;

/// Comparison operator used by `TransitionCondition`.
pub const ConditionOp = enum {
    eq,
    neq,
    gt,
    gte,
    lt,
    lte,
    is_true,
    is_false,
    triggered,
};

/// How transition conditions are combined. `.all` preserves the legacy AND semantics.
pub const ConditionMode = enum { all, any };

/// Single parameter condition gating a `StateTransition`.
pub const TransitionCondition = struct {
    param_id: u32,
    op: ConditionOp,
    threshold: ParamValue = .{ .bool_ = false },

    /// Evaluates this condition against `params` without mutating trigger state.
    pub fn evaluate(self: TransitionCondition, params: *const ParameterSet) bool {
        const val = params.getValue(self.param_id) orelse return false;
        return switch (self.op) {
            .is_true => switch (val) {
                .bool_ => |b| b,
                else => false,
            },
            .is_false => switch (val) {
                .bool_ => |b| !b,
                else => false,
            },
            .triggered => switch (val) {
                .trigger => |armed| armed,
                else => false,
            },
            .eq => compareValues(val, self.threshold) == .eq,
            .neq => blk: {
                const ord = compareValues(val, self.threshold) orelse break :blk false;
                break :blk ord != .eq;
            },
            .gt => compareValues(val, self.threshold) == .gt,
            .gte => blk: {
                const ord = compareValues(val, self.threshold) orelse break :blk false;
                break :blk ord == .gt or ord == .eq;
            },
            .lt => compareValues(val, self.threshold) == .lt,
            .lte => blk: {
                const ord = compareValues(val, self.threshold) orelse break :blk false;
                break :blk ord == .lt or ord == .eq;
            },
        };
    }
};

fn compareValues(a: ParamValue, b: ParamValue) ?std.math.Order {
    return switch (a) {
        .bool_ => |va| switch (b) {
            .bool_ => |vb| if (va == vb) .eq else if (va) .gt else .lt,
            else => null,
        },
        .float => |va| switch (b) {
            .float => |vb| if (va < vb) .lt else if (va > vb) .gt else .eq,
            else => null,
        },
        .int => |va| switch (b) {
            .int => |vb| std.math.order(va, vb),
            else => null,
        },
        .trigger => |va| switch (b) {
            .trigger => |vb| if (va == vb) .eq else if (va) .gt else .lt,
            else => null,
        },
    };
}

/// Outgoing state playback behavior during a transition.
pub const TransitionMode = enum {
    crossfade,
    frozen_pose,
};

/// Directed transition between animation states.
pub const StateTransition = struct {
    from_state: u32 = 0,
    to_state: u32,
    any_state: bool = false,
    priority: i32 = 0,
    /// Optional minimum state time (in seconds) required before this transition may fire.
    exit_time: ?f32 = null,
    /// Crossfade duration in seconds (`0.0` for immediate switch).
    duration_s: f32 = 0.0,
    /// Whether this transition may interrupt an already-active transition.
    can_interrupt: bool = true,
    /// How the outgoing state's pose and events behave during the transition.
    mode: TransitionMode = .crossfade,
    /// `.all` requires every listed condition; `.any` requires at least one.
    /// Empty condition lists retain legacy unconditional behavior in `.all` mode.
    condition_mode: ConditionMode = .all,
    conditions: []const TransitionCondition = &.{},
};

/// Playback source bound to an `AnimationState`.
pub const StateKind = union(enum) {
    clip: u64,
    blend_space_1d: u32,
    blend_space_2d: u32,
};

/// Single state in an `AnimationStateMachine`.
pub const AnimationState = struct {
    id: u32,
    name: []const u8,
    kind: StateKind,
    looping: bool = true,
    speed: f32 = 1.0,
};

/// Validation errors returned by `AnimationStateMachine.validate`.
pub const ValidationError = error{
    EmptyStateName,
    DuplicateStateId,
    InvalidInitialState,
    InvalidTransitionSource,
    InvalidTransitionTarget,
    NegativeDuration,
    NonFiniteValue,
    SelfTransition,
};

/// Immutable definition of an animation state machine.
pub const AnimationStateMachine = struct {
    states: []const AnimationState = &.{},
    transitions: []const StateTransition = &.{},
    initial_state_id: u32 = 0,

    /// Finds a state by `id`, or `null` if not present.
    pub fn findState(self: *const AnimationStateMachine, id: u32) ?*const AnimationState {
        for (self.states) |*s| {
            if (s.id == id) return s;
        }
        return null;
    }

    /// Validates that all states have non-empty unique IDs, `initial_state_id` exists,
    /// and all transition source/target state IDs are valid.
    pub fn validate(self: *const AnimationStateMachine) ValidationError!void {
        for (self.states, 0..) |s, i| {
            if (s.name.len == 0) return error.EmptyStateName;
            if (!std.math.isFinite(s.speed)) return error.NonFiniteValue;
            for (self.states[i + 1 ..]) |other| {
                if (other.id == s.id) return error.DuplicateStateId;
            }
        }
        if (self.findState(self.initial_state_id) == null) return error.InvalidInitialState;

        for (self.transitions) |tr| {
            if (!tr.any_state and self.findState(tr.from_state) == null) {
                return error.InvalidTransitionSource;
            }
            if (self.findState(tr.to_state) == null) {
                return error.InvalidTransitionTarget;
            }
            if (!tr.any_state and tr.from_state == tr.to_state) {
                return error.SelfTransition;
            }
            if (!std.math.isFinite(tr.duration_s)) return error.NonFiniteValue;
            if (tr.duration_s < 0.0) return error.NegativeDuration;
            if (tr.exit_time) |et| {
                if (!std.math.isFinite(et)) return error.NonFiniteValue;
                if (et < 0.0) return error.NegativeDuration;
            }
        }
    }
};

/// Time interval `[prev_time, curr_time]` stepped for a state during `StateMachineRuntime.step`.
pub const EventInterval = struct {
    state_id: u32,
    prev_time: f32,
    curr_time: f32,
    weight: f32 = 1.0,
};

/// Event intervals produced by a single `StateMachineRuntime.step` tick.
pub const StepResult = struct {
    outgoing_interval: ?EventInterval = null,
    active_interval: ?EventInterval = null,
    /// Exact transition chosen this step, including zero-duration changes.
    chosen_transition: ?ChosenTransition = null,
};

/// Details of the selected transition, captured before runtime state can clear it.
pub const ChosenTransition = struct {
    index: usize,
    duration_s: f32,
    mode: TransitionMode,
};

/// Mutable runtime execution state for an `AnimationStateMachine` (pure value type, zero heap allocations).
pub const StateMachineRuntime = struct {
    current_state: u32 = 0,
    /// Seconds played in `current_state`, scaled by the state's speed. Not wrapped by clip loops, so
    /// `StateTransition.exit_time` keeps comparing against the total time spent in the state.
    /// `step` accumulates in `state_time_exact` and stores the rounded value here; a value written
    /// directly to this field is picked up by the next `step`.
    state_time: f32 = 0.0,
    /// Double precision accumulator behind `state_time`. An f32 sum loses whole frames once the
    /// state has run for hours (at 2^18 s each 1/60 s step rounds to 1/32 s). Read it through
    /// `exactStateTime`, which ignores it when `state_time` was overwritten.
    state_time_exact: f64 = 0.0,
    prev_state: ?u32 = null,
    transition_elapsed: f32 = 0.0,
    transition_duration: f32 = 0.0,
    active_transition: ?usize = null,
    /// Preserved playback time of the exited state when a transition starts or interrupts.
    exit_pose_time: f32 = 0.0,
    /// Current playback time of the outgoing state during `.crossfade` transitions.
    prev_state_time: f32 = 0.0,
    /// Previous frame playback time of the outgoing state for exact event interval emission.
    prev_state_prev_time: f32 = 0.0,
    /// Outgoing playback mode of the active transition.
    transition_mode: TransitionMode = .crossfade,
    /// Preserved blend alpha at the moment an active transition was interrupted.
    interrupted_blend_alpha: f32 = 0.0,

    /// Initializes a runtime at `sm.initial_state_id`.
    pub fn init(sm: *const AnimationStateMachine) StateMachineRuntime {
        return .{ .current_state = sm.initial_state_id };
    }

    /// Returns the current state time in double precision. Falls back to `state_time` when that
    /// field was written directly since the last `step`.
    pub fn exactStateTime(self: *const StateMachineRuntime) f64 {
        const rounded: f32 = @floatCast(self.state_time_exact);
        return if (rounded == self.state_time) self.state_time_exact else self.state_time;
    }

    /// Returns the normalized transition blend factor in `[0, 1]` (`1.0` when no transition is active).
    pub fn transitionAlpha(self: *const StateMachineRuntime) f32 {
        if (self.active_transition == null or self.transition_duration <= 0.0) return 1.0;
        return std.math.clamp(self.transition_elapsed / self.transition_duration, 0.0, 1.0);
    }

    /// Advances the state machine by `dt` seconds, evaluating transitions by priority and `exit_time`.
    /// Trigger parameters are consumed only for the transition that is actually chosen.
    /// Returns `StepResult` containing event intervals for both outgoing and active states.
    pub fn step(
        self: *StateMachineRuntime,
        sm: *const AnimationStateMachine,
        params: *ParameterSet,
        dt: f32,
    ) StepResult {
        if (!std.math.isFinite(dt) or dt < 0.0) return .{};

        var result = StepResult{};

        if (self.active_transition != null) {
            self.prev_state_prev_time = self.prev_state_time;
            if (self.transition_mode == .crossfade) {
                const prev_speed: f32 = if (self.prev_state) |ps|
                    (if (sm.findState(ps)) |pst|
                        (if (std.math.isFinite(pst.speed)) pst.speed else 1.0)
                    else
                        1.0)
                else
                    1.0;
                self.prev_state_time += dt * prev_speed;
            }
        }

        const prev_active_state = self.current_state;
        const prev_active_time = self.state_time;
        const speed: f32 = if (sm.findState(self.current_state)) |st|
            (if (std.math.isFinite(st.speed)) st.speed else 1.0)
        else
            1.0;
        self.state_time_exact = self.exactStateTime() + @as(f64, dt) * @as(f64, speed);
        self.state_time = @floatCast(self.state_time_exact);
        const stepped_active_time = self.state_time;

        if (self.active_transition != null) {
            self.transition_elapsed += dt;
            if (self.transition_mode == .crossfade and dt > 0.0) {
                if (self.prev_state) |ps| {
                    result.outgoing_interval = .{
                        .state_id = ps,
                        .prev_time = self.prev_state_prev_time,
                        .curr_time = self.prev_state_time,
                        .weight = 1.0 - self.transitionAlpha(),
                    };
                }
            }
            if (self.transition_elapsed >= self.transition_duration) {
                self.active_transition = null;
                self.prev_state = null;
                self.transition_elapsed = 0.0;
                self.transition_duration = 0.0;
                self.interrupted_blend_alpha = 0.0;
                self.exit_pose_time = 0.0;
                self.prev_state_time = 0.0;
                self.prev_state_prev_time = 0.0;
            }
        }

        var best_idx: ?usize = null;
        var best_priority: i32 = std.math.minInt(i32);

        for (sm.transitions, 0..) |tr, idx| {
            if (!tr.any_state and tr.from_state != self.current_state) continue;
            if (tr.any_state and tr.to_state == self.current_state) continue;
            if (self.active_transition != null and !tr.can_interrupt) continue;
            if (tr.exit_time) |et| {
                if (self.state_time < et) continue;
            }

            if (!conditionsMet(tr, params)) continue;

            if (best_idx == null or tr.priority > best_priority) {
                best_idx = idx;
                best_priority = tr.priority;
            }
        }

        if (best_idx) |chosen_idx| {
            const tr = sm.transitions[chosen_idx];
            result.chosen_transition = .{
                .index = chosen_idx,
                .duration_s = if (std.math.isFinite(tr.duration_s) and tr.duration_s > 0.0) tr.duration_s else 0.0,
                .mode = tr.mode,
            };
            // Consume triggers ONLY for the chosen transition.
            for (tr.conditions) |cond| {
                if (cond.op == .triggered) {
                    _ = params.consumeTrigger(cond.param_id);
                }
            }

            // Preserve exit pose timing and blend factor if interrupting an active transition.
            self.interrupted_blend_alpha = if (self.active_transition != null) self.transitionAlpha() else 0.0;
            self.exit_pose_time = self.state_time;
            self.prev_state_time = self.state_time;
            self.prev_state_prev_time = self.state_time;
            self.transition_mode = tr.mode;

            const dur = if (std.math.isFinite(tr.duration_s) and tr.duration_s > 0.0) tr.duration_s else 0.0;
            if (dur > 0.0) {
                self.prev_state = self.current_state;
                self.active_transition = chosen_idx;
                self.transition_elapsed = 0.0;
                self.transition_duration = dur;
            } else {
                self.prev_state = null;
                self.active_transition = null;
                self.transition_elapsed = 0.0;
                self.transition_duration = 0.0;
            }

            self.current_state = tr.to_state;
            self.state_time = 0.0;
            self.state_time_exact = 0.0;

            if (dt > 0.0) {
                result.outgoing_interval = .{
                    .state_id = prev_active_state,
                    .prev_time = prev_active_time,
                    .curr_time = stepped_active_time,
                    .weight = if (dur > 0.0) 1.0 - self.transitionAlpha() else 1.0,
                };
            }
        } else if (dt > 0.0) {
            result.active_interval = .{
                .state_id = self.current_state,
                .prev_time = prev_active_time,
                .curr_time = stepped_active_time,
                .weight = self.transitionAlpha(),
            };
        }

        return result;
    }
};

fn conditionsMet(tr: StateTransition, params: *const ParameterSet) bool {
    switch (tr.condition_mode) {
        .all => {
            for (tr.conditions) |condition| {
                if (!condition.evaluate(params)) return false;
            }
            return true;
        },
        .any => {
            for (tr.conditions) |condition| {
                if (condition.evaluate(params)) return true;
            }
            return false;
        },
    }
}

test "any condition mode transitions on a match and consumes a matching trigger" {
    const defs = [_]parameters.ParameterDef{
        .{ .id = 1, .name = "grounded", .default_value = .{ .bool_ = false } },
        .{ .id = 2, .name = "jump", .default_value = .{ .trigger = false } },
    };
    var params = try ParameterSet.initFromDefs(&defs);
    try std.testing.expect(params.setTrigger(2));
    const conditions = [_]TransitionCondition{
        .{ .param_id = 1, .op = .is_true },
        .{ .param_id = 2, .op = .triggered },
    };
    const states = [_]AnimationState{
        .{ .id = 1, .name = "idle", .kind = .{ .clip = 1 } },
        .{ .id = 2, .name = "jump", .kind = .{ .clip = 2 } },
    };
    const transitions = [_]StateTransition{.{
        .from_state = 1,
        .to_state = 2,
        .condition_mode = .any,
        .conditions = &conditions,
    }};
    const machine = AnimationStateMachine{
        .states = &states,
        .transitions = &transitions,
        .initial_state_id = 1,
    };
    var runtime = StateMachineRuntime.init(&machine);
    _ = runtime.step(&machine, &params, 0);
    try std.testing.expectEqual(@as(u32, 2), runtime.current_state);
    try std.testing.expect(!params.isTriggered(2));
}
