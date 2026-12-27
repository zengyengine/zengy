const std = @import("std");
const engine = @import("engine");
const scene = @import("scene");
const camera = @import("camera");

test "RenderLayers bitmask operations" {
    const l0 = camera.RenderLayers.layer(0);
    const l2 = camera.RenderLayers.layer(2);
    try std.testing.expect(!l0.intersects(l2));

    const combined = l0.with(2);
    try std.testing.expect(combined.intersects(l0));
    try std.testing.expect(combined.intersects(l2));
    try std.testing.expect(!combined.without(2).intersects(l2));
    try std.testing.expect(camera.RenderLayers.all().intersects(camera.RenderLayers.layer(31)));
}

test "OrthographicProjection scaling modes update bounds" {
    var ortho = camera.OrthographicProjection{
        .scaling_mode = .{ .fixed_vertical = 10.0 },
    };
    ortho.update(1600.0, 800.0);
    try std.testing.expectApproxEqAbs(@as(f32, -10.0), ortho.area_min[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 10.0), ortho.area_max[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -5.0), ortho.area_min[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), ortho.area_max[1], 1e-4);
}

test "CameraService headless update sorts active cameras, builds frustum, and supports ray picking" {
    var app = engine.App.init(std.testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(camera.module());

    const main_cam = try app.world.spawn();
    try app.world.set(main_cam, camera.Camera, .{ .order = 0 });
    try app.world.set(main_cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(main_cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const overlay_cam = try app.world.spawn();
    try app.world.set(overlay_cam, camera.Camera, .{
        .order = 10,
        .target = .{ .image = 42 },
        .clear_color = .none,
        .viewport = .{ .physical_position = .{ 0, 0 }, .physical_size = .{ 640, 360 } },
    });
    try app.world.set(overlay_cam, camera.Projection, .{ .orthographic = .{} });

    const disabled_cam = try app.world.spawn();
    try app.world.set(disabled_cam, camera.Camera, .{ .is_active = false, .order = -5 });

    try app.initialize();
    try app.tick(1.0 / 60.0);

    const svc = app.resources.get(camera.CameraService).?;
    const sorted = svc.sortedActiveCameras();
    try std.testing.expectEqual(@as(usize, 2), sorted.len);
    try std.testing.expectEqual(main_cam.index, sorted[0].entity.index);
    try std.testing.expectEqual(overlay_cam.index, sorted[1].entity.index);

    const cam_comp = app.world.get(main_cam, camera.Camera).?;
    try std.testing.expect(cam_comp.computed.frustum.containsSphere(.{ 0, 0, 0 }, 0.5));
    try std.testing.expect(!cam_comp.computed.frustum.containsSphere(.{ 0, 0, 50 }, 0.5));

    // World origin projects to center of 1280x720 viewport and unprojects back toward -Z.
    const vp = cam_comp.worldToViewport(.{ 0, 0, 0 }).?;
    try std.testing.expectApproxEqAbs(@as(f32, 640.0), vp[0], 0.5);
    try std.testing.expectApproxEqAbs(@as(f32, 360.0), vp[1], 0.5);

    const ray = cam_comp.viewportToWorld(vp).?;
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ray.direction[0], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), ray.direction[1], 1e-3);
    try std.testing.expectApproxEqAbs(@as(f32, -1.0), ray.direction[2], 1e-3);

    app.shutdown();
}

test "Camera follows GlobalTransform3D hierarchy when attached to a parented entity" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.initialize();

    const rig = try app.world.spawn();
    try app.world.set(rig, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 10 } });
    try app.world.set(rig, scene.incremental.GlobalTransform3D, .{});

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{});
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam_e, scene.incremental.LocalTransform3D, .{ .translation = .{ 0, 0, 5 } });
    try app.world.set(cam_e, scene.incremental.GlobalTransform3D, .{});
    try scene.graph.reparent(&app.world, cam_e, rig, .{});

    try app.tick(1.0 / 60.0);

    const cam_comp = app.world.get(cam_e, camera.Camera).?;
    // World-from-view should be at z = 15 (10 + 5).
    try std.testing.expectApproxEqAbs(@as(f32, 15.0), cam_comp.computed.world_from_view[14], 1e-4);
    try std.testing.expect(cam_comp.computed.frustum.containsSphere(.{ 0, 0, 0 }, 0.5));

    app.shutdown();
}

