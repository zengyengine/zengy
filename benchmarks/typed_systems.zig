//! Typed system benchmarks (`benchmarks/typed_systems.zig`), run by `zig build run-bench`.
//!
//! 1. Dispatch cost per system call: no-op systems registered as raw `SystemContext` functions,
//!    as typed functions taking the context, as typed functions taking `Res`, and a two-parameter
//!    signature written directly or bundled in a `Group`.
//! 2. Query workload: the same integration written raw and typed over 10,000 entities.
//! 3. Parallel dispatch: four independent typed systems over 100,000 entities, serial vs workers.
//!
//! Figures are medians of several samples after a warm-up. They are local measurements, not
//! guarantees. The parallel check fails the run when serial and parallel results differ.

const std = @import("std");
const engine = @import("engine");
const sp = engine.system_params;

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 1, y: f32 = 2 };
const Counter = struct { value: u64 = 0 };
const W1 = struct { v: f32 = 1 };
const W2 = struct { v: f32 = 1 };
const W3 = struct { v: f32 = 1 };
const W4 = struct { v: f32 = 1 };

const dispatch_systems = 256;
const dispatch_ticks = 2_000;
const query_entities = 10_000;
const query_frames = 100;
const parallel_entities = 100_000;
const parallel_frames = 10;
const samples = 5;

const Variant = enum { raw, typed_context, typed_resource, typed_direct_pair, typed_group_pair };

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) i96 {
    const end = std.Io.Clock.now(.awake, io);
    return start.durationTo(end).nanoseconds;
}

fn nsToMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

/// Median of `values`, which is reordered in place.
fn median(values: []f64) f64 {
    std.mem.sort(f64, values, {}, std.sort.asc(f64));
    return values[values.len / 2];
}

fn rawNoop(_: *engine.SystemContext) !void {}

fn typedContextNoop(ctx: *engine.SystemContext) void {
    std.mem.doNotOptimizeAway(ctx);
}

fn typedResourceNoop(counter: sp.Res(Counter)) void {
    std.mem.doNotOptimizeAway(counter.get().value);
}

/// Two parameters written out in the signature.
fn typedDirectPair(counter: sp.Res(Counter), query: *sp.Query(.{ .write = .{Position} })) void {
    std.mem.doNotOptimizeAway(counter.get().value);
    _ = query.next();
}

/// The same two parameters bundled in a `Group`.
const PairGroup = engine.system_params.Group(struct {
    counter: sp.Res(Counter),
    query: sp.Query(.{ .write = .{Position} }),
});

fn typedGroupPair(group: *PairGroup) void {
    std.mem.doNotOptimizeAway(group.members.counter.get().value);
    _ = group.members.query.next();
}

/// Mean nanoseconds per system call with `dispatch_systems` no-op systems in `variant` style.
fn dispatchNsPerCall(allocator: std.mem.Allocator, io: std.Io, comptime variant: Variant) !f64 {
    // Unrolling 256 registrations with comptime names exceeds the default branch quota.
    @setEvalBranchQuota(100_000);
    var times: [samples]f64 = undefined;
    for (&times) |*slot| {
        var app = engine.App.init(allocator, .{});
        defer app.deinit();
        try app.resources.insert(Counter, .{});
        inline for (0..dispatch_systems) |i| {
            const name = comptime std.fmt.comptimePrint("bench.{s}.{d}", .{ @tagName(variant), i });
            switch (variant) {
                .raw => try app.addSystem(.{ .name = name, .run = rawNoop }),
                .typed_context => try app.addTypedSystem(.{ .name = name }, typedContextNoop),
                .typed_resource => try app.addTypedSystem(.{ .name = name }, typedResourceNoop),
                .typed_direct_pair => try app.addTypedSystem(.{ .name = name }, typedDirectPair),
                .typed_group_pair => try app.addTypedSystem(.{ .name = name }, typedGroupPair),
            }
        }
        try app.tick(1.0 / 60.0); // warm-up builds the schedule and plan
        const t0 = std.Io.Clock.now(.awake, io);
        for (0..dispatch_ticks) |_| try app.tick(1.0 / 60.0);
        const total: f64 = @floatFromInt(elapsedNs(io, t0));
        slot.* = total / @as(f64, dispatch_ticks * dispatch_systems);
    }
    return median(&times);
}

fn rawIntegrate(ctx: *engine.SystemContext) !void {
    var q = try ctx.query(.{ .write = .{Position}, .read = .{Velocity} });
    defer q.deinit();
    while (q.next()) |row| row.write(Position).x += row.read(Velocity).x;
}

fn typedIntegrate(query: *sp.Query(.{ .write = .{Position}, .read = .{Velocity} })) void {
    while (query.next()) |row| row.write(Position).x += row.read(Velocity).x;
}

/// Median milliseconds per frame of the integration system, written raw or typed.
fn queryMsPerFrame(allocator: std.mem.Allocator, io: std.Io, typed: bool) !f64 {
    var times: [samples]f64 = undefined;
    for (&times) |*slot| {
        var app = engine.App.init(allocator, .{});
        defer app.deinit();
        for (0..query_entities) |_| {
            const e = try app.world.spawn();
            try app.world.set(e, Position, .{});
            try app.world.set(e, Velocity, .{});
        }
        if (typed) {
            try app.addTypedSystem(.{ .name = "bench.typed_integrate" }, typedIntegrate);
        } else {
            try app.addSystem(.{ .name = "bench.raw_integrate", .run = rawIntegrate });
        }
        try app.tick(1.0 / 60.0);
        const t0 = std.Io.Clock.now(.awake, io);
        for (0..query_frames) |_| try app.tick(1.0 / 60.0);
        slot.* = nsToMs(elapsedNs(io, t0)) / query_frames;
    }
    return median(&times);
}

