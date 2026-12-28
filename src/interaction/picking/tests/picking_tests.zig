//! Unified Picking & Input Focus Tests (`src/interaction/picking/tests/picking_tests.zig`).

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const input = @import("input");
const scene = @import("scene");
const camera = @import("camera");
const render_3d = @import("render_3d");
const picking = @import("picking");

const EventCounts = struct {
    enter: usize = 0,
    leave: usize = 0,
    down: usize = 0,
    up: usize = 0,
    drag: usize = 0,
    last_leave_index: u32 = 0,
};

fn onEvent(user_data: ?*anyopaque, ev: engine.events.EventEnvelope) void {
    const counts: *EventCounts = @ptrCast(@alignCast(user_data.?));
    if (std.mem.eql(u8, ev.name, "picking.pointer_enter")) counts.enter += 1;
    if (std.mem.eql(u8, ev.name, "picking.pointer_leave")) {
        counts.leave += 1;
        const h: engine.EntityHandle = @bitCast(ev.entity_handle);
        counts.last_leave_index = h.index;
    }
    if (std.mem.eql(u8, ev.name, "picking.pointer_down")) counts.down += 1;
    if (std.mem.eql(u8, ev.name, "picking.pointer_up")) counts.up += 1;
    if (std.mem.eql(u8, ev.name, "picking.pointer_drag")) counts.drag += 1;
}

test "PickingService unifies UI, 2D, and 3D hits, emits pointer events, and updates InputFocus" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(input.module());
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.registerModule(picking.module());
    try app.initialize();

    var counts = EventCounts{};
    _ = try app.events.subscribe(999, "picking.pointer_enter", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_leave", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_down", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_up", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_drag", onEvent, &counts);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{
        .order = 0,
        .viewport = .{ .physical_size = .{ 800, 600 } },
    });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    try app.tick(1.0 / 60.0);

    const box_e = try app.world.spawn();
    try app.world.set(box_e, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 }, .scale = .{ 2, 2, 2 } });
    try app.world.set(box_e, picking.Pickable3D, .{ .half_extents = .{ 0.5, 0.5, 0.5 } });

    const ui_e = try app.world.spawn();
    try app.world.set(ui_e, picking.PickableUi, .{ .rect = .{ 10, 10, 120, 40 }, .z_order = 10.0 });

    const svc = app.resources.get(picking.PickingService).?;
    const focus = app.resources.get(picking.InputFocus).?;

    // Hover & press center of viewport -> hits 3D cube
    _ = try svc.updatePointer(&app.world, &app.resources, &app.events, .{ 400, 300 }, .{ 0, 0 }, true, true, false);
    try testing.expect(focus.isFocused(box_e));

    // Drag & release
    _ = try svc.updatePointer(&app.world, &app.resources, &app.events, .{ 410, 305 }, .{ 10, 5 }, true, false, false);
    _ = try svc.updatePointer(&app.world, &app.resources, &app.events, .{ 410, 305 }, .{ 0, 0 }, false, false, true);

    // Move onto UI rect -> UI priority beats 3D and emits PointerLeave on box_e
    _ = try svc.updatePointer(&app.world, &app.resources, &app.events, .{ 50, 25 }, .{ 0, 0 }, true, true, false);
    try testing.expect(focus.isFocused(ui_e));

    _ = app.events.drain();
    try testing.expectEqual(@as(usize, 2), counts.enter);
    try testing.expectEqual(@as(usize, 1), counts.leave);
    try testing.expectEqual(@as(usize, 2), counts.down);
    try testing.expectEqual(@as(usize, 1), counts.drag);
    try testing.expectEqual(@as(usize, 1), counts.up);
    try testing.expectEqual(box_e.index, counts.last_leave_index);
}

fn visibleAlways(_: ?*anyopaque, _: [3]f32, _: [3]f32, _: engine.EntityHandle) bool {
    return true;
}

fn blockedAlways(_: ?*anyopaque, _: [3]f32, _: [3]f32, _: engine.EntityHandle) bool {
    return false;
}

