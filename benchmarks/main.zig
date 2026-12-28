//! Engine Microbenchmark Suite (`benchmarks/main.zig`).
//!
//! Measures representative hot-path workloads (Phase C):
//! 1. `World.spawn` + `World.set` (10,000 entities)
//! 2. `World.query` iteration (10,000 entities x 100 frames = 1M updates)
//! 3. `EventBus.post` + `EventBus.drain` (10,000 events)
//! 4. `UiTree.layoutTree` + `UiTree.paint` (1,000 nodes)
//! 5. `Scene` 2D transform propagation (1,000 entities)
//!
//! Run with: `zig build run-bench -Doptimize=ReleaseFast`. Add `-Dbench-quick=true` for smaller sizes in sections 21-27
//! (the binary takes `--quick`; see `workload.zig`).

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const scene = @import("scene");
const json_format = @import("json_format");
const task_pool_bench = @import("task_pool.zig");
const typed_systems_bench = @import("typed_systems.zig");
const relationships_bench = @import("relationships.zig");
const entity_clone_bench = @import("entity_clone.zig");
const schedules_bench = @import("schedules.zig");
const scene_ir_bench = @import("scene_ir.zig");
const render_extract_bench = @import("render_extract.zig");
const asset_refs_bench = @import("asset_refs.zig");
const animation_graph_bench = @import("animation_graph.zig");
const ecs_scale_bench = @import("ecs_scale.zig");
const ecs_churn_bench = @import("ecs_churn.zig");
const reflection_bench = @import("reflection.zig");
const prefab_instance_bench = @import("prefab_instance.zig");
const hot_reload_bench = @import("hot_reload.zig");
const ui_bindings_bench = @import("ui_bindings.zig");
const ecs_filtered_query_bench = @import("ecs_filtered_query.zig");
const component_hook_churn_bench = @import("component_hook_churn.zig");
const cell_streaming_bench = @import("cell_streaming.zig");
const prism_pass_graph_bench = @import("prism_pass_graph.zig");
const prism_draw_phase_bench = @import("prism_draw_phase.zig");
const workload = @import("workload.zig");

const Position = struct { x: f32 = 0, y: f32 = 0 };
const Velocity = struct { x: f32 = 1, y: f32 = 2 };

fn elapsedNs(io: std.Io, start: std.Io.Timestamp) i96 {
    const end = std.Io.Clock.now(.awake, io);
    return start.durationTo(end).nanoseconds;
}

fn noOpSystem(_: *engine.SystemContext) !void {}

fn PluginBenchmark(comptime index: usize) type {
    return struct {
        pub const id = "bench.plugin." ++ std.fmt.comptimePrint("{d}", .{index});

        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{
                .name = "bench.plugin_system." ++ std.fmt.comptimePrint("{d}", .{index}),
                .run = noOpSystem,
            });
        }
    };
}