test "CameraRig prefers presentation pose, smooths follow, clamps bounds, zooms, and resets on teleport" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.initialize();

    const target = try app.world.spawn();
    var authored = scene.incremental.GlobalTransform3D{};
    authored.m[12] = 40;
    authored.m[13] = 3;
    authored.m[14] = 50;
    try app.world.set(target, scene.incremental.GlobalTransform3D, authored);
    var presentation = scene.incremental.PresentationTransform3D{};
    presentation.m[12] = 4;
    presentation.m[13] = 1;
    presentation.m[14] = 3;
    try app.world.set(target, scene.incremental.PresentationTransform3D, presentation);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{});
    try app.world.set(cam_e, camera.Projection, .{ .orthographic = .{ .scaling_mode = .{ .fixed_vertical = 12 } } });
    try app.world.set(cam_e, camera.CameraPose, .{});
    try app.world.set(cam_e, camera.CameraRig, .{
        .target = target,
        .offset = .{ 0, 5, 10 },
        .teleport_distance = 4,
        .bounds = .{ .min = .{ -2, 0, -20 }, .max = .{ 2, 8, 20 } },
    });
    try app.tick(1.0 / 60.0);
    const pose = app.world.get(cam_e, camera.CameraPose).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), pose.position[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 6), pose.position[1], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 13), pose.position[2], 1e-4);

    presentation.m[14] = 4;
    app.world.get(target, scene.incremental.PresentationTransform3D).?.* = presentation;
    try app.tick(0.1);
    try std.testing.expect(pose.position[2] > 13 and pose.position[2] < 14);
    const rig = app.world.get(cam_e, camera.CameraRig).?;
    rig.zoomBy(100);
    try std.testing.expectApproxEqAbs(rig.max_zoom, rig.zoom, 1e-4);
    rig.zoom = 1;
    presentation.m[14] = 100;
    app.world.get(target, scene.incremental.PresentationTransform3D).?.* = presentation;
    try app.tick(0.01);
    try std.testing.expectApproxEqAbs(@as(f32, 20), pose.position[2], 1e-4);

    _ = try app.world.despawn(target);
    try app.tick(0.01);
    try std.testing.expect(rig.target == null);
    app.shutdown();
}

test "PanCamera drag moves along the camera plane without rotating and zoom scales the pan" {
    var pose = camera.CameraPose{ .position = .{ 0, 0, 0 }, .forward = .{ 0, 0, -1 }, .up = .{ 0, 1, 0 } };
    var pan = camera.PanCamera{ .speed = 0.01 };

    // Dragging the scene right moves the camera left; dragging down moves it up. Forward is unchanged.
    pan.applyInput(&pose, .{ 100, 0 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), pose.position[2], 1e-5);
    pan.applyInput(&pose, .{ 0, 50 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), pose.position[1], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.position[0], 1e-5);
    try std.testing.expectEqual([3]f32{ 0, 0, -1 }, pose.forward);

    // One wheel notch zooms by scroll_factor, and the next drag uses the new scale.
    pan.applyInput(&pose, .{ 0, 0 }, 1);
    try std.testing.expectApproxEqAbs(@as(f32, 1.1), pan.zoom, 1e-5);
    pan.applyInput(&pose, .{ 100, 0 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -2.1), pose.position[0], 1e-4);

    // Zoom stays inside its bounds and ignores non-finite values.
    pan.applyInput(&pose, .{ 0, 0 }, 1000);
    try std.testing.expectApproxEqAbs(pan.max_zoom, pan.zoom, 1e-5);
    pan.applyInput(&pose, .{ std.math.nan(f32), 0 }, std.math.nan(f32));
    try std.testing.expectApproxEqAbs(pan.max_zoom, pan.zoom, 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -2.1), pose.position[0], 1e-4);
}

test "PanCamera pans along the screen axes of a camera that looks straight down" {
    // Screen right is +X and screen up is -Z for this pose, as `viewFromWorld` builds it from `up`.
    var pose = camera.CameraPose{ .position = .{ 0, 10, 0 }, .forward = .{ 0, -1, 0 }, .up = .{ 0, 0, -1 } };
    var pan = camera.PanCamera{ .speed = 0.01 };
    pan.applyInput(&pose, .{ 100, 0 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 0), pose.position[2], 1e-5);
    pan.applyInput(&pose, .{ 0, 100 }, 0);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.position[0], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, -1), pose.position[2], 1e-5);
    try std.testing.expectApproxEqAbs(@as(f32, 10), pose.position[1], 1e-5);
}