test "InteractionService filters range layers UI and line of sight, then confirms only live target" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const target = try app.world.spawn();
    try app.world.set(target, picking.Pickable3D, .{ .layers = 0b10 });
    try app.world.set(target, picking.Interactable, .{ .prompt_id = 42, .range = 4, .layers = 0b10, .require_line_of_sight = true });
    const high_priority = try app.world.spawn();
    try app.world.set(high_priority, picking.Interactable, .{ .prompt_id = 77, .range = 4, .layers = 0b10, .priority = 5 });
    const hit = picking.PickHit{ .entity = target, .backend_kind = .world_3d, .depth = 3, .hit_world = .{ 0, 0, 3 } };
    const proximity_hit = picking.PickHit{ .entity = high_priority, .backend_kind = .custom, .depth = 2, .hit_world = .{ 0, 0, 2 } };
    var service = picking.InteractionService{};

    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, true);
    try testing.expect(service.hovered == null);
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 2, 0b10, false);
    try testing.expect(service.hovered == null);
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b01, false);
    try testing.expect(service.hovered == null);
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, false);
    try testing.expect(service.hovered == null); // required visibility has no provider

    service.setLineOfSight(.{ .visible = blockedAlways });
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, false);
    try testing.expect(service.hovered == null);
    service.setLineOfSight(.{ .visible = visibleAlways });
    service.updateHoverCandidates(&app.world, &.{ hit, proximity_hit }, .{ 0, 0, 0 }, 5, 0b10, false);
    try testing.expectEqual(high_priority.index, service.hovered.?.target.index);
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, false);
    try testing.expectEqual(@as(u64, 42), service.hovered.?.prompt_id);
    service.selectHovered();
    try testing.expectEqual(target.index, service.confirm(&app.world).?.target.index);
    service.selectHovered();
    service.updateHover(&app.world, null, .{ 0, 0, 9 }, 5, 0b10, false);
    try testing.expect(service.confirm(&app.world) == null); // stale selection cannot outlive current range
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, true);
    try testing.expect(service.confirm(&app.world) == null);
    service.updateHover(&app.world, hit, .{ 0, 0, 0 }, 5, 0b10, false);
    service.selectHovered();
    _ = try app.world.despawn(target);
    try testing.expect(service.confirm(&app.world) == null);
}

/// Headless app with every module picking needs and one 800x600 camera at `(0, 0, 5)` looking at the origin.
fn initPickingApp(app: *engine.App) !void {
    inline for (.{ window, graphics, input, scene, camera, render_3d, picking }) |m| try app.registerModule(m.module());
    try app.initialize();
    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .viewport = .{ .physical_size = .{ 800, 600 } } });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.tick(1.0 / 60.0);
}

test "FocusPolicy.pass lets the pointer through to the first blocking hit" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    var counts = EventCounts{};
    _ = try app.events.subscribe(999, "picking.pointer_enter", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_leave", onEvent, &counts);
    _ = try app.events.subscribe(999, "picking.pointer_down", onEvent, &counts);
    const svc = app.resources.get(picking.PickingService).?;
    const focus = app.resources.get(picking.InputFocus).?;
    const center = [2]f32{ 400, 300 };

    const far_e = try app.world.spawn();
    try app.world.set(far_e, render_3d.Transform3D, .{ .position = .{ 0, 0, -4 } });
    try app.world.set(far_e, picking.Pickable3D, .{});
    const near_e = try app.world.spawn();
    try app.world.set(near_e, render_3d.Transform3D, .{});
    try app.world.set(near_e, picking.Pickable3D, .{ .focus_policy = .pass });
    const glass_ui = try app.world.spawn();
    try app.world.set(glass_ui, picking.PickableUi, .{ .rect = .{ 0, 0, 800, 600 }, .focus_policy = .pass });

    // Pass hits of any layer never hide a blocking hit behind them, and take neither events nor focus.
    const hit = (try svc.updatePointer(&app.world, &app.resources, &app.events, center, .{ 0, 0 }, true, true, false)).?;
    try testing.expectEqual(far_e, hit.entity);
    try testing.expect(focus.isFocused(far_e));
    _ = app.events.drain();
    try testing.expectEqual(@as(usize, 1), counts.enter);
    try testing.expectEqual(@as(usize, 1), counts.down);

    // With no blocking hit the topmost pass hit is the target, so a lone pass entity still reacts.
    _ = try app.world.despawn(far_e);
    _ = try svc.updatePointer(&app.world, &app.resources, &app.events, center, .{ 0, 0 }, false, false, false);
    try testing.expectEqual(glass_ui, focus.hovered_entity.?);
    app.world.get(glass_ui, picking.PickableUi).?.enabled = false;
    try testing.expectEqual(near_e, (try svc.pickTop(&app.world, &app.resources, center)).?.entity);
    app.world.get(near_e, picking.Pickable3D).?.enabled = false;
    try testing.expect(try svc.pickTop(&app.world, &app.resources, center) == null);

    // Blocking hits keep their order: the nearest one wins.
    app.world.get(near_e, picking.Pickable3D).?.* = .{};
    const back_e = try app.world.spawn();
    try app.world.set(back_e, render_3d.Transform3D, .{ .position = .{ 0, 0, -4 } });
    try app.world.set(back_e, picking.Pickable3D, .{});
    try testing.expectEqual(near_e, (try svc.pickTop(&app.world, &app.resources, center)).?.entity);
}

