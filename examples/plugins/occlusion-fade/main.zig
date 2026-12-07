//! Headless occlusion fade plugin contract for camera-to-focus sight lines and material state.

const std = @import("std");
const engine = @import("engine");
const camera = @import("camera");
const render_3d = @import("render_3d");
const pbr = render_3d.pbr;

/// Two-dimensional point in world space.
pub const Vec2 = struct { x: f32, y: f32 };

/// Axis-aligned world-space box which may fade when it blocks the active sight line.
pub const Occluder = struct {
    min: Vec2,
    max: Vec2,
};

/// Alpha value intended for a renderer material or visibility adapter.
pub const FadeState = struct {
    alpha: f32 = 1.0,
};

/// Camera-to-focus line supplied by the owning game or camera plugin.
pub const SightLine = struct {
    origin: Vec2 = .{ .x = 0, .y = 0 },
    target: Vec2 = .{ .x = 0, .y = 0 },
    /// False when an adapter cannot supply a current camera-to-focus segment.
    valid: bool = true,
    blocked_alpha: f32 = 0.25,
    fade_speed: f32 = 4.0,
};

/// Links an occluder entity to its own PBR material and preserves the original alpha settings.
/// Each fading entity should use a unique handle so its alpha does not affect other entities.
pub const PbrFadeBinding = struct {
    material: pbr.MaterialHandle,
    original_alpha: f32,
    original_alpha_mode: pbr.AlphaMode,
};

/// Target point in the world plane tracked by an occlusion camera.
pub const OcclusionCameraFocus = struct { target: Vec2 };

const SelectedCamera = struct { order: isize, pose: camera.CameraPose, target: Vec2 };

/// Connects an active engine camera and a game-owned focus entity to the sight-line resource.
pub const OcclusionFadeCameraPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.plugins.occlusion_fade.camera_adapter";
    /// The engine camera provider must be present in the module graph.
    pub const required_capabilities = &.{"engine.camera/1"};
    /// Composes the base fade algorithm.
    pub const dependencies = .{OcclusionFadePlugin};

    /// Registers camera component contracts and the camera-to-focus update system.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(camera.Camera);
        _ = try app.registerComponent(camera.CameraPose);
        _ = try app.registerComponent(OcclusionCameraFocus);
        app.resources.get(SightLine).?.valid = false;
        try app.addSystem(.{
            .name = "examples.occlusion_fade.update_camera_sight_line",
            .stage = .fixed_update,
            .before = &.{"examples.occlusion_fade.update"},
            .reads = engine.access.components(.{ camera.Camera, camera.CameraPose, OcclusionCameraFocus }),
            .writes = engine.access.resources(.{SightLine}),
            .run = updateSightLineFromCamera,
        });
    }
};

/// Captures the material state needed to restore it after the occlusion fade ends.
pub fn makePbrFadeBinding(registry: *const pbr.MaterialRegistry, handle: pbr.MaterialHandle) !PbrFadeBinding {
    const material = registry.getConst(handle) orelse return error.InvalidMaterialHandle;
    return .{
        .material = handle,
        .original_alpha = material.base_color[3],
        .original_alpha_mode = material.alpha_mode,
    };
}

/// Adds the optional bridge from headless fade state to the renderer's PBR material registry.
pub const OcclusionFadePbrPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.plugins.occlusion_fade.pbr_adapter";
    /// PBR materials are available when the integrated 3D renderer provider is registered.
    pub const required_capabilities = &.{"engine.render.3d/1"};
    /// The adapter composes the headless occlusion algorithm.
    pub const dependencies = .{OcclusionFadePlugin};

    /// Registers the material binding and post-fade synchronization system.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(PbrFadeBinding);
        try app.addSystem(.{
            .name = "examples.occlusion_fade.sync_pbr_materials",
            .stage = .fixed_update,
            .after = &.{"examples.occlusion_fade.update"},
            .reads = engine.access.components(.{ FadeState, PbrFadeBinding }),
            .writes = engine.access.resources(.{pbr.MaterialRegistry}),
            .run = syncPbrMaterials,
        });
    }
};