test "PanCamera system ignores frames without mouse resources and disabled controllers" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.initialize();

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.CameraPose, .{ .position = .{ 1, 2, 3 }, .forward = .{ 0, 0, -1 }, .up = .{ 0, 1, 0 } });
    try app.world.set(cam_e, camera.PanCamera, .{});
    try app.tick(1.0 / 60.0);
    const pose = app.world.get(cam_e, camera.CameraPose).?;
    try std.testing.expectEqual([3]f32{ 1, 2, 3 }, pose.position);

    app.world.get(cam_e, camera.PanCamera).?.enabled = false;
    try app.tick(1.0 / 60.0);
    try std.testing.expectEqual([3]f32{ 1, 2, 3 }, pose.position);
    app.shutdown();
}

/// Pixel position of `point` in a 800x600 view of `pose`.
fn projectPoint(pose: camera.CameraPose, projection: camera.Projection, point: [3]f32) [2]f32 {
    var sized = projection;
    sized.update(800, 600);
    const clip = sized.clipFromView();
    const view = pose.viewFromWorld();
    var v: [4]f32 = undefined;
    for (0..4) |r| v[r] = view[r] * point[0] + view[4 + r] * point[1] + view[8 + r] * point[2] + view[12 + r];
    var c: [4]f32 = undefined;
    for (0..4) |r| c[r] = clip[r] * v[0] + clip[4 + r] * v[1] + clip[8 + r] * v[2] + clip[12 + r] * v[3];
    return .{ (c[0] / c[3] * 0.5 + 0.5) * 800, (0.5 - c[1] / c[3] * 0.5) * 600 };
}

fn expectPixel(expected: [2]f32, actual: [2]f32) !void {
    try std.testing.expectApproxEqAbs(expected[0], actual[0], 0.05);
    try std.testing.expectApproxEqAbs(expected[1], actual[1], 0.05);
}

const orbit_projections = [_]camera.Projection{
    .{ .perspective = .{} },
    .{ .orthographic = .{ .scaling_mode = .{ .fixed_vertical = 6 } } },
};

test "OrbitCamera keeps its target centred at a fixed distance while it turns" {
    var orbit = camera.OrbitCamera{ .target = .{ 1, 2, 3 }, .distance = 7 };
    for (0..50) |_| {
        orbit.orbit(.{ 37, 11 });
        const pose = orbit.pose();
        const d = [3]f32{ pose.position[0] - 1, pose.position[1] - 2, pose.position[2] - 3 };
        try std.testing.expectApproxEqAbs(@as(f32, 7), @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]), 1e-3);
        try expectPixel(.{ 400, 300 }, projectPoint(pose, orbit_projections[0], orbit.target));
    }
    try std.testing.expect(@abs(orbit.pitch) <= orbit.max_pitch);
    try std.testing.expect(@abs(orbit.yaw) <= std.math.pi + 1e-4);
    const before = orbit;
    orbit.orbit(.{ std.math.nan(f32), 1 });
    try std.testing.expectEqual(before, orbit);
}

test "OrbitCamera takes over a pose without moving the camera" {
    const poses = [_]camera.CameraPose{
        camera.CameraPose.lookAt(.{ 4, 5, 6 }, .{ -1, 0, 2 }, .{ 0, 1, 0 }),
        .{ .position = .{ 0, 10, 0 }, .forward = .{ 0, -1, 0 }, .up = .{ 1, 0, 0 } },
        .{ .position = .{ 0, -10, 0 }, .forward = .{ 0, 1, 0 }, .up = .{ 1, 0, 0 } },
    };
    for (poses) |pose| {
        var orbit = camera.OrbitCamera{ .distance = 5 };
        orbit.adopt(pose);
        const taken = orbit.pose();
        const old = pose.worldFromView();
        const new = taken.worldFromView();
        for (old, new) |a, b| try std.testing.expectApproxEqAbs(a, b, 5e-3);
    }
}