/// Casts the pointer ray through world point `target` and returns the picked hit.
fn pickAt(app: *engine.App, target: [3]f32) !?picking.PickHit {
    const cam_e = app.resources.get(camera.CameraService).?.sortedActiveCameras()[0].entity;
    const pointer = app.world.get(cam_e, camera.Camera).?.worldToViewport(target).?;
    return app.resources.get(picking.PickingService).?.pickTop(&app.world, &app.resources, pointer);
}

fn expectVec3(expected: [3]f32, actual: [3]f32) !void {
    for (expected, actual) |e, a| try testing.expectApproxEqAbs(e, a, 2e-3);
}

test "3D picking resolves transforms like rendering does" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const inc = scene.incremental;

    // Only a local transform: scene propagation derives the world matrix that rendering reads.
    const local_e = try app.world.spawn();
    try app.world.set(local_e, inc.LocalTransform3D, .{ .translation = .{ 1, 0, 0 } });
    try app.world.set(local_e, picking.Pickable3D, .{});
    try app.tick(1.0 / 60.0);
    try testing.expectEqual(local_e, (try pickAt(&app, .{ 1, 0, 0.5 })).?.entity);

    // Only a global matrix.
    const global_e = try app.world.spawn();
    try app.world.set(global_e, inc.GlobalTransform3D, .{ .m = inc.trs4(.{ .translation = .{ -1, 0, 0 } }) });
    try app.world.set(global_e, picking.Pickable3D, .{});
    try testing.expectEqual(global_e, (try pickAt(&app, .{ -1, 0, 0.5 })).?.entity);

    // The global matrix wins over `Transform3D`, and an active presentation matrix wins over both.
    try app.world.set(global_e, render_3d.Transform3D, .{ .position = .{ 0, 1.5, 0 } });
    try testing.expect(try pickAt(&app, .{ 0, 1.5, 0.5 }) == null);
    try testing.expectEqual(global_e, (try pickAt(&app, .{ -1, 0, 0.5 })).?.entity);
    try app.world.set(global_e, inc.PresentationTransform3D, .{ .m = inc.trs4(.{ .translation = .{ 0, -1.5, 0 } }) });
    try testing.expect(try pickAt(&app, .{ -1, 0, 0.5 }) == null);
    try testing.expectEqual(global_e, (try pickAt(&app, .{ 0, -1.5, 0.5 })).?.entity);
    app.world.get(global_e, inc.PresentationTransform3D).?.active = false;
    try testing.expectEqual(global_e, (try pickAt(&app, .{ -1, 0, 0.5 })).?.entity);
}