/// Compute-heavy typed system writing one component. The body is identical for every component.
fn Heavy(comptime C: type) type {
    return struct {
        fn run(query: *sp.Query(.{ .write = .{C} })) void {
            while (query.next()) |row| {
                const c = row.write(C);
                var x = c.v;
                for (0..32) |_| x = x * 1.0001 + 0.0001;
                c.v = x;
            }
        }
    };
}

fn sumComponent(app: *engine.App, comptime C: type) !f64 {
    var q = try app.world.query(.{ .read = .{C} });
    defer q.deinit();
    var sum: f64 = 0;
    while (q.next()) |row| sum += row.read(C).v;
    return sum;
}

const ParallelResult = struct {
    serial_ms: f64,
    parallel_ms: f64,
};

/// Runs the four typed systems serially and then with workers, checking that the results match.
fn parallelMsPerFrame(allocator: std.mem.Allocator, io: std.Io) !ParallelResult {
    var medians: [2]f64 = undefined;
    var checksums: [2]f64 = undefined;
    for (0..2) |mode| {
        var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
        defer threaded.deinit();
        var app = engine.App.init(allocator, .{});
        defer app.deinit();
        for (0..parallel_entities) |_| {
            const e = try app.world.spawn();
            try app.world.set(e, W1, .{});
            try app.world.set(e, W2, .{});
            try app.world.set(e, W3, .{});
            try app.world.set(e, W4, .{});
        }
        const aff: engine.scheduler.ThreadAffinity = if (mode == 1) .worker else .main;
        try app.addTypedSystem(.{ .name = "bench.w1", .thread_affinity = aff }, Heavy(W1).run);
        try app.addTypedSystem(.{ .name = "bench.w2", .thread_affinity = aff }, Heavy(W2).run);
        try app.addTypedSystem(.{ .name = "bench.w3", .thread_affinity = aff }, Heavy(W3).run);
        try app.addTypedSystem(.{ .name = "bench.w4", .thread_affinity = aff }, Heavy(W4).run);
        if (mode == 1) app.scheduler.setParallel(threaded.io());

        try app.tick(1.0 / 60.0); // warm-up builds the schedule and plan
        var frame_ms: [parallel_frames]f64 = undefined;
        for (&frame_ms) |*slot| {
            const t0 = std.Io.Clock.now(.awake, io);
            try app.tick(1.0 / 60.0);
            slot.* = nsToMs(elapsedNs(io, t0));
        }
        medians[mode] = median(&frame_ms);
        checksums[mode] = (try sumComponent(&app, W1)) + (try sumComponent(&app, W2)) +
            (try sumComponent(&app, W3)) + (try sumComponent(&app, W4));
    }
    if (checksums[0] != checksums[1]) return error.ParallelResultMismatch;
    return .{ .serial_ms = medians[0], .parallel_ms = medians[1] };
}

/// Prints the typed system benchmark figures.
pub fn run(allocator: std.mem.Allocator, io: std.Io) !void {
    const raw_dispatch = try dispatchNsPerCall(allocator, io, .raw);
    const ctx_dispatch = try dispatchNsPerCall(allocator, io, .typed_context);
    const res_dispatch = try dispatchNsPerCall(allocator, io, .typed_resource);
    std.debug.print(
        "13a. Dispatch per system call ({d} no-op systems): raw {d:.1} ns, typed context {d:.1} ns ({d:.2}x), typed Res {d:.1} ns ({d:.2}x)\n",
        .{ dispatch_systems, raw_dispatch, ctx_dispatch, ctx_dispatch / raw_dispatch, res_dispatch, res_dispatch / raw_dispatch },
    );

    const raw_query = try queryMsPerFrame(allocator, io, false);
    const typed_query = try queryMsPerFrame(allocator, io, true);
    std.debug.print(
        "13b. Query integration (10k entities): raw {d:.3} ms/frame, typed {d:.3} ms/frame ({d:.2}x)\n",
        .{ raw_query, typed_query, typed_query / raw_query },
    );

    const par = try parallelMsPerFrame(allocator, io);
    std.debug.print(
        "13c. Parallel typed systems (4 x 100k entities): serial {d:.2} ms/frame, parallel {d:.2} ms/frame ({d:.2}x), results match\n",
        .{ par.serial_ms, par.parallel_ms, par.serial_ms / par.parallel_ms },
    );

    const direct_pair = try dispatchNsPerCall(allocator, io, .typed_direct_pair);
    const group_pair = try dispatchNsPerCall(allocator, io, .typed_group_pair);
    std.debug.print(
        "13d. Dispatch per system call, two parameters ({d} no-op systems): direct {d:.1} ns, Group {d:.1} ns ({d:.2}x)\n",
        .{ dispatch_systems, direct_pair, group_pair, group_pair / direct_pair },
    );
}
