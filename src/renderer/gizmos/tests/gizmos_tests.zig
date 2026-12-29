const std = @import("std");
const engine = @import("engine");
const camera = @import("camera");
const gizmos = @import("gizmos");
const scene = @import("scene");

const MockState = struct {
    submits: usize = 0,
    depth_count: usize = 0,
    xray_count: usize = 0,
    line_width: f32 = 0,
};

fn mockSubmit(
    raw: *anyopaque,
    params: gizmos.GizmoSubmitParams,
    depth_lines: []const gizmos.GizmoVertex,
    xray_lines: []const gizmos.GizmoVertex,
    _: []const gizmos.GizmoVertex,
) anyerror!void {
    const st: *MockState = @ptrCast(@alignCast(raw));
    st.submits += 1;
    st.depth_count = depth_lines.len;
    st.xray_count = xray_lines.len;
    st.line_width = params.line_width;
}

test "gizmos primitives emit expected vertex counts and clear per frame" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try app.registerModule(camera.module());
    try app.registerModule(gizmos.module());
    try app.initialize();
    app.scheduler.render_extract_enabled = true;

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0 });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = 1.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 2, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    var mock: MockState = .{};
    const svc = app.resources.get(gizmos.GizmoService).?;
    svc.config.line.width = 3.5;
    svc.setBackend(.{ .ctx = &mock, .submitGizmos = mockSubmit });

    svc.line(.{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 1, 1 });
    svc.cuboid(.{ 0, 0, 0 }, .{ 2, 2, 2 }, .{ 0, 1, 0, 1 });
    svc.lineXray(.{ 0, 0, 0 }, .{ 0, 3, 0 }, .{ 1, 0, 0, 1 });

    // line = 2 verts, cuboid = 24 verts -> 26 depth verts; lineXray = 2 xray verts.
    try app.tick(0.016);
    try std.testing.expectEqual(@as(usize, 1), mock.submits);
    try std.testing.expectEqual(@as(usize, 26), mock.depth_count);
    try std.testing.expectEqual(@as(usize, 2), mock.xray_count);
    try std.testing.expectEqual(@as(f32, 3.5), mock.line_width);
    try std.testing.expectEqual(@as(usize, 26), svc.last_frame_depth_vertices);
    try std.testing.expectEqual(@as(usize, 2), svc.last_frame_xray_vertices);

    // Next frame with no gizmos submitted should not invoke backend.
    try app.tick(0.016);
    try std.testing.expectEqual(@as(usize, 1), mock.submits);
    try std.testing.expectEqual(@as(usize, 0), svc.last_frame_depth_vertices);
}

test "gizmos axes, sphere, grid, dashed lines, and arrow styles work headlessly" {
    const allocator = std.testing.allocator;
    var svc = gizmos.GizmoService.init(allocator);
    defer svc.deinit();

    svc.axes(.{ 0, 0, 0 }, 1.0); // 3 cone arrows * 17 lines * 2 = 102 verts
    svc.sphere(.{ 0, 1, 0 }, 1.0, 12, .{ 1, 1, 0, 1 }); // 3 circles * 12 segs * 2 = 72 verts
    svc.grid(.{ 0, 0, 0 }, .{ 4, 4 }, .{ 1.0, 1.0 }, .{ 0.5, 0.5, 0.5, 1 }); // (5 + 5) * 2 = 20 verts
    try std.testing.expectEqual(@as(usize, 102 + 72 + 20), svc.depth_vertices.items.len);

    svc.pushConfig(.{
        .line = .{ .width = 2.0, .style = .{ .dashed = .{ .gap_scale = 1.0, .line_scale = 2.0 } } },
        .arrow = .{ .style = .cone, .double_ended = true },
    });
    const before = svc.depth_vertices.items.len;
    svc.arrow(.{ 0, 0, 0 }, .{ 2, 0, 0 }, .{ 1, 0, 0, 1 });
    try std.testing.expect(svc.depth_vertices.items.len > before + 2);
    svc.popConfig();
    try std.testing.expectEqual(gizmos.ArrowStyle.cone, svc.config.arrow.style);
}

fn expectNear(expected: [3]f32, actual: [3]f32) !void {
    for (expected, actual) |e, a| try std.testing.expectApproxEqAbs(e, a, 1e-3);
}