/// Registers occluder/fade components and a deterministic visibility update system.
pub const OcclusionFadePlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.plugins.occlusion_fade";

    /// Installs the headless spatial contract consumed by a material adapter.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(Occluder);
        _ = try app.registerComponent(FadeState);
        try app.resources.insert(SightLine, .{});
        try app.addSystem(.{
            .name = "examples.occlusion_fade.update",
            .stage = .fixed_update,
            .reads = &.{
                engine.access.resources(.{SightLine})[0],
                engine.access.components(.{Occluder})[0],
            },
            .writes = engine.access.components(.{FadeState}),
            .run = updateFade,
        });
    }
};

/// Tests whether a finite line segment intersects the closed bounds of a rectangle.
pub fn segmentIntersectsBox(start: Vec2, end: Vec2, bounds: Occluder) bool {
    var min_t: f32 = 0;
    var max_t: f32 = 1;
    if (!clipAxis(start.x, end.x - start.x, bounds.min.x, bounds.max.x, &min_t, &max_t)) return false;
    if (!clipAxis(start.y, end.y - start.y, bounds.min.y, bounds.max.y, &min_t, &max_t)) return false;
    return max_t >= min_t;
}

fn clipAxis(origin: f32, delta: f32, lower: f32, upper: f32, min_t: *f32, max_t: *f32) bool {
    if (delta == 0) return origin >= lower and origin <= upper;
    const a = (lower - origin) / delta;
    const b = (upper - origin) / delta;
    min_t.* = @max(min_t.*, @min(a, b));
    max_t.* = @min(max_t.*, @max(a, b));
    return max_t.* >= min_t.*;
}

fn updateFade(ctx: *engine.SystemContext) !void {
    const sight = ctx.resources.get(SightLine) orelse return error.SightLineMissing;
    var query = try ctx.query(.{ .read = .{Occluder}, .write = .{FadeState} });
    defer query.deinit();
    const max_delta = @max(0.0, sight.fade_speed) * ctx.fixedDeltaSeconds();
    while (query.next()) |row| {
        const box = row.read(Occluder).*;
        const target_alpha = if (sight.valid and segmentIntersectsBox(sight.origin, sight.target, box))
            std.math.clamp(sight.blocked_alpha, 0.0, 1.0)
        else
            1.0;
        const alpha = &row.write(FadeState).alpha;
        alpha.* += std.math.clamp(target_alpha - alpha.*, -max_delta, max_delta);
    }
}

fn syncPbrMaterials(ctx: *engine.SystemContext) !void {
    const registry = ctx.resources.get(pbr.MaterialRegistry) orelse return error.PbrMaterialRegistryMissing;
    var query = try ctx.query(.{ .read = .{ FadeState, PbrFadeBinding } });
    defer query.deinit();
    while (query.next()) |row| {
        const fade = row.read(FadeState).alpha;
        const binding = row.read(PbrFadeBinding).*;
        const current = registry.getConst(binding.material) orelse return error.InvalidMaterialHandle;
        var material = current.*;
        material.base_color[3] = binding.original_alpha * fade;
        material.alpha_mode = if (fade < 1.0) .blend else binding.original_alpha_mode;
        if (material.base_color[3] == current.base_color[3] and material.alpha_mode == current.alpha_mode) continue;
        if (!registry.update(binding.material, material)) return error.InvalidMaterialHandle;
    }
}

fn updateSightLineFromCamera(ctx: *engine.SystemContext) !void {
    const sight = ctx.resources.get(SightLine) orelse return error.SightLineMissing;
    var query = try ctx.query(.{ .read = .{ camera.Camera, camera.CameraPose, OcclusionCameraFocus } });
    defer query.deinit();

    var selected: ?SelectedCamera = null;
    while (query.next()) |row| {
        const camera_component = row.read(camera.Camera).*;
        if (!camera_component.is_active) continue;
        if (selected) |current| {
            if (camera_component.order >= current.order) continue;
        }
        const pose = row.read(camera.CameraPose).*;
        selected = .{
            .order = camera_component.order,
            .pose = pose,
            .target = row.read(OcclusionCameraFocus).target,
        };
    }

    if (selected) |active| {
        sight.origin = .{ .x = active.pose.position[0], .y = active.pose.position[1] };
        sight.target = active.target;
        sight.valid = true;
    } else {
        sight.valid = false;
    }
}

