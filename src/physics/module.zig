//! `official.physics` module registration, change-tracking setup, and scheduler wiring.

const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const components = @import("components.zig");
const config_mod = @import("config.zig");
const cabi = @import("backend/cabi.zig");
const physics_world = @import("world/physics_world.zig");
const sync = @import("systems/sync.zig");

/// Owner ID used when registering physics services, components, and systems.
pub const MODULE_OWNER_ID: u64 = 2012;

fn accessPair(comptime comps: anytype, comptime ress: anytype) []const []const u8 {
    return comptime blk: {
        const c = engine.access.components(comps);
        const r = engine.access.resources(ress);
        var out: [c.len + r.len][]const u8 = undefined;
        for (c, 0..) |item, i| out[i] = item;
        for (r, 0..) |item, i| out[c.len + i] = item;
        const final = out;
        break :blk &final;
    };
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));

    _ = try app.registerComponent(LocalTransform3D);
    _ = try app.registerComponent(scene.incremental.PresentationTransform3D);
    _ = try app.registerComponent(scene.Parent);
    _ = try app.registerComponent(components.RigidBody);
    _ = try app.registerComponent(components.Collider);
    _ = try app.registerComponent(components.ColliderOf);
    _ = try app.registerComponent(components.Velocity);
    _ = try app.registerComponent(components.ExternalForce);
    _ = try app.registerComponent(components.ExternalImpulse);
    _ = try app.registerComponent(components.GravityScale);
    _ = try app.registerComponent(components.MassProperties);
    _ = try app.registerComponent(components.PhysicsMaterial);
    _ = try app.registerComponent(components.CollisionLayers);
    _ = try app.registerComponent(components.Sensor);
    _ = try app.registerComponent(components.LockedAxes);
    _ = try app.registerComponent(components.Sleeping);
    _ = try app.registerComponent(components.BodyEnabled);
    _ = try app.registerComponent(components.Ccd);
    _ = try app.registerComponent(components.PhysicsInterpolation);
    _ = try app.registerComponent(components.CollisionEventsEnabled);
    _ = try app.registerComponent(components.Joint);
    _ = try app.registerComponent(components.PhysicsBodyHandle);
    _ = try app.registerComponent(components.PhysicsColliderHandle);
    _ = try app.registerComponent(components.PhysicsJointHandle);
    _ = try app.registerComponent(components.PhysicsShapeHandle);

    // Enable change tracking for incremental sync and removal detection.
    try app.world.enableChangeTracking(LocalTransform3D);
    try app.world.enableChangeTracking(components.RigidBody);
    try app.world.enableChangeTracking(components.Collider);
    try app.world.enableChangeTracking(components.ColliderOf);
    try app.world.enableChangeTracking(scene.Parent);
    try app.world.enableChangeTracking(components.Velocity);
    try app.world.enableChangeTracking(components.GravityScale);
    try app.world.enableChangeTracking(components.MassProperties);
    try app.world.enableChangeTracking(components.PhysicsMaterial);
    try app.world.enableChangeTracking(components.CollisionLayers);
    try app.world.enableChangeTracking(components.Sensor);
    try app.world.enableChangeTracking(components.LockedAxes);
    try app.world.enableChangeTracking(components.Sleeping);
    try app.world.enableChangeTracking(components.BodyEnabled);
    try app.world.enableChangeTracking(components.Ccd);
    try app.world.enableChangeTracking(components.PhysicsInterpolation);
    try app.world.enableChangeTracking(components.Joint);
    try app.world.enableChangeTracking(components.PhysicsBodyHandle);
    try app.world.enableChangeTracking(components.PhysicsJointHandle);

    const cfg: config_mod.PhysicsConfig = if (app.resources.get(config_mod.PhysicsConfig)) |c|
        c.*
    else blk: {
        try app.resources.insert(config_mod.PhysicsConfig, .{});
        break :blk .{};
    };

    try app.resources.insert(physics_world.PhysicsService, physics_world.PhysicsService.initWithConfig(app.allocator, cfg));
    errdefer _ = app.resources.remove(physics_world.PhysicsService);
    const svc = app.resources.get(physics_world.PhysicsService).?;
    svc.bindSlot();
    svc.bindWorld(&app.world);

    try app.services.register(.{
        .capability = "engine.physics",
        .major_version = 1,
        .provider_id = "official.physics.noop",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(physics_world.PhysicsService),
    });
    errdefer _ = app.services.unregisterByOwner(MODULE_OWNER_ID);

    try app.services.register(.{
        .capability = cabi.CAPABILITY,
        .major_version = cabi.ABI_VERSION,
        .provider_id = "official.physics.noop",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &svc.slot,
        .api_size = @sizeOf(cabi.Slot),
    });

    try app.services.register(.{
        .capability = cabi.C_API_CAPABILITY,
        .major_version = cabi.C_API_ABI_VERSION,
        .provider_id = "official.physics.noop",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = &svc.c_api,
        .api_size = @sizeOf(cabi.ZengyPhysicsApi),
    });

    try app.addSystem(.{
        .name = "physics.prepare",
        .sets = &.{sync.SetPrepare.name},
        .before_sets = &.{sync.SetSyncIn.name},
        .stage = .fixed_update,
        .reads = engine.access.components(.{ components.RigidBody, LocalTransform3D, components.Collider, components.ColliderOf, components.Joint, components.PhysicsBodyHandle, components.PhysicsJointHandle, components.PhysicsInterpolation }),
        .writes = accessPair(.{scene.incremental.PresentationTransform3D}, .{physics_world.PhysicsService}),
        .run = sync.physicsPrepareSystem,
    });
    try app.addSystem(.{
        .name = "physics.sync_in",
        .sets = &.{sync.SetSyncIn.name},
        .before_sets = &.{sync.SetBeforeStep.name},
        .stage = .fixed_update,
        .reads = engine.access.components(.{
            components.RigidBody,
            LocalTransform3D,
            scene.Parent,
            components.PhysicsBodyHandle,
            components.PhysicsJointHandle,
            components.Collider,
            components.ColliderOf,
            components.Velocity,
            components.GravityScale,
            components.MassProperties,
            components.PhysicsMaterial,
            components.CollisionLayers,
            components.Sensor,
            components.LockedAxes,
            components.Sleeping,
            components.BodyEnabled,
            components.Ccd,
            components.Joint,
        }),
        .writes = accessPair(.{ components.ExternalForce, components.ExternalImpulse, components.PhysicsInterpolation }, .{physics_world.PhysicsService}),
        .run = sync.physicsSyncInSystem,
    });
    try app.addSystem(.{
        .name = "physics.before_step",
        .sets = &.{sync.SetBeforeStep.name},
        .before_sets = &.{sync.SetStep.name},
        .stage = .fixed_update,
        .run = sync.physicsHookAnchorSystem,
    });
    try app.addSystem(.{
        .name = "physics.step",
        .sets = &.{sync.SetStep.name},
        .before_sets = &.{sync.SetSyncOut.name},
        .stage = .fixed_update,
        .writes = engine.access.resources(.{physics_world.PhysicsService}),
        .run = sync.physicsStepSystem,
    });
    try app.addSystem(.{
        .name = "physics.sync_out",
        .sets = &.{sync.SetSyncOut.name},
        .before_sets = &.{sync.SetEvents.name},
        .stage = .fixed_update,
        .reads = engine.access.components(.{components.RigidBody}),
        .writes = accessPair(.{ LocalTransform3D, components.Velocity, components.Sleeping, components.PhysicsInterpolation }, .{physics_world.PhysicsService}),
        .run = sync.physicsSyncOutSystem,
    });
    try app.addSystem(.{
        .name = "physics.events",
        .sets = &.{sync.SetEvents.name},
        .before_sets = &.{sync.SetAfterStep.name},
        .stage = .fixed_update,
        .reads = engine.access.components(.{components.CollisionEventsEnabled}),
        .writes = engine.access.resources(.{physics_world.PhysicsService}),
        .run = sync.physicsEventsSystem,
    });
    try app.addSystem(.{
        .name = "physics.after_step",
        .sets = &.{sync.SetAfterStep.name},
        .stage = .fixed_update,
        .run = sync.physicsHookAnchorSystem,
    });
    try app.addSystem(.{
        .name = "physics.interpolate",
        .sets = &.{sync.SetInterpolate.name},
        .stage = .update,
        .reads = accessPair(.{ components.RigidBody, components.PhysicsBodyHandle, LocalTransform3D }, .{physics_world.PhysicsService}),
        .writes = engine.access.components(.{ components.PhysicsInterpolation, scene.incremental.PresentationTransform3D }),
        .run = sync.physicsInterpolateSystem,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(physics_world.PhysicsService)) |svc| svc.world = null;
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(physics_world.PhysicsService);
}

/// Returns the `official.physics` engine module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.physics",
            .version = "0.3.0",
            .provides_capabilities = &.{ "engine.physics/1", "engine.physics.backend/6", "engine.physics.c_api/2" },
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
