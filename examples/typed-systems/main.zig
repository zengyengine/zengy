//! Headless typed-systems example (milestone A02).
//!
//! Each system declares what it needs in its signature, and the scheduler derives its access from
//! that signature. The pipeline per frame:
//! 1. `spawnPickups` queues three entities through `Commands` at startup;
//! 2. `integrate` moves them with a `Query` that writes `Position` and reads `Velocity`;
//! 3. `collectPickups` writes a `Pickup` message for each entity that reached the goal, then
//!    despawns it through `Commands`;
//! 4. `scorePickups` reads the messages with a `MessageReader`, adds an optional bonus, and keeps a
//!    per-instance `Local` frame count.
//!
//! Run with `zig build run-typed-systems`. It needs no window or GPU.

const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Position = struct { x: f32 = 0 };
const Velocity = struct { x: f32 = 0 };
const Step = struct { dt: f32 = 0.5 };
const Goal = struct { x: f32 = 3 };
const Pickup = struct { points: u32 = 1 };
const Bonus = struct { points: u32 = 0 };
const TimerExpired = struct {};
const Score = struct { points: u32 = 0, pickups: u32 = 0, timer_events: u32 = 0, frames: u32 = 0 };
const Tally = struct { frames: u32 = 0 };

/// Horizontal speeds of the three pickups. Their arrival frames differ: 6, 3 and 2 at `dt` 0.5.
const pickup_speeds = [_]f32{ 1, 2, 4 };

fn spawnPickups(commands: sp.Commands) !void {
    for (pickup_speeds) |speed| {
        const entity = try commands.spawn();
        try commands.set(entity, Position, .{});
        try commands.set(entity, Velocity, .{ .x = speed });
    }
}

fn integrate(step: sp.Res(Step), query: *sp.Query(.{ .read = .{Velocity}, .write = .{Position} })) !void {
    while (query.next()) |row| {
        const position = row.write(Position);
        position.x += row.read(Velocity).x * step.get().dt;
    }
}

fn collectPickups(
    query: *sp.Query(.{ .read = .{Position} }),
    goal: sp.Res(Goal),
    pickups: sp.MessageWriter(Pickup),
    commands: sp.Commands,
) !void {
    while (query.next()) |row| {
        if (row.read(Position).x < goal.get().x) continue;
        try pickups.write(.{});
        try commands.despawn(row.entity);
    }
}

fn scorePickups(
    reader: sp.MessageReader(Pickup),
    timer_events: sp.MessageReader(TimerExpired),
    tally: sp.Local(Tally),
    score: sp.ResMut(Score),
    bonus: sp.OptionalRes(Bonus),
) void {
    tally.get().frames += 1;
    score.get().frames = tally.get().frames;
    const extra: u32 = if (bonus.get()) |b| b.points else 0;
    while (reader.next()) |pickup| {
        score.get().points += pickup.points + extra;
        score.get().pickups += 1;
    }
    while (timer_events.next()) |_| score.get().timer_events += 1;
}

/// Advances the timer from the app clock and publishes its expiration through the typed message channel.
fn tickTimer(
    time: sp.Res(engine.Time),
    timer: sp.ResMut(engine.Timer),
    events: sp.MessageWriter(TimerExpired),
) !void {
    timer.get().tick(time.get().delta_s);
    if (timer.get().justFinished()) try events.write(.{});
}

/// Totals read back after the simulation, so `main` and the tests check the same values.
pub const Summary = struct {
    frames: u32,
    pickups: u32,
    points: u32,
    timer_events: u32,
    live_entities: usize,
};

/// Builds the example app. The bonus resource is inserted only when `bonus` is non-zero, which
/// shows the optional read falling back to zero.
pub fn buildApp(app: *engine.App, bonus: u32) !void {
    try app.addMessageChannel(Pickup);
    try app.addMessageChannel(TimerExpired);
    try app.resources.insert(Step, .{});
    try app.resources.insert(Goal, .{});
    try app.resources.insert(Score, .{});
    try app.resources.insert(engine.Timer, engine.Timer.init(0.03, .once));
    if (bonus > 0) try app.resources.insert(Bonus, .{ .points = bonus });
    try app.addTypedSystem(.{ .name = "example.spawn", .stage = .startup }, spawnPickups);
    try app.addTypedSystem(.{ .name = "example.integrate" }, integrate);
    // Collection reads the positions that integration wrote, and scoring reads the messages that
    // collection wrote. Explicit ordering keeps the result independent of registration order.
    try app.addTypedSystem(.{ .name = "example.collect", .after = &.{"example.integrate"} }, collectPickups);
    try app.addTypedSystem(.{ .name = "example.timer" }, tickTimer);
    try app.addTypedSystem(.{ .name = "example.score", .after = &.{ "example.collect", "example.timer" } }, scorePickups);
}

/// Runs `frames` ticks of the example and returns its totals.
pub fn simulate(allocator: std.mem.Allocator, frames: usize, bonus: u32) !Summary {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try buildApp(&app, bonus);
    for (0..frames) |_| try app.tick(1.0 / 60.0);

    const score = app.resources.getConst(Score).?.*;
    return .{
        .frames = score.frames,
        .pickups = score.pickups,
        .points = score.points,
        .timer_events = score.timer_events,
        .live_entities = app.world.entity_count,
    };
}

pub fn main(init: std.process.Init) !void {
    const summary = try simulate(init.gpa, 8, 10);
    std.debug.print("frames={d} pickups={d} points={d} timer_events={d} live_entities={d}\n", .{
        summary.frames, summary.pickups, summary.points, summary.timer_events, summary.live_entities,
    });
    if (summary.pickups != 3 or summary.points != 33 or summary.timer_events != 1 or summary.live_entities != 0) {
        return error.UnexpectedTotals;
    }
}

test "every pickup is scored once, with the bonus, and collected entities are gone" {
    const summary = try simulate(std.testing.allocator, 8, 10);
    try std.testing.expectEqual(@as(u32, 8), summary.frames);
    try std.testing.expectEqual(@as(u32, 3), summary.pickups);
    try std.testing.expectEqual(@as(u32, 33), summary.points);
    try std.testing.expectEqual(@as(u32, 1), summary.timer_events);
    try std.testing.expectEqual(@as(usize, 0), summary.live_entities);
}

test "without a bonus resource the optional read contributes nothing" {
    const summary = try simulate(std.testing.allocator, 8, 0);
    try std.testing.expectEqual(@as(u32, 3), summary.points);
}