const PluginBenchTimes = struct {
    registration_ns: i96,
    startup_ns: i96,
    hundred_frames_ns: i96,
};

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;
    const options = try workload.parseOptions(init.minimal.args, allocator);

    std.debug.print("=== Zengy Benchmark Suite ===\n", .{});

    // 1. World spawn + set (10,000 entities)
    var world = engine.World.init(allocator, .{ .index = 0, .generation = 1 });
    defer world.deinit();
    _ = try world.registerComponent(Position);
    _ = try world.registerComponent(Velocity);

    const t_spawn0 = std.Io.Clock.now(.awake, io);
    for (0..10_000) |i| {
        const e = try world.spawn();
        try world.set(e, Position, .{ .x = @floatFromInt(i), .y = 0 });
        try world.set(e, Velocity, .{ .x = 60.0, .y = 30.0 });
    }
    const spawn_ns = elapsedNs(io, t_spawn0);
    std.debug.print(
        "1. World spawn+set (10k entities): {d:.3} ms ({d} ns/entity)\n",
        .{ @as(f64, @floatFromInt(spawn_ns)) / 1_000_000.0, @divTrunc(spawn_ns, 10_000) },
    );

    // 2. Query iteration (10k entities x 100 frames = 1M entity updates)
    const t_query0 = std.Io.Clock.now(.awake, io);
    var checksum: f64 = 0;
    for (0..100) |_| {
        var q = try world.query(.{ .write = .{Position}, .read = .{Velocity} });
        defer q.deinit();
        while (q.next()) |row| {
            const p = row.write(Position);
            const v = row.read(Velocity);
            p.x += v.x * 0.016;
            p.y += v.y * 0.016;
            checksum += p.x;
        }
    }
    const query_ns = elapsedNs(io, t_query0);
    std.mem.doNotOptimizeAway(checksum);
    std.debug.print(
        "2. Query iter (10k x 100 = 1M updates): {d:.3} ms ({d} ns/update)\n",
        .{ @as(f64, @floatFromInt(query_ns)) / 1_000_000.0, @divTrunc(query_ns, 1_000_000) },
    );

    // 2b. Same Position-only update through a query and through the dense pool. A public slice API
    // is added only when the dense walk wins and matches the query on sparse membership.
    const t_pos_query0 = std.Io.Clock.now(.awake, io);
    var pos_query_checksum: f64 = 0;
    for (0..100) |_| {
        var q = try world.query(.{ .write = .{Position} });
        defer q.deinit();
        while (q.next()) |row| {
            const p = row.write(Position);
            p.x += 0.016;
            pos_query_checksum += p.x;
        }
    }
    const pos_query_ns = elapsedNs(io, t_pos_query0);
    std.mem.doNotOptimizeAway(pos_query_checksum);

    const t_slice0 = std.Io.Clock.now(.awake, io);
    var slice_checksum: f64 = 0;
    for (0..100) |_| {
        const slice = world.componentSlice(Position).?;
        for (slice) |*pos| {
            pos.x += 0.016;
            slice_checksum += pos.x;
        }
    }
    const slice_ns = elapsedNs(io, t_slice0);
    std.mem.doNotOptimizeAway(slice_checksum);
    std.debug.print(
        "2b. Position query (10k x 100): {d:.3} ms; dense slice walk: {d:.3} ms; mixed query was {d:.3} ms\n",
        .{
            @as(f64, @floatFromInt(pos_query_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(slice_ns)) / 1_000_000.0,
            @as(f64, @floatFromInt(query_ns)) / 1_000_000.0,
        },
    );

    // 3. EventBus post + drain (10,000 events)
    var bus = engine.EventBus.init(allocator, 16_384, .drop_newest);
    defer bus.deinit();

    const Counter = struct {
        n: usize = 0,
        fn cb(raw: ?*anyopaque, _: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            self.n += 1;
        }
    };
    var counter = Counter{};
    _ = try bus.subscribe(1, "bench.ev", Counter.cb, &counter);

    const t_ev0 = std.Io.Clock.now(.awake, io);
    for (0..10_000) |_| {
        try bus.post(.{ .name = "bench.ev", .payload = "payload" });
    }
    _ = bus.drain();
    const ev_ns = elapsedNs(io, t_ev0);
    std.debug.print(
        "3. EventBus post+drain (10k events): {d:.3} ms ({d} ns/event)\n",
        .{ @as(f64, @floatFromInt(ev_ns)) / 1_000_000.0, @divTrunc(ev_ns, 10_000) },
    );

    // 4. UiTree layout + paint (1,000 nodes)
    var tree = ui_core.UiTree.init(allocator);
    defer tree.deinit();
    const root = try tree.createNode(null, .{ .id = "root", .kind = .panel });
    for (0..1000) |_| {
        _ = try tree.createNode(root, .{ .id = "row", .kind = .label, .text = "item" });
    }
    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    defer cmds.deinit(allocator);

    const t_ui0 = std.Io.Clock.now(.awake, io);
    for (0..10) |_| {
        tree.layoutTree(1280, 720);
        cmds.clearRetainingCapacity();
        try tree.paint(allocator, &cmds);
    }
    const ui_ns = elapsedNs(io, t_ui0);
    std.debug.print(
        "4. UiTree layout+paint (1k nodes x 10): {d:.3} ms ({d:.3} ms/frame)\n",
        .{ @as(f64, @floatFromInt(ui_ns)) / 1_000_000.0, @as(f64, @floatFromInt(ui_ns)) / 10_000_000.0 },
    );

    // 5. Scene 2D transform propagation (1,000 entities)
    var app = engine.App.init(allocator, .{ .max_frames = 10 });
    defer app.deinit();
    try app.registerModule(scene.module());
    const parent = try app.world.spawn();
    try app.world.set(parent, scene.Transform2D, .{ .x = 10, .y = 20 });
    for (0..999) |_| {
        const c = try app.world.spawn();
        try app.world.set(c, scene.Transform2D, .{ .x = 1, .y = 1 });
        try scene.graph.reparent(&app.world, c, parent, .{});
    }
    const t_sc0 = std.Io.Clock.now(.awake, io);
    try app.run();
    const sc_ns = elapsedNs(io, t_sc0);
    std.debug.print(
        "5. Scene2D propagate (1k entities x 10 frames): {d:.3} ms ({d:.3} ms/frame)\n",
        .{ @as(f64, @floatFromInt(sc_ns)) / 1_000_000.0, @as(f64, @floatFromInt(sc_ns)) / 10_000_000.0 },
    );

    // 7. Despawn cost vs. number of registered component types (membership index regression guard)
    inline for (.{ 8, 100, 400 }) |type_count| {
        var w = engine.World.init(allocator, .{ .index = 1, .generation = 1 });
        defer w.deinit();
        var name_buf: [32]u8 = undefined;
        for (0..type_count) |i| {
            _ = try w.registerDynamicComponent(try std.fmt.bufPrint(&name_buf, "bench.T{d}", .{i}), 8);
        }
        const n = 50_000;
        const handles = try allocator.alloc(engine.EntityHandle, n);
        defer allocator.free(handles);
        for (handles) |*h| {
            h.* = try w.spawn();
            try w.set(h.*, Position, .{});
        }
        const t0 = std.Io.Clock.now(.awake, io);
        for (handles) |h| _ = try w.despawn(h);
        const ns = elapsedNs(io, t0);
        std.debug.print(
            "7. Despawn ({d} registered types, {d} entities): {d:.1} ns/entity\n",
            .{ type_count, n, @as(f64, @floatFromInt(ns)) / @as(f64, n) },
        );
    }

    // 8. Scene2D propagation on a deep chain (O(N) regression guard; was O(N x depth))
    {
        var deep_app = engine.App.init(allocator, .{ .max_frames = 1 });
        defer deep_app.deinit();
        try deep_app.registerModule(scene.module());
        var prev = try deep_app.world.spawn();
        try deep_app.world.set(prev, scene.Transform2D, .{ .x = 1 });
        for (1..8000) |_| {
            const e = try deep_app.world.spawn();
            try deep_app.world.set(e, scene.Transform2D, .{ .x = 1 });
            try scene.graph.reparent(&deep_app.world, e, prev, .{});
            prev = e;
        }
        const t0 = std.Io.Clock.now(.awake, io);
        try deep_app.run();
        const ns = elapsedNs(io, t0);
        std.debug.print("8. Scene2D propagate (chain depth 8000): {d:.3} ms\n", .{@as(f64, @floatFromInt(ns)) / 1_000_000.0});
    }

    // 9. CommandBuffer.apply (spawn + 2 sets per entity) and tracked-write iteration
    {
        var cw = engine.World.init(allocator, .{ .index = 2, .generation = 1 });
        defer cw.deinit();
        var ev = engine.EventBus.init(allocator, 8, .drop_newest);
        defer ev.deinit();
        var cb = engine.CommandBuffer.init(allocator);
        defer cb.deinit();
        const n = 10_000;
        for (0..n) |_| {
            const e = try cb.spawn();
            try cb.set(e, Position, .{});
            try cb.set(e, Velocity, .{});
        }
        const t0 = std.Io.Clock.now(.awake, io);
        try cb.apply(&cw, &ev);
        const apply_ns = elapsedNs(io, t0);
        std.debug.print("9. CommandBuffer.apply ({d} spawn+2set): {d:.1} ns/entity\n", .{ n, @as(f64, @floatFromInt(apply_ns)) / @as(f64, n) });

        try cw.enableChangeTracking(Position);
        const t1 = std.Io.Clock.now(.awake, io);
        var q = try cw.query(.{ .write = .{Position}, .read = .{Velocity} });
        defer q.deinit();
        var count: usize = 0;
        while (q.next()) |row| {
            row.write(Position).x += row.read(Velocity).x;
            count += 1;
        }
        const it_ns = elapsedNs(io, t1);
        std.debug.print("9. Tracked write iterate ({d} entities): {d:.1} ns/entity\n", .{ count, @as(f64, @floatFromInt(it_ns)) / @as(f64, @floatFromInt(count)) });
    }

    // 10. Incremental Local/Global propagation: ~10k nodes, full vs idle vs one dirty subtree
    {
        var inc_app = engine.App.init(allocator, .{});
        defer inc_app.deinit();
        try inc_app.registerModule(scene.module());
        const w = &inc_app.world;
        const inc_root = try w.spawn();
        try w.set(inc_root, scene.incremental.LocalTransform2D, .{});
        var first_mid: engine.EntityHandle = inc_root;
        for (0..100) |mi| {
            const mid = try w.spawn();
            try w.set(mid, scene.incremental.LocalTransform2D, .{ .x = 1 });
            try scene.graph.reparent(w, mid, inc_root, .{});
            if (mi == 0) first_mid = mid;
            for (0..100) |_| {
                const leaf = try w.spawn();
                try w.set(leaf, scene.incremental.LocalTransform2D, .{ .y = 1 });
                try scene.graph.reparent(w, leaf, mid, .{});
            }
        }
        const t_full = std.Io.Clock.now(.awake, io);
        try inc_app.tick(1.0 / 60.0);
        const full_ns = elapsedNs(io, t_full);
        const t_idle = std.Io.Clock.now(.awake, io);
        try inc_app.tick(1.0 / 60.0);
        const idle_ns = elapsedNs(io, t_idle);
        w.get(first_mid, scene.incremental.LocalTransform2D).?.x = 5;
        const t_dirty = std.Io.Clock.now(.awake, io);
        try inc_app.tick(1.0 / 60.0);
        const dirty_ns = elapsedNs(io, t_dirty);
        std.debug.print(
            "10. Incremental propagate (10101 nodes): first {d:.3} ms, idle {d:.3} ms, 1 dirty subtree (101 nodes) {d:.3} ms\n",
            .{ @as(f64, @floatFromInt(full_ns)) / 1e6, @as(f64, @floatFromInt(idle_ns)) / 1e6, @as(f64, @floatFromInt(dirty_ns)) / 1e6 },
        );
    }

    // 10b. Deep 3D hierarchy propagation: initial bootstrap, idle tick, and one dirty root.
    {
        const depth: usize = 8_000;
        var deep3d_app = engine.App.init(allocator, .{});
        defer deep3d_app.deinit();
        try deep3d_app.registerModule(scene.module());
        const deep3d_world = &deep3d_app.world;
        const deep3d_root = try deep3d_world.spawn();
        try deep3d_world.set(deep3d_root, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 1 } });
        var previous = deep3d_root;
        var leaf = deep3d_root;
        for (0..depth) |_| {
            const child = try deep3d_world.spawn();
            try deep3d_world.set(child, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 1 } });
            try scene.graph.reparent(deep3d_world, child, previous, .{});
            previous = child;
            leaf = child;
        }

        const t_first = std.Io.Clock.now(.awake, io);
        try deep3d_app.tick(1.0 / 60.0);
        const first_ns = elapsedNs(io, t_first);
        const t_idle = std.Io.Clock.now(.awake, io);
        try deep3d_app.tick(1.0 / 60.0);
        const idle_ns = elapsedNs(io, t_idle);
        deep3d_world.get(deep3d_root, scene.incremental.LocalTransform3D).?.translation[2] = 2;
        const t_dirty = std.Io.Clock.now(.awake, io);
        try deep3d_app.tick(1.0 / 60.0);
        const dirty_ns = elapsedNs(io, t_dirty);
        const expected_z: f32 = @floatFromInt(depth + 2);
        const actual_z = deep3d_world.getConst(leaf, scene.incremental.GlobalTransform3D).?.m[14];
        if (actual_z != expected_z) return error.Deep3DPropagationChecksumMismatch;
        std.debug.print(
            "10b. Incremental 3D propagate (depth {d}, {d} nodes): first {d:.3} ms, idle {d:.3} ms, dirty root {d:.3} ms; leaf z={d:.1}\n",
            .{ depth, depth + 1, @as(f64, @floatFromInt(first_ns)) / 1e6, @as(f64, @floatFromInt(idle_ns)) / 1e6, @as(f64, @floatFromInt(dirty_ns)) / 1e6, actual_z },
        );
    }

    // 11. Parallel scheduler: 4 independent systems over 100k entities, serial vs 3 worker threads
    {
        const W1 = struct { v: f32 = 1 };
        const W2 = struct { v: f32 = 1 };
        const W3 = struct { v: f32 = 1 };
        const W4 = struct { v: f32 = 1 };
        const heavy = struct {
            fn make(comptime C: type) engine.scheduler.SystemFn {
                return struct {
                    fn run(ctx: *engine.SystemContext) !void {
                        var q = try ctx.query(.{ .write = .{C} });
                        defer q.deinit();
                        while (q.next()) |row| {
                            const c = row.write(C);
                            var x = c.v;
                            for (0..32) |_| x = x * 1.0001 + 0.0001;
                            c.v = x;
                        }
                    }
                }.run;
            }
        };
        var times: [2]f64 = undefined;
        for (0..2) |mode| {
            var threaded = std.Io.Threaded.init(allocator, .{ .async_limit = .limited(3) });
            defer threaded.deinit();
            var papp = engine.App.init(allocator, .{});
            defer papp.deinit();
            for (0..100_000) |_| {
                const e = try papp.world.spawn();
                try papp.world.set(e, W1, .{});
                try papp.world.set(e, W2, .{});
                try papp.world.set(e, W3, .{});
                try papp.world.set(e, W4, .{});
            }
            const aff: engine.scheduler.ThreadAffinity = if (mode == 1) .worker else .main;
            try papp.addSystem(.{ .name = "w1", .run = heavy.make(W1), .writes = &.{"W1"}, .thread_affinity = aff });
            try papp.addSystem(.{ .name = "w2", .run = heavy.make(W2), .writes = &.{"W2"}, .thread_affinity = aff });
            try papp.addSystem(.{ .name = "w3", .run = heavy.make(W3), .writes = &.{"W3"}, .thread_affinity = aff });
            try papp.addSystem(.{ .name = "w4", .run = heavy.make(W4), .writes = &.{"W4"}, .thread_affinity = aff });
            if (mode == 1) papp.scheduler.setParallel(threaded.io());
            try papp.tick(1.0 / 60.0); // warm-up (builds schedule and plan)
            const t0 = std.Io.Clock.now(.awake, io);
            for (0..10) |_| try papp.tick(1.0 / 60.0);
            times[mode] = @as(f64, @floatFromInt(elapsedNs(io, t0))) / 10.0 / 1e6;
        }
        std.debug.print("11. Parallel scheduler (4 systems x 100k entities): serial {d:.2} ms/frame, parallel {d:.2} ms/frame ({d:.2}x)\n", .{ times[0], times[1], times[0] / times[1] });
    }

    // 6. JSON benchmark: std.json vs yyjson (small ~5KB, medium ~500KB, large ~5MB)
    const sizes = [_]usize{ 100, 10_000, 100_000 };
    const labels = [_][]const u8{ "~5 KB", "~500 KB", "~5 MB" };
    for (sizes, labels) |count, lbl| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try buf.appendSlice(allocator, "{\"entities\":[");
        for (0..count) |idx| {
            if (idx > 0) try buf.append(allocator, ',');
            try buf.appendSlice(allocator, "{\"id\":123,\"x\":1.5,\"y\":2.5,\"name\":\"entity_item\"}");
        }
        try buf.appendSlice(allocator, "]}");

        const t_std0 = std.Io.Clock.now(.awake, io);
        const s_std = try json_format.JsonService.inspectStdJson(allocator, buf.items);
        const std_ns = elapsedNs(io, t_std0);
        std.mem.doNotOptimizeAway(s_std);

        const t_yy0 = std.Io.Clock.now(.awake, io);
        const s_yy = try json_format.JsonService.inspectYyjson(buf.items);
        const yy_ns = elapsedNs(io, t_yy0);
        std.mem.doNotOptimizeAway(s_yy);

        std.debug.print(
            "6. JSON ({s}, {d} KB): std.json={d:.3} ms vs yyjson={d:.3} ms\n",
            .{
                lbl,
                buf.items.len / 1024,
                @as(f64, @floatFromInt(std_ns)) / 1_000_000.0,
                @as(f64, @floatFromInt(yy_ns)) / 1_000_000.0,
            },
        );
    }

    var allocation_counts = workload.CountingAllocator.init(allocator);
    defer allocation_counts.deinit();
    const measured_allocator = allocation_counts.allocator();

    allocation_counts.reset();
    try task_pool_bench.run(measured_allocator, io);
    workload.printAllocationStats("task pool", &allocation_counts);
    allocation_counts.reset();
    try typed_systems_bench.run(measured_allocator, io);
    workload.printAllocationStats("typed systems", &allocation_counts);
    allocation_counts.reset();
    try runPluginCompositionBenchmarks(measured_allocator, io);
    workload.printAllocationStats("plugin composition", &allocation_counts);
    allocation_counts.reset();
    try relationships_bench.run(measured_allocator, io);
    workload.printAllocationStats("relationships", &allocation_counts);
    allocation_counts.reset();
    try entity_clone_bench.run(measured_allocator, io);
    workload.printAllocationStats("entity clone", &allocation_counts);
    allocation_counts.reset();
    try schedules_bench.run(measured_allocator, io);
    workload.printAllocationStats("schedules", &allocation_counts);
    allocation_counts.reset();
    try scene_ir_bench.run(measured_allocator, io);
    workload.printAllocationStats("scene IR", &allocation_counts);
    allocation_counts.reset();
    try render_extract_bench.run(measured_allocator, io);
    workload.printAllocationStats("render extraction", &allocation_counts);
    allocation_counts.reset();
    try asset_refs_bench.run(measured_allocator, io);
    workload.printAllocationStats("asset references", &allocation_counts);
    allocation_counts.reset();
    try animation_graph_bench.run(measured_allocator, io);
    workload.printAllocationStats("animation graph", &allocation_counts);
    allocation_counts.reset();
    try ecs_scale_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("ECS scale", &allocation_counts);
    allocation_counts.reset();
    try ecs_churn_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("ECS churn", &allocation_counts);
    allocation_counts.reset();
    try reflection_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("reflection", &allocation_counts);
    allocation_counts.reset();
    try prefab_instance_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("prefab instance", &allocation_counts);
    allocation_counts.reset();
    try hot_reload_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("hot reload", &allocation_counts);
    allocation_counts.reset();
    try ui_bindings_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("UI bindings", &allocation_counts);
    allocation_counts.reset();
    try ecs_filtered_query_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("filtered ECS query", &allocation_counts);
    allocation_counts.reset();
    try component_hook_churn_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("component hook churn", &allocation_counts);
    allocation_counts.reset();
    try cell_streaming_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("CellStreamer streaming", &allocation_counts);
    allocation_counts.reset();
    try prism_pass_graph_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("Prism pass graph", &allocation_counts);
    allocation_counts.reset();
    try prism_draw_phase_bench.run(measured_allocator, io, options);
    workload.printAllocationStats("Prism draw phase", &allocation_counts);
}

