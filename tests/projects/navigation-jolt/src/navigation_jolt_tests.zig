//! External consumer check for navmesh steering through the real Jolt controller.

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const physics = @import("physics");
const character = @import("character");
const physics_jolt = @import("physics_jolt");
const navigation_recast = @import("navigation_recast");
const scene = zengy.scene.graph;
const Adapter = character.JoltCharacterAdapter(physics_jolt);

const JoltRig = struct {
    backend: physics_jolt.JoltBackend,
    adapter: Adapter,
    app: engine.App,

    fn init(allocator: std.mem.Allocator) !*JoltRig {
        const rig = try allocator.create(JoltRig);
        errdefer allocator.destroy(rig);
        rig.backend = try physics_jolt.JoltBackend.init();
        errdefer rig.backend.deinit();
        rig.app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
        errdefer rig.app.deinit();

        try rig.app.registerModule(scene.module());
        try rig.app.registerModule(physics.module());
        try rig.app.registerModule(character.module());
        try rig.app.registerModule(navigation_recast.module());
        try rig.app.initialize();
        try rig.backend.attachTo(rig.app.resources.get(physics.PhysicsService).?);

        const physics_service = rig.app.resources.get(physics.PhysicsService).?;
        const extension = physics_service.getExtension(
            physics_jolt.CharacterExtension,
            physics_jolt.CHARACTER_EXTENSION_NAME,
            physics_jolt.CHARACTER_EXTENSION_VERSION,
        ) orelse return error.MissingPhysicsBackend;
        rig.adapter = try Adapter.init(allocator, extension);
        errdefer rig.adapter.deinit();
        rig.app.resources.get(character.CharacterService).?.setBackend(&rig.adapter, Adapter.vtable());
        return rig;
    }

    fn deinit(self: *JoltRig, allocator: std.mem.Allocator) void {
        if (self.app.resources.get(character.CharacterService)) |service| service.clearBackend();
        self.app.deinit();
        self.adapter.deinit();
        self.backend.deinit();
        allocator.destroy(self);
    }
};

fn spawnStaticBox(app: *engine.App, position: [3]f32, half_extents: [3]f32) !engine.EntityHandle {
    const entity = try app.world.spawn();
    try app.world.set(entity, scene.incremental.LocalTransform3D, .{ .translation = position });
    try app.world.set(entity, physics.RigidBody, .{ .body_type = .static });
    try app.world.set(entity, physics.Collider, .{ .shape = .{ .box = .{
        .half_x = half_extents[0],
        .half_y = half_extents[1],
        .half_z = half_extents[2],
    } } });
    return entity;
}

test "nav agent routes around a static Jolt wall and arrives" {
    const allocator = std.testing.allocator;
    const rig = try JoltRig.init(allocator);
    defer rig.deinit(allocator);

    _ = try spawnStaticBox(&rig.app, .{ 0, -0.5, 0 }, .{ 12, 0.5, 12 });
    _ = try spawnStaticBox(&rig.app, .{ 0, 1, 0 }, .{ 0.6, 1, 1.5 });
    try rig.app.tick(1.0 / 60.0);

    const vertices = [_]f32{
        -10, 0, -10,
        10,  0, -10,
        10,  0, 10,
        -10, 0, 10,
    };
    const indices = [_]i32{ 0, 2, 1, 0, 3, 2 };
    const profile = zengy.navigation.AgentProfile{};
    const cooked = try navigation_recast.bake.bake(allocator, .{ .vertices = &vertices, .indices = &indices }, .{
        .agent = profile,
    });
    defer allocator.free(cooked);

    const service = rig.app.resources.get(zengy.navigation.NavigationServiceResource).?.service;
    const mesh = try service.loadMesh(allocator, cooked);
    defer service.unloadMesh(mesh);
    _ = try service.addObstacle(mesh, .{ .box = .{
        .center = .{ 0, 1, 0 },
        .half_extents = .{ 0.6, 1, 1.5 },
    } });
    const agent_entity = try rig.app.world.spawn();
    const start = [3]f32{ -6, 0.9, 0 };
    try rig.app.world.set(agent_entity, scene.incremental.LocalTransform3D, .{ .translation = start });
    try rig.app.world.set(agent_entity, scene.incremental.GlobalTransform3D, .{
        .m = scene.incremental.trs4(.{ .translation = start }),
    });
    try rig.app.world.set(agent_entity, character.CharacterController, .{ .profile = .{
        .max_walk_speed = 3.5,
        .acceleration = 40,
    } });
    try rig.app.world.set(agent_entity, character.MovementIntent, .{});
    try rig.app.world.set(agent_entity, character.CharacterMovementState, .{});
    try rig.app.world.set(agent_entity, navigation_recast.NavigationAgent, .{
        .mesh = mesh,
        .goal = .{ 6, 0, 0 },
        .profile = profile,
        .speed_m_s = 3,
        .arrival_radius_m = 0.5,
    });

    var greatest_wall_clearance: f32 = 0;
    var arrived = false;
    for (0..900) |_| {
        try rig.app.tick(1.0 / 60.0);
        const transform = rig.app.world.getConst(agent_entity, scene.incremental.GlobalTransform3D).?.*;
        if (@abs(transform.m[12]) < 0.9) greatest_wall_clearance = @max(greatest_wall_clearance, @abs(transform.m[14]));
        const agent = rig.app.world.getConst(agent_entity, navigation_recast.NavigationAgent).?;
        if (agent.state == .arrived) {
            arrived = true;
            break;
        }
    }

    const transform = rig.app.world.getConst(agent_entity, scene.incremental.GlobalTransform3D).?.*;
    const agent = rig.app.world.getConst(agent_entity, navigation_recast.NavigationAgent).?;
    try std.testing.expect(arrived);
    try std.testing.expectEqual(navigation_recast.AgentState.arrived, agent.state);
    try std.testing.expect(greatest_wall_clearance >= 1.8);
    try std.testing.expect(transform.m[12] > 5.0);
}