/// Demonstrates two occluders and the alpha values a renderer could consume.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(OcclusionFadePlugin);
    try app.initialize();
    const sight = app.resources.get(SightLine).?;
    sight.* = .{ .origin = .{ .x = 0, .y = 0 }, .target = .{ .x = 10, .y = 0 } };

    const wall = try app.world.spawn();
    try app.world.set(wall, Occluder, .{ .min = .{ .x = 4, .y = -1 }, .max = .{ .x = 5, .y = 1 } });
    try app.world.set(wall, FadeState, .{});
    const clear = try app.world.spawn();
    try app.world.set(clear, Occluder, .{ .min = .{ .x = 4, .y = 3 }, .max = .{ .x = 5, .y = 4 } });
    try app.world.set(clear, FadeState, .{});
    try app.tickFixed();
    std.debug.print("Occlusion fade material alpha: blocked={d:.2}, clear={d:.2}\n", .{
        app.world.get(wall, FadeState).?.alpha,
        app.world.get(clear, FadeState).?.alpha,
    });
}

test "occlusion fade eases toward blockers and restores alpha when sight clears" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 0.1, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(OcclusionFadePlugin);
    try app.initialize();
    const sight = app.resources.get(SightLine).?;
    sight.* = .{
        .origin = .{ .x = 0, .y = 0 },
        .target = .{ .x = 10, .y = 0 },
        .blocked_alpha = 0.3,
        .fade_speed = 2.0,
    };

    const blocker = try app.world.spawn();
    try app.world.set(blocker, Occluder, .{ .min = .{ .x = 4, .y = -1 }, .max = .{ .x = 6, .y = 1 } });
    try app.world.set(blocker, FadeState, .{});
    try app.tickFixed();
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), app.world.get(blocker, FadeState).?.alpha, 0.0001);
    for (0..5) |_| try app.tickFixed();
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), app.world.get(blocker, FadeState).?.alpha, 0.0001);

    sight.target = .{ .x = 10, .y = 8 };
    try app.tickFixed();
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), app.world.get(blocker, FadeState).?.alpha, 0.0001);
    for (0..5) |_| try app.tickFixed();
    try std.testing.expectEqual(@as(f32, 1.0), app.world.get(blocker, FadeState).?.alpha);
}

test "segment and box intersection handles parallel and endpoint cases" {
    const box = Occluder{ .min = .{ .x = 2, .y = 2 }, .max = .{ .x = 4, .y = 4 } };
    try std.testing.expect(segmentIntersectsBox(.{ .x = 0, .y = 3 }, .{ .x = 6, .y = 3 }, box));
    try std.testing.expect(!segmentIntersectsBox(.{ .x = 0, .y = 1 }, .{ .x = 6, .y = 1 }, box));
    try std.testing.expect(segmentIntersectsBox(.{ .x = 0, .y = 0 }, .{ .x = 2, .y = 2 }, box));
}