test "3D picking tests the oriented box and reports world-space hits" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const e = try app.world.spawn();
    try app.world.set(e, picking.Pickable3D, .{});

    // A 4 x 0.5 x 0.5 bar turned 90 degrees around Z stands upright.
    try app.world.set(e, render_3d.Transform3D, .{ .rotation_euler = .{ 0, 0, std.math.pi / 2.0 }, .scale = .{ 4, 0.5, 0.5 } });
    try testing.expect(try pickAt(&app, .{ 1.5, 0, 0.25 }) == null);
    const upright = (try pickAt(&app, .{ 0, 1.5, 0.25 })).?;
    try expectVec3(.{ 0, 1.5, 0.25 }, upright.hit_world);
    try testing.expectApproxEqAbs(@as(f32, 1), @abs(upright.hit_normal[2]), 1e-3);

    // A cube turned 45 degrees around Y shows an edge to the camera; the depth is a world distance along the ray.
    app.world.get(e, render_3d.Transform3D).?.* = .{ .rotation_euler = .{ 0, std.math.pi / 4.0, 0 }, .scale = .{ 2, 2, 2 } };
    const point = [3]f32{ 0.3, 0, @sqrt(2.0) - 0.3 };
    const edge = (try pickAt(&app, point)).?;
    try expectVec3(point, edge.hit_world);
    // The hit face is perpendicular to (1, 0, 1).
    const n = edge.hit_normal;
    try testing.expectApproxEqAbs(@as(f32, @sqrt(2.0)), @abs(n[0] + n[2]), 1e-3);
    const cam_e = app.resources.get(camera.CameraService).?.sortedActiveCameras()[0].entity;
    const cam = app.world.get(cam_e, camera.Camera).?;
    const ray = cam.viewportToWorld(cam.worldToViewport(point).?).?;
    const d = [3]f32{ edge.hit_world[0] - ray.origin[0], edge.hit_world[1] - ray.origin[1], edge.hit_world[2] - ray.origin[2] };
    try testing.expectApproxEqAbs(@sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]), edge.depth, 1e-3);

    // The offset turns with the entity.
    app.world.get(e, render_3d.Transform3D).?.* = .{ .rotation_euler = .{ 0, 0, std.math.pi / 2.0 } };
    app.world.get(e, picking.Pickable3D).?.offset = .{ 1.5, 0, 0 };
    try testing.expect(try pickAt(&app, .{ 1.5, 0, 0.5 }) == null);
    try testing.expect(try pickAt(&app, .{ 0, 1.5, 0.5 }) != null);
}

test "3D picking keeps the axis-aligned result of unrotated entities" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const e = try app.world.spawn();
    try app.world.set(e, picking.Pickable3D, .{});
    try app.world.set(e, render_3d.Transform3D, .{});

    var prng = std.Random.DefaultPrng.init(16);
    const rand = prng.random();
    const cam_e = app.resources.get(camera.CameraService).?.sortedActiveCameras()[0].entity;
    const cam = app.world.get(cam_e, camera.Camera).?;
    var hits: usize = 0;
    for (0..500) |_| {
        const tf = app.world.get(e, render_3d.Transform3D).?;
        const box = app.world.get(e, picking.Pickable3D).?;
        for (0..3) |i| {
            tf.position[i] = rand.float(f32) * 2 - 1;
            tf.scale[i] = rand.float(f32) * 4 - 2; // Mirrored scales keep the offset where it was.
            box.offset[i] = rand.float(f32) - 0.5;
        }
        const pointer = [2]f32{ 250 + rand.float(f32) * 300, 150 + rand.float(f32) * 300 };
        const ray = cam.viewportToWorld(pointer).?;
        var near: f32 = 0;
        var far: f32 = 1e6;
        for (0..3) |i| {
            const c = tf.position[i] + box.offset[i];
            const h = 0.5 * @abs(tf.scale[i]);
            const a = (c - h - ray.origin[i]) / ray.direction[i];
            const b = (c + h - ray.origin[i]) / ray.direction[i];
            near = @max(near, @min(a, b));
            far = @min(far, @max(a, b));
        }
        const hit = try app.resources.get(picking.PickingService).?.pickTop(&app.world, &app.resources, pointer);
        if (@abs(far - near) < 1e-4) continue; // Grazing rays depend on rounding.
        try testing.expectEqual(near < far, hit != null);
        if (hit) |h| {
            hits += 1;
            try testing.expectApproxEqAbs(near, h.depth, 1e-4);
        }
    }
    try testing.expect(hits > 20);
}

