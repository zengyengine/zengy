//! Headless village showing NPC agents, shops, a changing courtyard obstacle, and replanning.

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const scene = zengy.scene.graph;
const character = @import("character");
const navigation_recast = @import("navigation_recast");

const npc_count = 32;
const fixed_dt = 1.0 / 30.0;

pub fn main() !void {
    var debug_allocator = std.heap.DebugAllocator(.{}){};
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    const vertices = [_]f32{
        -15, 0, -15,
        15,  0, -15,
        15,  0, 15,
        -15, 0, 15,
    };
    const indices = [_]i32{ 0, 2, 1, 0, 3, 2 };
    const profile = zengy.navigation.AgentProfile{
        .radius_m = 0.35,
        .height_m = 1.8,
        .max_climb_m = 0.4,
        .max_slope_degrees = 45,
    };
    const cooked = try navigation_recast.bake.bake(allocator, .{
        .vertices = &vertices,
        .indices = &indices,
    }, .{ .agent = profile });
    defer allocator.free(cooked);

    var mock_backend = character.MockCharacterBackend.init(allocator);
    defer mock_backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = fixed_dt });
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(character.plugin.module());
    try app.registerModule(navigation_recast.module());
    try app.initialize();

    app.resources.get(character.CharacterService).?.setBackend(&mock_backend, character.MockCharacterBackend.vtable());

    const service = app.resources.get(zengy.navigation.NavigationServiceResource).?.service;
    const mesh = try service.loadMesh(allocator, cooked);
    defer service.unloadMesh(mesh);

    const shop_positions = [_][3]f32{
        .{ 10, 0, -9 },
        .{ 7, 0, -9 },
        .{ 10, 0, -3 },
        .{ 7, 0, -3 },
        .{ 10, 0, 3 },
        .{ 7, 0, 3 },
        .{ 10, 0, 9 },
        .{ 7, 0, 9 },
    };
    var npcs: [npc_count]engine.EntityHandle = undefined;
    for (&npcs, 0..) |*entity, index| {
        const column: f32 = @floatFromInt(index / 8);
        const row: f32 = @as(f32, @floatFromInt(index % 8)) - 3.5;
        const position = [3]f32{ -10 + column * 0.8, 0.9, row * 2.0 };
        entity.* = try app.world.spawn();
        try app.world.set(entity.*, scene.incremental.LocalTransform3D, .{ .translation = position });
        try app.world.set(entity.*, scene.incremental.GlobalTransform3D, .{
            .m = scene.incremental.trs4(.{ .translation = position }),
        });
        try app.world.set(entity.*, character.CharacterController, .{});
        try app.world.set(entity.*, character.MovementIntent, .{});
        try app.world.set(entity.*, character.CharacterMovementState, .{});
        try app.world.set(entity.*, navigation_recast.NavigationAgent, .{
            .mesh = mesh,
            .goal = shop_positions[index % shop_positions.len],
            .profile = profile,
            .speed_m_s = 2.2,
            .arrival_radius_m = 1.0,
        });
    }

    var courtyard_obstacle: ?zengy.navigation.ObstacleHandle = null;
    var blocking_barrier: ?zengy.navigation.ObstacleHandle = null;
    for (0..900) |tick| {
        if (tick == 45) {
            courtyard_obstacle = try service.addObstacle(mesh, .{ .box = .{
                .center = .{ 0, 0, 0 },
                .half_extents = .{ 1.2, 1, 2.0 },
            } });
        } else if (tick == 120) {
            try service.removeObstacle(mesh, courtyard_obstacle.?);
            courtyard_obstacle = null;
        } else if (tick == 250) {
            blocking_barrier = try service.addObstacle(mesh, .{ .box = .{
                .center = .{ 0, 1, 0 },
                .half_extents = .{ 0.6, 2, 20 },
            } });
        } else if (tick == 320) {
            try service.removeObstacle(mesh, blocking_barrier.?);
            blocking_barrier = null;
        }
        try app.tick(fixed_dt);
    }

    var arrived: usize = 0;
    var blocked: usize = 0;
    var following: usize = 0;
    var waiting_for_path: usize = 0;
    var distance_sum: f32 = 0;
    var following_distance_sum: f32 = 0;
    for (npcs) |entity| {
        const agent = app.world.getConst(entity, navigation_recast.NavigationAgent).?;
        if (agent.state == .arrived) arrived += 1;
        if (agent.state == .blocked or agent.state == .stuck) blocked += 1;
        if (agent.state == .following) following += 1;
        if (agent.state == .waiting_for_path) waiting_for_path += 1;
        const transform = app.world.getConst(entity, scene.incremental.GlobalTransform3D).?;
        const goal = agent.goal.?;
        const dx = transform.m[12] - goal[0];
        const dz = transform.m[14] - goal[2];
        const distance = @sqrt(dx * dx + dz * dz);
        distance_sum += distance;
        if (agent.state == .following) following_distance_sum += distance;
    }
    var gizmos = zengy.renderer.gizmos.GizmoService.init(allocator);
    defer gizmos.deinit();
    var debug_edges: [4096]zengy.navigation.DebugLineSegment = undefined;
    const debug_result = try navigation_recast.debug.drawMesh(service, &gizmos, mesh, &debug_edges);
    for (npcs) |entity| {
        const agent = app.world.getConst(entity, navigation_recast.NavigationAgent).?;
        const transform = app.world.getConst(entity, scene.incremental.GlobalTransform3D).?;
        navigation_recast.debug.drawAgent(&gizmos, .{ transform.m[12], transform.m[13], transform.m[14] }, agent);
    }
    std.debug.print(
        "village: {d} NPCs, {d} arrived, {d} following (average {d:.2} m away), {d} waiting, {d} blocked, average distance to shops {d:.2} m; debug mesh edges {d} (complete: {})\n",
        .{ npc_count, arrived, following, if (following == 0) 0 else following_distance_sum / @as(f32, @floatFromInt(following)), waiting_for_path, blocked, distance_sum / npc_count, debug_result.lines_written, debug_result.complete },
    );

    // Smoke contract (fixed timestep, mock backend, deterministic obstacles): every NPC reaches a shop,
    // none is blocked or waiting for a path, the average stop distance is within the arrival radius,
    // and the debug mesh export is complete. A regression in Navigation, Character or the scene
    // composition fails the `run-village` step instead of only changing the printed numbers.
    if (arrived != npc_count or following != 0 or waiting_for_path != 0 or blocked != 0) return error.VillageAgentsDidNotArrive;
    if (distance_sum / npc_count > 1.0) return error.VillageAverageDistanceTooLarge;
    if (!debug_result.complete) return error.VillageDebugMeshIncomplete;
}
