//! Run condition combinators and common conditions (`core/schedule/conditions`).
//!
//! A run condition is a `RunConditionFn`: a plain function pointer that receives the system's
//! `SystemContext` and returns whether the system runs this step. Because the pointer carries no
//! captured state, every helper here builds a new condition at compile time:
//!
//! ```zig
//! const conditions = engine.conditions;
//! try app.addSystem(.{
//!     .name = "enemy.ai",
//!     .run = enemyAi,
//!     .run_if = conditions.all(.{
//!         state.inState(GameState, .playing),
//!         conditions.not(conditions.timePaused),
//!         conditions.anyWith(Enemy),
//!     }),
//! });
//! ```
//!
//! Evaluation contract:
//! - The scheduler evaluates a condition on the host thread before the system's run, also for systems
//!   that then run in a parallel batch. The context passed in has `tick` set to the current world tick
//!   and `query_since` set to the tick at which the system last ran or was skipped, so `.added`,
//!   `.changed` and removal checks see the same window the system itself would see.
//! - `all` and `any` evaluate their operands in order and stop at the first operand that decides the
//!   result (short-circuit). An operand that is not reached is not evaluated.
//! - Conditions should only read. They must not spawn, despawn, insert or remove components or
//!   resources; queue such work from a system instead.
//! - Helpers that need a resource or channel return `false` when it is absent, unless documented
//!   otherwise, so a condition never fails a frame.
//!
//! Conditions here are stateless. A condition that has to remember something between evaluations, such
//! as "only the first time", belongs in the system (`Local`) or in a resource that a system updates.

const std = @import("std");
const scheduler = @import("../scheduler.zig");
const world_mod = @import("../world.zig");
const messages_mod = @import("../messages.zig");
const time_mod = @import("../time.zig");

const SystemContext = scheduler.SystemContext;
/// Signature of a run condition; identical to `scheduler.RunConditionFn`.
pub const RunConditionFn = scheduler.RunConditionFn;

fn conditionList(comptime conds: anytype) []const RunConditionFn {
    const T = @TypeOf(conds);
    const info = @typeInfo(T);
    switch (info) {
        .@"struct" => |s| {
            if (!s.is_tuple) @compileError("conditions: expected a tuple of RunConditionFn, found " ++ @typeName(T));
            var list: [s.field_names.len]RunConditionFn = undefined;
            for (s.field_names, 0..) |name, i| list[i] = @field(conds, name);
            const frozen = list;
            return &frozen;
        },
        .pointer => {
            var list: [conds.len]RunConditionFn = undefined;
            for (conds, 0..) |cond, i| list[i] = cond;
            const frozen = list;
            return &frozen;
        },
        else => @compileError("conditions: expected a tuple or slice of RunConditionFn, found " ++ @typeName(T)),
    }
}

/// Condition that always allows the system to run.
pub fn always(_: *const SystemContext) bool {
    return true;
}

/// Condition that never allows the system to run.
pub fn never(_: *const SystemContext) bool {
    return false;
}

/// Returns a condition that is true when every condition in `conds` is true. `conds` is a tuple or
/// slice of `RunConditionFn`, evaluated in order; evaluation stops at the first false condition.
/// An empty list is true.
pub fn all(comptime conds: anytype) RunConditionFn {
    const list = comptime conditionList(conds);
    return struct {
        fn check(ctx: *const SystemContext) bool {
            inline for (list) |cond| {
                if (!cond(ctx)) return false;
            }
            return true;
        }
    }.check;
}

/// Returns a condition that is true when at least one condition in `conds` is true. `conds` is a tuple
/// or slice of `RunConditionFn`, evaluated in order; evaluation stops at the first true condition.
/// An empty list is false.
pub fn any(comptime conds: anytype) RunConditionFn {
    const list = comptime conditionList(conds);
    return struct {
        fn check(ctx: *const SystemContext) bool {
            inline for (list) |cond| {
                if (cond(ctx)) return true;
            }
            return false;
        }
    }.check;
}