fn runPluginCompositionBenchmarks(allocator: std.mem.Allocator, io: std.Io) !void {
    const system_counts = [_]usize{ 10, 50, 100 };
    const entity_counts = [_]usize{ 0, 1_000 };
    std.debug.print("12. Plugin composition and scheduler benchmarks (single local run; values are measurements, not guarantees)\n", .{});

    for (entity_counts) |entity_count| {
        for (system_counts) |system_count| {
            const direct = try benchmarkDirectSystems(allocator, io, system_count, entity_count);
            const plugins = try benchmarkPluginSystems(allocator, io, system_count, entity_count);
            std.debug.print(
                "   systems={d}, entities={d}: direct register/start={d:.3}/{d:.3} ms, plugin compose/build-start={d:.3}/{d:.3} ms, 100 frames direct/plugin={d:.3}/{d:.3} ms\n",
                .{
                    system_count,
                    entity_count,
                    nsToMs(direct.registration_ns),
                    nsToMs(direct.startup_ns),
                    nsToMs(plugins.registration_ns),
                    nsToMs(plugins.startup_ns),
                    nsToMs(direct.hundred_frames_ns),
                    nsToMs(plugins.hundred_frames_ns),
                },
            );
        }
    }
}

fn nsToMs(ns: i96) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn benchmarkDirectSystems(
    allocator: std.mem.Allocator,
    io: std.Io,
    system_count: usize,
    entity_count: usize,
) !PluginBenchTimes {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    for (0..entity_count) |_| _ = try app.world.spawn();

    const registration_start = std.Io.Clock.now(.awake, io);
    for (0..system_count) |index| {
        var name_buf: [48]u8 = undefined;
        const name = try std.fmt.bufPrint(&name_buf, "bench.direct.{d}", .{index});
        try app.addSystem(.{ .name = name, .run = noOpSystem });
    }
    const registration_ns = elapsedNs(io, registration_start);

    const startup_start = std.Io.Clock.now(.awake, io);
    try app.initialize();
    const startup_ns = elapsedNs(io, startup_start);

    const frames_start = std.Io.Clock.now(.awake, io);
    for (0..100) |_| try app.tick(1.0 / 60.0);
    const hundred_frames_ns = elapsedNs(io, frames_start);
    return .{ .registration_ns = registration_ns, .startup_ns = startup_ns, .hundred_frames_ns = hundred_frames_ns };
}

fn benchmarkPluginSystems(
    allocator: std.mem.Allocator,
    io: std.Io,
    system_count: usize,
    entity_count: usize,
) !PluginBenchTimes {
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    for (0..entity_count) |_| _ = try app.world.spawn();

    const registration_start = std.Io.Clock.now(.awake, io);
    inline for (0..100) |index| {
        if (index < system_count) try app.addPlugin(PluginBenchmark(index));
    }
    const registration_ns = elapsedNs(io, registration_start);

    const startup_start = std.Io.Clock.now(.awake, io);
    try app.initialize();
    const startup_ns = elapsedNs(io, startup_start);

    const frames_start = std.Io.Clock.now(.awake, io);
    for (0..100) |_| try app.tick(1.0 / 60.0);
    const hundred_frames_ns = elapsedNs(io, frames_start);
    return .{ .registration_ns = registration_ns, .startup_ns = startup_ns, .hundred_frames_ns = hundred_frames_ns };
}
