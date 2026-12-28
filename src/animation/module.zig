//! `official.animation` module registration and scheduler wiring.

const engine = @import("engine");
const scene = @import("scene");
const assets_pkg = @import("assets");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const GlobalTransform3D = scene.incremental.GlobalTransform3D;
const player = @import("player.zig");
const systems = @import("systems.zig");
const assets = @import("assets.zig");
const attachments = @import("attachments.zig");
const ik = @import("ik.zig");

/// Owner ID used when registering animation services, components, and systems.
pub const MODULE_OWNER_ID: u64 = 2018;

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

    _ = try app.registerComponent(scene.Name);
    _ = try app.registerComponent(LocalTransform3D);
    _ = try app.registerComponent(GlobalTransform3D);
    _ = try app.registerComponent(player.AnimationPlayer);
    _ = try app.registerComponent(player.AnimationTarget);
    _ = try app.registerComponent(player.AnimationRestPose);
    _ = try app.registerComponent(player.AnimationTransitions);
    _ = try app.registerComponent(player.AnimationMask);
    _ = try app.registerComponent(player.AnimationGraph);
    _ = try app.registerComponent(assets.Animator);
    _ = try app.registerComponent(attachments.BoneAttachment);
    _ = try app.registerComponent(ik.IKRig);
    _ = try app.registerComponent(ik.LookAtConstraintComponent);
    _ = try app.registerComponent(ik.TwoBoneIKConstraint);
    try app.world.enableChangeTracking(assets.Animator);

    try app.resources.insert(systems.AnimationService, systems.AnimationService.init(app.allocator));
    errdefer _ = app.resources.remove(systems.AnimationService);
    const svc = app.resources.get(systems.AnimationService).?;
    try systems.registerBuiltinGraphNodes(svc);

    if (app.resources.get(assets_pkg.AssetService)) |asset_svc| {
        try systems.registerWithAssetService(assets_pkg, asset_svc, svc, MODULE_OWNER_ID);
    }

    try app.services.register(.{
        .capability = "engine.animation",
        .major_version = 1,
        .provider_id = "official.animation",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(systems.AnimationService),
    });
    errdefer _ = app.services.unregisterByOwner(MODULE_OWNER_ID);

    try app.addSystem(.{
        .name = "animation.advance_frame",
        .sets = &.{systems.SetAdvance.name},
        .before_sets = &.{systems.SetApply.name},
        .stage = .update,
        .reads = engine.access.resources(.{systems.AnimationService}),
        .writes = engine.access.components(.{ player.AnimationPlayer, player.AnimationTransitions }),
        .run = systems.animationAdvanceFrameSystem,
    });
    try app.addSystem(.{
        .name = "animation.apply_frame",
        .sets = &.{systems.SetApply.name},
        .stage = .update,
        .reads = accessPair(.{ player.AnimationTarget, player.AnimationPlayer, player.AnimationGraph, player.AnimationRestPose }, .{systems.AnimationService}),
        .writes = engine.access.components(.{ LocalTransform3D, player.MorphWeights }),
        .run = systems.animationApplyFrameSystem,
    });
    try app.addSystem(.{
        .name = "animation.advance_fixed",
        .stage = .fixed_update,
        .reads = engine.access.resources(.{systems.AnimationService}),
        .writes = engine.access.components(.{ player.AnimationPlayer, player.AnimationTransitions }),
        .run = systems.animationAdvanceFixedSystem,
    });
    try app.addSystem(.{
        .name = "animation.apply_fixed",
        .stage = .fixed_update,
        .after = &.{"animation.advance_fixed"},
        .reads = accessPair(.{ player.AnimationTarget, player.AnimationPlayer, player.AnimationGraph, player.AnimationRestPose }, .{systems.AnimationService}),
        .writes = engine.access.components(.{ LocalTransform3D, player.MorphWeights }),
        .run = systems.animationApplyFixedSystem,
    });
    try app.addSystem(.{
        .name = "animation.animator_advance",
        .sets = &.{systems.SetAdvance.name},
        .before_sets = &.{systems.SetApply.name},
        .stage = .update,
        .reads = engine.access.components(.{ player.AnimationTarget, LocalTransform3D }),
        // Releasing the graph of a removed Animator returns its clip leases to the asset service.
        .writes = accessPair(.{assets.Animator}, .{ systems.AnimationService, assets_pkg.AssetService }),
        .run = systems.animatorAdvanceSystem,
    });
    try app.addSystem(.{
        .name = "animation.animator_apply",
        .sets = &.{systems.SetApply.name},
        .stage = .update,
        .after = &.{"animation.apply_frame"},
        .reads = accessPair(.{ player.AnimationTarget, assets.Animator }, .{systems.AnimationService}),
        .writes = engine.access.components(.{ LocalTransform3D, GlobalTransform3D }),
        .run = systems.animatorApplySystem,
    });
    try app.addSystem(.{
        .name = "animation.apply_ik",
        .stage = .update,
        .after_sets = &.{systems.SetApply.name},
        .before = &.{"animation.sync_attachments"},
        .reads = accessPair(.{ ik.LookAtConstraintComponent, ik.TwoBoneIKConstraint, ik.IKRig, assets.Animator, player.AnimationTarget }, .{systems.AnimationService}),
        .writes = engine.access.components(.{ LocalTransform3D, GlobalTransform3D }),
        .run = ik.applyIKSystem,
    });
    try app.addSystem(.{
        .name = "animation.sync_attachments",
        .stage = .update,
        .after_sets = &.{systems.SetApply.name},
        .reads = engine.access.components(.{attachments.BoneAttachment}),
        .writes = engine.access.components(.{ LocalTransform3D, GlobalTransform3D }),
        .run = attachments.syncBoneAttachmentsSystem,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(assets_pkg.AssetService)) |asset_svc| {
        _ = asset_svc.unregisterLoadersByOwner(MODULE_OWNER_ID);
    }
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(systems.AnimationService);
}

/// Returns the `official.animation` engine module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.animation",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.animation/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