/// Returns a condition that is true when `cond` is false.
pub fn not(comptime cond: RunConditionFn) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            return !cond(ctx);
        }
    }.check;
}

/// Returns a condition that is true when exactly one of `a` and `b` is true. Both are evaluated.
pub fn xor(comptime a: RunConditionFn, comptime b: RunConditionFn) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            return a(ctx) != b(ctx);
        }
    }.check;
}

/// Returns a condition that is true while the resource `T` is registered.
pub fn resourceExists(comptime T: type) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            return ctx.resources.contains(T);
        }
    }.check;
}

/// Returns a condition that is true when the resource `T` exists and equals `expected`, compared with
/// `std.meta.eql` (field by field; pointers and slices compare by address, not by contents).
pub fn resourceEquals(comptime T: type, comptime expected: T) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            const value = ctx.resources.getConst(T) orelse return false;
            return std.meta.eql(value.*, expected);
        }
    }.check;
}

/// Returns a condition that is true when the resource `T` exists and `predicate` returns true for it.
pub fn resourceMatches(comptime T: type, comptime predicate: fn (*const T) bool) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            const value = ctx.resources.getConst(T) orelse return false;
            return predicate(value);
        }
    }.check;
}

/// Returns a condition that is true when at least one visible entity has component `T`.
/// Entities hidden behind an inactive `VisibilityGate` are not counted, as in any query.
pub fn anyWith(comptime T: type) RunConditionFn {
    return queryHasRow(.{ .read = .{T} });
}

/// Returns a condition that is true when component `T` was added to a visible entity since the system
/// last ran or was skipped. `T` must have change tracking enabled (`World.enableChangeTracking`);
/// otherwise the condition is false.
pub fn anyAdded(comptime T: type) RunConditionFn {
    return queryHasRow(.{ .read = .{T}, .added = .{T} });
}

/// Returns a condition that is true when component `T` was added or written on a visible entity since
/// the system last ran or was skipped. `T` must have change tracking enabled
/// (`World.enableChangeTracking`); otherwise the condition is false.
pub fn anyChanged(comptime T: type) RunConditionFn {
    return queryHasRow(.{ .read = .{T}, .changed = .{T} });
}

/// Returns a condition that is true when component `T` was removed from an entity, or an entity with
/// `T` was despawned, since the system last ran or was skipped. Removals are logged only for components
/// with change tracking enabled (`World.enableChangeTracking`); otherwise the condition is false.
pub fn anyRemoved(comptime T: type) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            var it = ctx.removedSince(T);
            return it.next() != null;
        }
    }.check;
}

/// Returns a condition that is true when a message of type `T` was written to its channel in the
/// current frame before the condition is evaluated. Messages from the previous frame, which readers can
/// still receive, do not count. False when the channel is not registered (`App.addMessageChannel`).
pub fn messageWritten(comptime T: type) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            const channel = ctx.resources.getConst(messages_mod.Messages(T)) orelse return false;
            return channel.next_id > channel.frame_start;
        }
    }.check;
}

/// True while the app's `Time` resource is paused. False when `Time` is not registered.
pub fn timePaused(ctx: *const SystemContext) bool {
    const time = ctx.resources.getConst(time_mod.Time) orelse return false;
    return time.paused;
}

fn queryHasRow(comptime spec: anytype) RunConditionFn {
    return struct {
        fn check(ctx: *const SystemContext) bool {
            // A missing pool yields an empty query; an untracked `.added`/`.changed` type fails to
            // open, which reads as "nothing matched" rather than failing the frame.
            var q = openQuery(spec, ctx) catch return false;
            defer q.deinit();
            return q.next() != null;
        }
    }.check;
}

fn openQuery(comptime spec: anytype, ctx: *const SystemContext) !world_mod.Query(spec) {
    // Same window as `SystemContext.query`: inside a scheduled evaluation `tick != 0`.
    if (ctx.tick != 0) return world_mod.Query(spec).initWith(ctx.world, ctx.query_since, ctx.tick);
    return ctx.world.query(spec);
}