test "gizmo groups switch, tint, move layers and nest" {
    var svc = gizmos.GizmoService.init(std.testing.allocator);
    defer svc.deinit();
    const white = [4]f32{ 1, 1, 1, 1 };
    try svc.defineGroup("physics", .{ .config = .{ .line = .{ .width = 5 } }, .depth = .always_on_top, .tint = .{ 1, 0.5, 0, 1 } });
    try svc.defineGroup("physics", .{ .config = .{ .line = .{ .width = 6 } }, .depth = .always_on_top, .tint = .{ 1, 0.5, 0, 1 } });
    try svc.defineGroup("inner", .{ .tint = .{ 0.5, 1, 1, 1 } });
    try std.testing.expectEqual(@as(usize, 2), svc.groupNames().len);

    svc.line(.{ 0, 0, 0 }, .{ 1, 0, 0 }, white);
    svc.beginGroup("physics");
    svc.line(.{ 0, 0, 0 }, .{ 1, 0, 0 }, white);
    svc.beginGroup("inner");
    svc.line(.{ 0, 0, 0 }, .{ 1, 0, 0 }, white);
    svc.endGroup();
    svc.endGroup();
    svc.beginGroup("nobody defined this");
    svc.line(.{ 0, 0, 0 }, .{ 1, 0, 0 }, white);
    svc.endGroup();
    try std.testing.expectEqual(@as(usize, 4), svc.depth_vertices.items.len);
    try std.testing.expectEqual(@as(usize, 4), svc.xray_vertices.items.len);
    try std.testing.expectEqual([4]f32{ 1, 0.5, 0, 1 }, svc.xray_vertices.items[0].color);
    try std.testing.expectEqual([4]f32{ 0.5, 0.5, 0, 1 }, svc.xray_vertices.items[2].color);
    try std.testing.expectEqualSlices(gizmos.GizmoLineRun, &.{ .{ .vertices = 2, .width = 6 }, .{ .vertices = 2, .width = 2 } }, svc.xray_runs.items);
    try std.testing.expectEqualSlices(gizmos.GizmoLineRun, &.{.{ .vertices = 4, .width = 2 }}, svc.depth_runs.items);

    // A hidden outer group hides the inner one and every primitive, arrow heads and text included.
    try std.testing.expect(svc.setGroupEnabled("physics", false));
    svc.beginGroup("physics");
    svc.beginGroup("inner");
    svc.arrow(.{ 0, 0, 0 }, .{ 1, 0, 0 }, white);
    svc.text(.{ 0, 0, 0 }, 1, white, "hidden");
    svc.cuboidSolidXray(.{ 0, 0, 0 }, .{ 1, 1, 1 }, white);
    svc.endGroup();
    svc.endGroup();
    svc.endGroup(); // Unbalanced: ignored.
    try std.testing.expectEqual(@as(usize, 4), svc.depth_vertices.items.len);
    try std.testing.expectEqual(@as(usize, 0), svc.billboards.items.len + svc.solid_xray_vertices.items.len);
    try std.testing.expect(svc.config.enabled);
    try std.testing.expect(svc.removeGroup("physics"));
    try std.testing.expect(!svc.setGroupEnabled("physics", true));
}

test "capsule surrounds its segment and a frustum matches its camera" {
    var svc = gizmos.GizmoService.init(std.testing.allocator);
    defer svc.deinit();
    const color = [4]f32{ 1, 1, 1, 1 };
    svc.capsule(.{ 0, 1, 0 }, .{ 0, 3, 0 }, 0.5, 16, color);
    var low: f32 = 100;
    var high: f32 = -100;
    for (svc.depth_vertices.items) |v| {
        low = @min(low, v.pos[1]);
        high = @max(high, v.pos[1]);
        // Every point is `radius` away from the segment.
        const nearest = std.math.clamp(v.pos[1], 1, 3);
        const dy = v.pos[1] - nearest;
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), @sqrt(v.pos[0] * v.pos[0] + dy * dy + v.pos[2] * v.pos[2]), 1e-4);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), low, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 3.5), high, 1e-4);
    // A segment of no length is a sphere, not NaN.
    svc.capsule(.{ 0, 0, 0 }, .{ 0, 0, 0 }, 1, 8, color);
    for (svc.depth_vertices.items) |v| for (v.pos) |value| try std.testing.expect(std.math.isFinite(value));

    svc.depth_vertices.clearRetainingCapacity();
    // Orthographic: x,y in [-2,2], z from -1 (depth 0) to -5 (depth 1).
    const ortho = [16]f32{ 0.5, 0, 0, 0, 0, 0.5, 0, 0, 0, 0, -0.25, 0, 0, 0, -0.25, 1 };
    try std.testing.expect(svc.frustum(ortho, color));
    try std.testing.expectEqual(@as(usize, 24), svc.depth_vertices.items.len);
    try expectNear(.{ -2, -2, -1 }, svc.depth_vertices.items[0].pos);
    try expectNear(.{ -2, -2, -5 }, svc.depth_vertices.items[2].pos);
    try std.testing.expect(!svc.frustum(@splat(0), color));
    try std.testing.expectEqual(@as(usize, 24), svc.depth_vertices.items.len);
}