test "OrbitCamera pan keeps the grabbed point under the pointer" {
    for (orbit_projections) |projection| {
        var orbit = camera.OrbitCamera{ .distance = 8, .yaw = 0.7, .pitch = -0.4 };
        const grabbed = orbit.target;
        orbit.pan(projection, .{ .size = .{ 800, 600 }, .cursor = .{ 0, 0 } }, .{ 120, -45 });
        try expectPixel(.{ 520, 255 }, projectPoint(orbit.pose(), projection, grabbed));
    }
}

test "OrbitCamera zoom keeps the point under the pointer and stops at its bounds" {
    for (orbit_projections) |initial| {
        var projection = initial;
        var orbit = camera.OrbitCamera{ .distance = 8, .yaw = -1.1, .pitch = 0.3 };
        const view: camera.OrbitCamera.Surface = .{ .size = .{ 800, 600 }, .cursor = .{ 610, 140 } };
        // A point of the target's depth plane that lies under the pointer.
        var probe = orbit;
        probe.pan(projection, view, .{ -210, 160 });
        const point = probe.target;
        try expectPixel(view.cursor, projectPoint(orbit.pose(), projection, point));
        orbit.zoom(&projection, view, 3);
        try expectPixel(view.cursor, projectPoint(orbit.pose(), projection, point));
        const centre = projectPoint(orbit.pose(), projection, orbit.target);
        try expectPixel(.{ 400, 300 }, centre);

        orbit.zoom(&projection, view, 10_000);
        const target = orbit.target;
        orbit.zoom(&projection, view, 1);
        for (target, orbit.target) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-3);
        for (orbit.target) |axis| try std.testing.expect(std.math.isFinite(axis));
    }
}

test "OrbitCamera frames a sphere so that it touches the view's edge" {
    for (orbit_projections) |initial| {
        var projection = initial;
        var orbit = camera.OrbitCamera{};
        orbit.look(.front);
        orbit.frame(&projection, .{ 800, 600 }, .{ 3, 0, 0 }, 2);
        try std.testing.expectEqual([3]f32{ 3, 0, 0 }, orbit.target);
        switch (projection) {
            // The silhouette of the sphere reaches the edge: sin(half fov) = radius / distance.
            .perspective => |p| try std.testing.expectApproxEqAbs(2 / @sin(p.fov_rad * 0.5), orbit.distance, 1e-3),
            .orthographic => try expectPixel(.{ 400, 0 }, projectPoint(orbit.pose(), projection, .{ 3, 2, 0 })),
        }
    }
}

test "OrbitCamera standard views look at the named side" {
    var orbit = camera.OrbitCamera{ .distance = 10 };
    const Case = struct { view: camera.OrbitCamera.View, position: [3]f32 };
    const cases = [_]Case{
        .{ .view = .front, .position = .{ 0, 0, 10 } },
        .{ .view = .back, .position = .{ 0, 0, -10 } },
        .{ .view = .right, .position = .{ 10, 0, 0 } },
        .{ .view = .left, .position = .{ -10, 0, 0 } },
        .{ .view = .top, .position = .{ 0, 10, 0 } },
        .{ .view = .bottom, .position = .{ 0, -10, 0 } },
    };
    for (cases) |case| {
        orbit.look(case.view);
        for (case.position, orbit.pose().position) |a, b| try std.testing.expectApproxEqAbs(a, b, 0.05);
    }
}

test "OrbitCamera system adopts the pose, then follows values set by code" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.initialize();
    const entity = try app.world.spawn();
    try app.world.set(entity, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 3, 4 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.world.set(entity, camera.OrbitCamera, .{ .distance = 5 });
    try app.tick(1.0 / 60.0);
    for ([3]f32{ 0, 3, 4 }, app.world.getConst(entity, camera.CameraPose).?.position) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-4);
    for (app.world.getConst(entity, camera.OrbitCamera).?.target) |axis| try std.testing.expectApproxEqAbs(@as(f32, 0), axis, 1e-4);
    app.world.get(entity, camera.OrbitCamera).?.look(.front);
    try app.tick(1.0 / 60.0);
    for ([3]f32{ 0, 0, 5 }, app.world.getConst(entity, camera.CameraPose).?.position) |a, b| try std.testing.expectApproxEqAbs(a, b, 1e-4);
    app.shutdown();
}