test "3D picking handles flattened, collapsed and non-finite matrices" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const e = try app.world.spawn();
    try app.world.set(e, picking.Pickable3D, .{});

    // A plane flattened along its normal (scale Z = 0) and turned 45 degrees stays pickable on its surface.
    try app.world.set(e, scene.incremental.GlobalTransform3D, .{ .m = scene.incremental.trs4(.{
        .rotation = .{ 0, @sin(std.math.pi / 8.0), 0, @cos(std.math.pi / 8.0) },
        .scale = .{ 2, 2, 0 },
    }) });
    const plane = (try pickAt(&app, .{ 0.5, 0, -0.5 })).?;
    try expectVec3(.{ 0.5, 0, -0.5 }, plane.hit_world);
    try testing.expect(try pickAt(&app, .{ 0.9, 0, 0 }) == null);
    // `Transform3D` flattened the same way behaves the same.
    _ = try app.world.remove(e, scene.incremental.GlobalTransform3D);
    try app.world.set(e, render_3d.Transform3D, .{ .rotation_euler = .{ 0, std.math.pi / 4.0, 0 }, .scale = .{ 2, 2, 0 } });
    try expectVec3(.{ 0.5, 0, -0.5 }, (try pickAt(&app, .{ 0.5, 0, -0.5 })).?.hit_world);

    // Fully collapsed or broken matrices never report garbage.
    const nan = std.math.nan(f32);
    const inf = std.math.inf(f32);
    try app.world.set(e, scene.incremental.GlobalTransform3D, .{});
    const m = &app.world.get(e, scene.incremental.GlobalTransform3D).?.m;
    for ([_][16]f32{
        .{ 1, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 }, // Two parallel columns.
        @splat(nan),
        .{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, nan, 0, 0, 1 },
        .{ inf, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 },
    }) |broken| {
        m.* = broken;
        try testing.expect(try pickAt(&app, .{ 0, 0, 0 }) == null);
    }
    // A matrix scaled to a point does not hit rays that miss it.
    m.* = .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };
    try testing.expect(try pickAt(&app, .{ 0.5, 0.5, 0 }) == null);

    // A non-uniformly scaled parent shears a rotated child: columns (2, 0, 0) and (1, 1, 0) span a parallelogram.
    m.* = .{ 2, 0, 0, 0, 1, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    try testing.expect(try pickAt(&app, .{ 1.3, 0.4, 0.5 }) != null);
    try testing.expect(try pickAt(&app, .{ -1.3, 0.4, 0.5 }) == null);
}

const ClickLog = struct {
    counts: [8]u8 = @splat(0),
    len: usize = 0,
};

fn onPointerDownClicks(user_data: ?*anyopaque, ev: engine.events.EventEnvelope) void {
    const log: *ClickLog = @ptrCast(@alignCast(user_data.?));
    if (log.len >= log.counts.len or ev.payload.len < @sizeOf(picking.PointerDown)) return;
    const down = std.mem.bytesToValue(picking.PointerDown, ev.payload[0..@sizeOf(picking.PointerDown)]);
    log.counts[log.len] = down.click_count;
    log.len += 1;
}

test "PickingService counts multi-clicks on the same entity within time and radius" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(input.module());
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.registerModule(picking.module());
    try app.initialize();

    var log = ClickLog{};
    _ = try app.events.subscribe(998, "picking.pointer_down", onPointerDownClicks, &log);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0, .viewport = .{ .physical_size = .{ 800, 600 } } });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.tick(1.0 / 60.0);

    const box_e = try app.world.spawn();
    try app.world.set(box_e, render_3d.Transform3D, .{ .position = .{ 0, 0, 0 }, .scale = .{ 2, 2, 2 } });
    try app.world.set(box_e, picking.Pickable3D, .{ .half_extents = .{ 0.5, 0.5, 0.5 } });
    const other_e = try app.world.spawn();
    try app.world.set(other_e, picking.PickableUi, .{ .rect = .{ 10, 10, 120, 40 }, .z_order = 10.0 });

    const svc = app.resources.get(picking.PickingService).?;
    const center = [2]f32{ 400, 300 };
    const press = struct {
        fn at(s: *picking.PickingService, a: *engine.App, pos: [2]f32, t: f64) !void {
            s.now_seconds = t;
            _ = try s.updatePointer(&a.world, &a.resources, &a.events, pos, .{ 0, 0 }, true, true, false);
            _ = try s.updatePointer(&a.world, &a.resources, &a.events, pos, .{ 0, 0 }, false, false, true);
            _ = a.events.drain();
        }
    }.at;

    try press(svc, &app, center, 0.0);
    try press(svc, &app, center, 0.2); // second press in time and radius
    try press(svc, &app, .{ 402, 301 }, 0.3); // third, still within 4 px of the last press
    try press(svc, &app, .{ 420, 300 }, 0.4); // too far: starts again
    try press(svc, &app, .{ 420, 300 }, 1.5); // too late: starts again
    try press(svc, &app, .{ 50, 25 }, 1.6); // a different entity starts again
    try press(svc, &app, .{ 50, 25 }, 1.7); // the UI entity counts again
    try testing.expectEqual(@as(usize, 7), log.len);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 1, 1, 1, 2 }, log.counts[0..log.len]);
    try testing.expect(app.world.isAlive(other_e));
    app.shutdown();
}