test "PBR adapter fades and restores the bound material without a GPU" {
    const provider = struct {
        fn build(_: *anyopaque) anyerror!void {}
    };
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 0.1 });
    defer app.deinit();

    var materials = try pbr.MaterialRegistry.init(std.testing.allocator);
    var materials_transferred = false;
    errdefer if (!materials_transferred) materials.deinit();
    const handle = try materials.add(.{
        .base_color = .{ 0.8, 0.7, 0.6, 0.8 },
        .alpha_mode = .opaque_,
    });
    try app.resources.insert(pbr.MaterialRegistry, materials);
    materials_transferred = true;
    try app.addPlugin(OcclusionFadePbrPlugin);
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.occlusion_fade.pbr_provider",
            .version = "1.0.0",
            .provides_capabilities = &.{"engine.render.3d/1"},
        },
        .build = provider.build,
    });
    try app.initialize();

    const sight = app.resources.get(SightLine).?;
    sight.* = .{
        .origin = .{ .x = 0, .y = 0 },
        .target = .{ .x = 10, .y = 0 },
        .blocked_alpha = 0.25,
        .fade_speed = 10.0,
    };
    const wall = try app.world.spawn();
    try app.world.set(wall, Occluder, .{ .min = .{ .x = 4, .y = -1 }, .max = .{ .x = 6, .y = 1 } });
    try app.world.set(wall, FadeState, .{});
    try app.world.set(wall, PbrFadeBinding, try makePbrFadeBinding(app.resources.get(pbr.MaterialRegistry).?, handle));

    try app.tickFixed();
    const registry = app.resources.get(pbr.MaterialRegistry).?;
    const faded = registry.getConst(handle).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), faded.base_color[3], 0.0001);
    try std.testing.expectEqual(pbr.AlphaMode.blend, faded.alpha_mode);

    sight.target = .{ .x = 10, .y = 8 };
    for (0..8) |_| try app.tickFixed();
    const restored = registry.getConst(handle).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), restored.base_color[3], 0.0001);
    try std.testing.expectEqual(pbr.AlphaMode.opaque_, restored.alpha_mode);
    registry.slots.items[handle.index].dirty = false;
    try app.tickFixed();
    try std.testing.expect(!registry.slots.items[handle.index].dirty);
}

test "camera adapter uses the lowest-order active camera and its focus" {
    const camera_provider = struct {
        fn build(_: *anyopaque) anyerror!void {}
    };
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 0.1 });
    defer app.deinit();
    try app.addPlugin(OcclusionFadeCameraPlugin);
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.occlusion_fade.camera_provider",
            .version = "1.0.0",
            .provides_capabilities = &.{"engine.camera/1"},
        },
        .build = camera_provider.build,
    });
    try app.initialize();

    const selected = try app.world.spawn();
    try app.world.set(selected, camera.Camera, .{ .order = 2 });
    try app.world.set(selected, camera.CameraPose, .{ .position = .{ 3, 4, 8 } });
    try app.world.set(selected, OcclusionCameraFocus, .{ .target = .{ .x = 12, .y = 4 } });

    const inactive = try app.world.spawn();
    try app.world.set(inactive, camera.Camera, .{ .is_active = false, .order = 0 });
    try app.world.set(inactive, camera.CameraPose, .{ .position = .{ 99, 99, 0 } });
    try app.world.set(inactive, OcclusionCameraFocus, .{ .target = .{ .x = 99, .y = 99 } });

    const earlier = try app.world.spawn();
    try app.world.set(earlier, camera.Camera, .{ .order = 1 });
    try app.world.set(earlier, camera.CameraPose, .{ .position = .{ 5, 6, 2 } });
    try app.world.set(earlier, OcclusionCameraFocus, .{ .target = .{ .x = 15, .y = 6 } });

    const blocker = try app.world.spawn();
    try app.world.set(blocker, Occluder, .{ .min = .{ .x = 9, .y = 5 }, .max = .{ .x = 10, .y = 7 } });
    try app.world.set(blocker, FadeState, .{});

    try app.tickFixed();
    const sight = app.resources.get(SightLine).?;
    try std.testing.expectEqual(Vec2{ .x = 5, .y = 6 }, sight.origin);
    try std.testing.expectEqual(Vec2{ .x = 15, .y = 6 }, sight.target);
    try std.testing.expect(sight.valid);
    try std.testing.expect(app.world.get(blocker, FadeState).?.alpha < 1.0);

    _ = try app.world.despawn(earlier);
    _ = try app.world.despawn(selected);
    try app.tickFixed();
    try std.testing.expect(!sight.valid);
    try std.testing.expectEqual(@as(f32, 1.0), app.world.get(blocker, FadeState).?.alpha);
}
