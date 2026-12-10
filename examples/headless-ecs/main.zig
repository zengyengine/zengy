//! Phase 1 Gate Example: Headless ECS Simulation (`examples/headless-ecs`).
//!
//! Demonstrates that `engine.App` compiles and runs 1,000 entities through a
//! `fixed_update` movement system and `EventBus` without loading any window,
//! GPU device, UI, or scripting runtime.
//!
//! The movement system is a typed system (A02): its signature declares the query and the fixed
//! timestep, so the scheduler derives its access without a manual `reads`/`writes` list.

const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Position = struct {
    x: f32 = 0,
    y: f32 = 0,
};

const Velocity = struct {
    x: f32 = 0,
    y: f32 = 0,
};

/// Number of entities `main` simulates.
const entity_count = 1000;

/// Moves every entity by its velocity for one fixed step. It writes `Position`, reads `Velocity`, and
/// reads the fixed timestep from the `Time` resource, which `App` keeps equal to the scheduler's `fixed_dt`.
fn movementSystem(time: sp.Res(engine.Time), query: *sp.Query(.{ .write = .{Position}, .read = .{Velocity} })) !void {
    const dt = time.get().fixed_delta_s;
    while (query.next()) |row| {
        const pos = row.write(Position);
        const vel = row.read(Velocity);
        pos.x += vel.x * dt;
        pos.y += vel.y * dt;
    }
}

/// The raw form of `movementSystem`, from before the typed migration. It is kept only so the test can
/// check that both registrations write the same positions.
fn rawMovementSystem(ctx: *engine.SystemContext) !void {
    const dt = ctx.fixedDeltaSeconds();
    var q = try ctx.query(.{ .write = .{Position}, .read = .{Velocity} });
    defer q.deinit();

    while (q.next()) |row| {
        const pos = row.write(Position);
        const vel = row.read(Velocity);
        pos.x += vel.x * dt;
        pos.y += vel.y * dt;
    }
}

fn onSimulationDone(_: ?*anyopaque, ev: engine.EventEnvelope) void {
    std.debug.print("[event] {s}: {s}\n", .{ ev.name, ev.payload });
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var app = engine.App.init(allocator, .{
        .fixed_dt = 1.0 / 60.0,
        .max_frames = 10,
    });
    defer app.deinit();

    _ = try app.registerComponent(Position);
    _ = try app.registerComponent(Velocity);

    _ = try app.events.subscribe(1, "sim.completed", onSimulationDone, null);

    // Spawn 1,000 entities without any window, GPU, or scripting VM.
    for (0..entity_count) |i| {
        const entity = try app.world.spawn();
        try app.world.set(entity, Position, .{ .x = @floatFromInt(i), .y = 0 });
        try app.world.set(entity, Velocity, .{ .x = 60.0, .y = 12.0 });
    }

    try app.addTypedSystem(.{
        .name = "movement",
        .stage = .fixed_update,
    }, movementSystem);

    try app.run();

    try app.events.post(.{
        .name = "sim.completed",
        .payload = "1000 entities simulated for 10 frames",
    });
    _ = app.events.drain();

    std.debug.print(
        "Headless ECS complete: entities={}, frames={}\n",
        .{ app.world.entity_count, app.diagnostics.frame_count },
    );
}

/// Which movement registration a simulation uses.
const Registration = enum { raw, typed };

/// Spawns `out.len` entities that start at `x = i` with velocity (60, 12), runs `steps` fixed steps with the
/// chosen registration, and copies the final positions into `out`.
fn simulate(allocator: std.mem.Allocator, registration: Registration, steps: usize, out: []Position) !void {
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    _ = try app.registerComponent(Position);
    _ = try app.registerComponent(Velocity);

    const handles = try allocator.alloc(engine.EntityHandle, out.len);
    defer allocator.free(handles);
    for (handles, 0..) |*handle, i| {
        handle.* = try app.world.spawn();
        try app.world.set(handle.*, Position, .{ .x = @floatFromInt(i), .y = 0 });
        try app.world.set(handle.*, Velocity, .{ .x = 60.0, .y = 12.0 });
    }

    switch (registration) {
        .raw => try app.addSystem(.{ .name = "movement", .stage = .fixed_update, .run = rawMovementSystem }),
        .typed => try app.addTypedSystem(.{ .name = "movement", .stage = .fixed_update }, movementSystem),
    }
    for (0..steps) |_| try app.tickFixed();

    for (handles, out) |handle, *slot| {
        slot.* = app.world.getConst(handle, Position).?.*;
    }
}

test "the typed movement system writes the same positions as the raw system" {
    const sample_count = 64;
    var raw: [sample_count]Position = undefined;
    var typed: [sample_count]Position = undefined;
    try simulate(std.testing.allocator, .raw, 10, &raw);
    try simulate(std.testing.allocator, .typed, 10, &typed);

    for (raw, typed) |r, t| {
        try std.testing.expectEqual(r.x, t.x);
        try std.testing.expectEqual(r.y, t.y);
    }
    // Known output: entity i starts at x = i and moves 60 units/s on x and 12 on y for 10 steps of 1/60 s.
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), typed[0].x, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 2.0), typed[0].y, 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 20.0), typed[10].x, 1e-3);
}