test "alpha picking rejects a transparent texel and keeps an opaque one" {
    const pixels = [_]u8{
        255, 255, 255, 0,
        255, 255, 255, 255,
    };
    const mask = picking.AlphaMask{ .width = 2, .height = 1, .pixels = &pixels };
    try testing.expect(picking.samplePickAlpha(mask, -0.5, 0, .{ 1, 1 }) < 0.5);
    try testing.expect(picking.samplePickAlpha(mask, 0.5, 0, .{ 1, 1 }) >= 0.5);
}

test "a sprite hole hits the object behind, including atlas UVs, flip, and discarded pixels" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const svc = app.resources.get(picking.PickingService).?;

    const behind = try app.world.spawn();
    try app.world.set(behind, picking.Pickable2D, .{ .center = .{ 10, 10 }, .half_extents = .{ 10, 10 }, .z_order = 0 });

    // 4x1 atlas. The leaf occupies the right half: hole, then opaque.
    var pixels = [_]u8{
        0, 0, 0, 255,
        0, 0, 0, 255,
        255, 255, 255, 0,
        255, 255, 255, 255,
    };
    var retained = [_]u8{ 255, 255, 0, 255 };
    const front = try app.world.spawn();
    try app.world.set(front, picking.Pickable2D, .{
        .center = .{ 10, 10 },
        .half_extents = .{ 10, 10 },
        .z_order = 1,
        .sprite = .{
            .width = 4,
            .height = 1,
            .pixels = &pixels,
            .retained_alpha = &retained,
            .uv_min = .{ 0.5, 0 },
            .uv_max = .{ 1, 1 },
        },
    });
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);

    app.world.get(front, picking.Pickable2D).?.sprite.?.flip_x = true;
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);

    // Discard the source pixels. The retained alpha plane keeps the hole and the opaque texel.
    app.world.get(front, picking.Pickable2D).?.sprite.?.pixels = &.{};
    app.world.get(front, picking.Pickable2D).?.sprite.?.flip_x = false;
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);
}

test "a flipped atlas sprite is picked from the same UVs the renderer draws" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const svc = app.resources.get(picking.PickingService).?;

    const behind = try app.world.spawn();
    try app.world.set(behind, picking.Pickable2D, .{ .center = .{ 10, 10 }, .half_extents = .{ 10, 10 }, .z_order = 0 });

    // 4x1 atlas. The unflipped leaf occupies the right half: hole, then opaque.
    var pixels = [_]u8{
        0, 0, 0, 255,
        0, 0, 0, 255,
        255, 255, 255, 0,
        255, 255, 255, 255,
    };
    var retained = [_]u8{ 255, 255, 0, 255 };
    // Drawn flip: queueSprites copies uv_min to the left edge, so swapping UVs mirrors the sprite.
    const drawn_uv_min = [2]f32{ 1, 0 };
    const drawn_uv_max = [2]f32{ 0.5, 1 };
    const front = try app.world.spawn();
    try app.world.set(front, picking.Pickable2D, .{
        .center = .{ 10, 10 },
        .half_extents = .{ 10, 10 },
        .z_order = 1,
        .sprite = picking.spriteAlphaFromDrawnUvs(4, 1, &pixels, &retained, drawn_uv_min, drawn_uv_max),
    });
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);

    app.world.get(front, picking.Pickable2D).?.sprite.?.pixels = &.{};
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);
}

test "a transparent hole hits the object behind, including after the mask pixels are discarded" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try initPickingApp(&app);
    const svc = app.resources.get(picking.PickingService).?;

    const behind = try app.world.spawn();
    try app.world.set(behind, picking.Pickable2D, .{ .center = .{ 10, 10 }, .half_extents = .{ 10, 10 }, .z_order = 0 });
    var pixels = [_]u8{
        255, 255, 255, 0,
        255, 255, 255, 255,
    };
    const front = try app.world.spawn();
    try app.world.set(front, picking.Pickable2D, .{
        .center = .{ 10, 10 },
        .half_extents = .{ 10, 10 },
        .z_order = 1,
        .alpha = .{ .width = 2, .height = 1, .pixels = &pixels },
    });
    // Left half is the hole.
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(front, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);

    // Discarding the CPU pixels leaves an empty mask. The hole stays open and the back object is hit.
    app.world.get(front, picking.Pickable2D).?.alpha = .{ .width = 2, .height = 1, .pixels = &.{} };
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 5, 10 })).?.entity);
    try testing.expectEqual(behind, (try svc.pickTop(&app.world, &app.resources, .{ 15, 10 })).?.entity);
}