test "cylinder keeps its radius between two flat caps" {
    var svc = gizmos.GizmoService.init(std.testing.allocator);
    defer svc.deinit();
    svc.cylinder(.{ 1, 0, 0 }, .{ 1, 0, 4 }, 0.5, 12, .{ 1, 1, 1, 1 });
    // Two caps of 12 segments and four lines along the side.
    try std.testing.expectEqual(@as(usize, (12 * 2 + 4) * 2), svc.depth_vertices.items.len);
    for (svc.depth_vertices.items) |v| {
        const x = v.pos[0] - 1;
        try std.testing.expectApproxEqAbs(@as(f32, 0.5), @sqrt(x * x + v.pos[1] * v.pos[1]), 1e-4);
        try std.testing.expect(@abs(v.pos[2]) < 1e-4 or @abs(v.pos[2] - 4) < 1e-4);
    }
}

test "gizmo text faces the camera, aligns and wraps lines" {
    var svc = gizmos.GizmoService.init(std.testing.allocator);
    defer svc.deinit();
    const color = [4]f32{ 1, 1, 1, 1 };
    // 'L' is two segments from (0, cap) down to the baseline and 4 units right.
    svc.textWith(.{ 1, 1, 1 }, color, "L", .{ .height = 0.6, .alignment = .left });
    try std.testing.expectEqual(@as(usize, 0), svc.depth_vertices.items.len);
    svc.expandBillboards(.{ 0, 0, 1 }, .{ 0, 1, 0 });
    try std.testing.expectEqual(@as(usize, 4), svc.depth_vertices.items.len);
    try expectNear(.{ 1, 1.6, 1 }, svc.depth_vertices.items[0].pos);
    try expectNear(.{ 1, 1, 1.4 }, svc.depth_vertices.items[3].pos);
    svc.expandBillboards(.{ 0, 0, 1 }, .{ 0, 1, 0 });
    try std.testing.expectEqual(@as(usize, 4), svc.depth_vertices.items.len);

    svc.depth_vertices.clearRetainingCapacity();
    svc.textOriented(.{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }, color, "\nL", .{ .height = 6, .alignment = .center });
    try expectNear(.{ -2, -3, 0 }, svc.depth_vertices.items[0].pos);
    try expectNear(.{ 2, -9, 0 }, svc.depth_vertices.items[3].pos);
}

test "infinite grid snaps to the camera cell, fades with distance, and skips fully faded lines" {
    var svc = gizmos.GizmoService.init(std.testing.allocator);
    defer svc.deinit();

    // Centre at x = 0.4, z = -0.2 with unit spacing: origin snaps to (0, -1). With 4 cells per side and a fade of
    // 3 units, the lines at x in {-2..3} and z in {-3..2} survive: 6 + 6 = 12 lines, 24 vertices.
    svc.infiniteGrid(.{ 0.4, 0, -0.2 }, 1.0, 4, 3.0, .{ 1, 1, 1, 1 });
    try std.testing.expectEqual(@as(usize, 24), svc.depth_vertices.items.len);

    // The brightest line is the z = 0 line, 0.2 units from the centre: alpha 1 - 0.2 / 3.
    var max_alpha: f32 = 0;
    for (svc.depth_vertices.items) |v| {
        try std.testing.expect(v.color[3] > 0 and v.color[3] <= 1);
        max_alpha = @max(max_alpha, v.color[3]);
    }
    try std.testing.expectApproxEqAbs(@as(f32, 1.0 - 0.2 / 3.0), max_alpha, 1e-4);

    // Every line stays on the snapped grid: x and z coordinates are whole numbers.
    for (svc.depth_vertices.items) |v| {
        const on_x = @abs(v.pos[0] - @round(v.pos[0])) < 1e-4;
        const on_z = @abs(v.pos[2] - @round(v.pos[2])) < 1e-4;
        try std.testing.expect(on_x or on_z);
    }

    // Bad parameters draw nothing.
    svc.depth_vertices.clearRetainingCapacity();
    svc.infiniteGrid(.{ 0, 0, 0 }, 0, 4, 3.0, .{ 1, 1, 1, 1 });
    svc.infiniteGrid(.{ 0, 0, 0 }, 1.0, 4, std.math.nan(f32), .{ 1, 1, 1, 1 });
    try std.testing.expectEqual(@as(usize, 0), svc.depth_vertices.items.len);
}

test "axis drag maps pointer rays to a signed distance along the axis" {
    const origin = [3]f32{ 0, 0, 0 };
    const x_axis = [3]f32{ 1, 0, 0 };
    // A camera at z = 10 looks down -z. Its rays through x = 1 and x = 3 on the z = 0 plane hit the axis at
    // those points.
    const start = [2][3]f32{ .{ 0, 0, 10 }, .{ 1, 0, -10 } };
    const now = [2][3]f32{ .{ 0, 0, 10 }, .{ 3, 0, -10 } };
    const s0 = gizmos.closestAxisParameter(origin, x_axis, start[0], start[1]).?;
    try std.testing.expectApproxEqAbs(@as(f32, 1), s0, 1e-4);
    const delta = gizmos.axisDragDelta(origin, x_axis, start, now).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), delta, 1e-4);

    // A non-unit axis gives the same distance along the same line.
    const delta_scaled = gizmos.axisDragDelta(origin, .{ 4, 0, 0 }, start, now).?;
    try std.testing.expectApproxEqAbs(@as(f32, 2), delta_scaled, 1e-4);

    // A ray parallel to the axis, or a degenerate axis, gives no answer instead of a number.
    try std.testing.expect(gizmos.axisDragDelta(origin, x_axis, start, .{ .{ 0, 1, 0 }, .{ 1, 0, 0 } }) == null);
    try std.testing.expect(gizmos.axisDragDelta(origin, .{ 0, 0, 0 }, start, now) == null);
}

test "axis drag through a camera moves along the axis in the direction of the pointer" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try app.registerModule(camera.module());
    try app.initialize();

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0, .viewport = .{ .physical_size = .{ 800, 600 } } });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.tick(1.0 / 60.0);
    const cam = app.world.get(cam_e, camera.Camera).?.*;

    const center = [2]f32{ 400, 300 };
    const right = [2]f32{ 450, 300 };
    // The camera looks down -z, so +x is to the right on screen: a drag right moves the object along +x.
    const forward = gizmos.axisDragFromViewport(cam, .{ 0, 0, 0 }, .{ 1, 0, 0 }, center, right).?;
    try std.testing.expect(forward > 0);
    const back = gizmos.axisDragFromViewport(cam, .{ 0, 0, 0 }, .{ 1, 0, 0 }, right, center).?;
    try std.testing.expectApproxEqAbs(-forward, back, 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), gizmos.axisDragFromViewport(cam, .{ 0, 0, 0 }, .{ 1, 0, 0 }, center, center).?, 1e-5);

    // An axis that points at the camera is parallel to the centre ray, so the drag has no answer.
    try std.testing.expect(gizmos.axisDragFromViewport(cam, .{ 0, 0, 0 }, .{ 0, 0, 1 }, center, right) == null);
}

test "AxisDrag keeps the start coordinate, follows the pointer, and stops after end" {
    const allocator = std.testing.allocator;
    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try app.registerModule(camera.module());
    try app.initialize();

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0, .viewport = .{ .physical_size = .{ 800, 600 } } });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));
    try app.tick(1.0 / 60.0);
    const cam = app.world.get(cam_e, camera.Camera).?.*;

    var drag = gizmos.AxisDrag{};
    const center = [2]f32{ 400, 300 };
    try std.testing.expectEqual(@as(?f32, null), drag.update(cam, center));

    // The object sits at x = 2 when the drag starts, so no movement keeps it there.
    drag.begin(.{ 0, 0, 0 }, .{ 1, 0, 0 }, center, 2.0);
    try std.testing.expectApproxEqAbs(@as(f32, 2), drag.update(cam, center).?, 1e-4);

    // Dragging right moves the coordinate up. The drag stays relative to the start, not to the last frame.
    const moved = drag.update(cam, .{ 450, 300 }).?;
    try std.testing.expect(moved > 2.0);
    try std.testing.expectApproxEqAbs(moved, drag.update(cam, .{ 450, 300 }).?, 1e-6);

    drag.end();
    try std.testing.expectEqual(@as(?f32, null), drag.update(cam, .{ 450, 300 }));

    var session = gizmos.TransformGizmoSession{ .center = .{ 0, 0, 0 }, .size = 1, .snap = 0.5 };
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const picked = session.pickAxis(identity, .{ 800, 600 }, .{ 500, 300 });
    try std.testing.expect(picked == 0 or picked <= 3);
    session.begin(cam, 1, center, 2.0);
    const snapped = session.update(cam, .{ 450, 300 }).?;
    try std.testing.expectApproxEqAbs(snapped, @round(snapped / 0.5) * 0.5, 1e-4);
    const undo = session.end(snapped).?;
    try std.testing.expectEqual(@as(u8, 1), undo.axis);
    try std.testing.expectEqual(@as(f32, 2), undo.before);
}

test "gizmo moves a child of a rotated parent, cancels, undoes, and uses an oblique camera" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(scene.module());
    try app.registerModule(camera.module());
    try app.initialize();
    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0, .viewport = .{ .physical_size = .{ 800, 600 } } });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 100.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 3, 2, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    const parent = try app.world.spawn();
    const half = std.math.pi / 4.0;
    try app.world.set(parent, scene.incremental.LocalTransform3D, .{
        .rotation = .{ 0, @sin(half), 0, @cos(half) },
    });
    const child = try app.world.spawn();
    try app.world.set(child, scene.incremental.LocalTransform3D, .{ .translation = .{ 1.5, 0, 0 } });
    try scene.graph.reparent(&app.world, child, parent, .{});
    try app.tick(1.0 / 60.0);
    const cam = app.world.get(cam_e, camera.Camera).?.*;

    const start_global = app.world.getConst(child, scene.incremental.GlobalTransform3D).?.*;
    const start_world = [3]f32{ start_global.m[12], start_global.m[13], start_global.m[14] };
    try std.testing.expectApproxEqAbs(@as(f32, 0), start_world[0], 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, -1.5), start_world[2], 1e-4);

    var session = gizmos.TransformGizmoSession{ .center = start_world, .size = 1, .snap = 0 };
    session.begin(cam, 3, .{ 400, 300 }, 1.5);
    const dragged = session.update(cam, .{ 400, 240 }) orelse return error.GizmoDragUnresolved;
    try std.testing.expect(dragged != 1.5);
    app.world.get(child, scene.incremental.LocalTransform3D).?.translation[0] = dragged;
    try app.tick(1.0 / 60.0);
    const dragged_global = app.world.getConst(child, scene.incremental.GlobalTransform3D).?.*;
    try std.testing.expect(dragged_global.m[14] != start_world[2]);

    const restored = session.cancel().?;
    try std.testing.expectEqual(@as(f32, 1.5), restored);
    app.world.get(child, scene.incremental.LocalTransform3D).?.translation[0] = restored;
    try app.tick(1.0 / 60.0);
    const cancelled = app.world.getConst(child, scene.incremental.GlobalTransform3D).?.*;
    try std.testing.expectApproxEqAbs(start_world[2], cancelled.m[14], 1e-4);
    try std.testing.expectEqual(@as(?f32, null), session.update(cam, .{ 400, 240 }));

    session.center = start_world;
    session.begin(cam, 3, .{ 400, 300 }, 1.5);
    const moved = session.update(cam, .{ 400, 240 }) orelse return error.GizmoDragUnresolved;
    try std.testing.expect(moved != 1.5);
    app.world.get(child, scene.incremental.LocalTransform3D).?.translation[0] = moved;
    try app.tick(1.0 / 60.0);
    const moved_global = app.world.getConst(child, scene.incremental.GlobalTransform3D).?.*;
    try std.testing.expect(moved_global.m[14] != start_world[2]);
    const undo = session.end(moved).?;
    try std.testing.expectEqual(@as(f32, 1.5), undo.before);
    try std.testing.expectEqual(moved, undo.after);
    app.world.get(child, scene.incremental.LocalTransform3D).?.translation[0] = undo.before;
    try app.tick(1.0 / 60.0);
    const undone = app.world.getConst(child, scene.incremental.GlobalTransform3D).?.*;
    try std.testing.expectApproxEqAbs(start_world[2], undone.m[14], 1e-4);
}
