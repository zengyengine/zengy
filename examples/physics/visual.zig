//! Visual 3D Physics Testbed (`examples/physics/visual.zig`).
//!
//! Data-driven 6-scene interactive physics showcase loading JSON definitions from
//! `examples/physics/scenes/*.json` with Plume UI navigation (`Tab` / Dropdown / `F1`),
//! FreeCamera (`WASD/QE + Shift + RMB`), and 3D debug gizmos:
//!   1. Gravity Scale & Bounce + Radial Explosion (`overlapSphere` + `applyEntityImpulse`)
//!   2. Kinematic Elevator Platform & Stacking
//!   3. Sensor Trigger Volume & Contact/Sensor Events
//!   4. Force Fields (Wind + Updraft) & Mass Ratio (`ExternalForce` + `MassProperties`)
//!   5. Spatial Queries & Collision Layers (Sweeping `raycast` + `QueryFilter.layers`)
//!   6. Locked Axes & Impulse Cannon (`LockedAxes` + `ExternalImpulse`)
//!
//! Run with: `zig build run-visual-physics -Dzengy-profile=desktop`

const std = @import("std");
const zengy = @import("zengy");
const engine = @import("engine");
const scene = @import("scene");
const LocalTransform3D = scene.incremental.LocalTransform3D;
const physics = @import("physics");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const draw_2d = @import("draw_2d");
const gpu_3d = @import("gpu_3d");
const input = @import("input");
const camera = @import("camera");
const render_3d = @import("render_3d");
const gizmos = @import("gizmos");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const ReferenceBackend = @import("helpers/reference_backend.zig").ReferenceBackend;
const scene_loader = @import("helpers/scene_loader.zig");

const SceneMode = enum {
    explosion,
    kinematic,
    sensor,
    force_field,
    raycast,
    cannon,

    fn fromStr(s: []const u8) SceneMode {
        if (std.mem.eql(u8, s, "kinematic")) return .kinematic;
        if (std.mem.eql(u8, s, "sensor")) return .sensor;
        if (std.mem.eql(u8, s, "force_field")) return .force_field;
        if (std.mem.eql(u8, s, "raycast")) return .raycast;
        if (std.mem.eql(u8, s, "cannon")) return .cannon;
        return .explosion;
    }
};

const VisualPhysicsState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input_service: *window.InputService,
    window_service: *window.WindowService,
    tree: *ui_core.UiTree,
    widget_manager: *ui_widgets.WidgetManager,
    theme: *ui_plume.UiTheme,
    rt: graphics.RenderTargetHandle,
    gpu_cube: gpu_3d.MeshHandle,
    cube_bounds_radius: f32,
    cam_entity: engine.EntityHandle,

    plume_root: usize = 0,
    plume_visible: bool = true,
    scene_select: ui_plume.controls.overlays.SelectHandles = undefined,
    action_buttons: [3]ui_plume.controls.button.ButtonStyleMeta = undefined,
    pause_toggle: ui_plume.controls.toggles.ToggleVisualMeta = undefined,
    gizmo_toggle: ui_plume.controls.toggles.ToggleVisualMeta = undefined,
    gravity_slider: ui_plume.controls.inputs.SliderVisualMeta = undefined,

    scene_index: usize = 0,
    mode: SceneMode = .explosion,
    scene_name_buf: [64]u8 = @splat(0),
    scene_name_len: usize = 0,
    scene_desc_buf: [160]u8 = @splat(0),
    scene_desc_len: usize = 0,
    spawned: std.ArrayList(scene_loader.SpawnedEntity) = .empty,

    elapsed: f32 = 0.0,
    paused: bool = false,
    show_gizmos: bool = true,
    platform_paused: bool = false,
    wind_dir: f32 = 1.0,
    ray_layer_idx: usize = 0,
    sensor_active_hits: u32 = 0,
    last_ray_hit: ?physics.RaycastHit = null,
    ray_origin: [3]f32 = .{ 0, 1.5, 4.5 },
    ray_dir: [3]f32 = .{ 0, 0, -1 },

    hud1: [160]u8 = @splat(0),
    hud1_len: usize = 0,
    hud2: [160]u8 = @splat(0),
    hud2_len: usize = 0,

    pub fn deinit(self: *VisualPhysicsState) void {
        self.spawned.deinit(self.allocator);
    }
};

fn syncSelectLabel(st: *VisualPhysicsState, idx: usize) void {
    st.scene_select.selected_idx = idx;
    if (st.tree.resolveId(st.scene_select.menu_handles.trigger.node)) |ti| {
        st.tree.setNodeText(ti, scene_loader.SCENE_LABELS[idx]) catch {};
    }
}

fn loadJsonScene(st: *VisualPhysicsState, world: *engine.World, index: usize) !void {
    scene_loader.despawnAll(world, &st.spawned);

    const idx = index % scene_loader.SCENE_FILES.len;
    const parsed = try scene_loader.parseScene(st.allocator, idx);
    defer parsed.deinit();
    const spec = parsed.value;

    st.scene_index = idx;
    st.mode = SceneMode.fromStr(spec.mode);
    st.elapsed = 0.0;
    st.platform_paused = false;
    st.sensor_active_hits = 0;
    st.last_ray_hit = null;

    const nlen = @min(spec.name.len, st.scene_name_buf.len);
    @memcpy(st.scene_name_buf[0..nlen], spec.name[0..nlen]);
    st.scene_name_len = nlen;

    const dlen = @min(spec.description.len, st.scene_desc_buf.len);
    @memcpy(st.scene_desc_buf[0..dlen], spec.description[0..dlen]);
    st.scene_desc_len = dlen;

    try scene_loader.spawnPhysicsBodies(st.allocator, world, spec, &st.spawned);

    // Attach render_3d components to every spawned physics entity.
    for (st.spawned.items) |rec| {
        try world.set(rec.entity, render_3d.Transform3D, .{
            .position = rec.start_pos,
            .scale = .{
                rec.half_extents[0] * 2.0,
                rec.half_extents[1] * 2.0,
                rec.half_extents[2] * 2.0,
            },
        });
        const max_he = @max(rec.half_extents[0], @max(rec.half_extents[1], rec.half_extents[2]));
        try world.set(rec.entity, render_3d.MeshRef, .{
            .mesh_asset = @bitCast(st.gpu_cube),
            .material_id = 0,
            .bounds_radius = st.cube_bounds_radius * max_he * 2.0,
            .color = rec.base_color,
        });
    }

    if (world.get(st.cam_entity, camera.CameraPose)) |pose| {
        pose.* = camera.CameraPose.lookAt(spec.camera_pos, spec.camera_target, .{ 0, 1, 0 });
    }
    if (world.get(st.cam_entity, camera.FreeCamera)) |fc| {
        fc.state.initialized = false;
    }
    syncSelectLabel(st, idx);
}

fn triggerSceneAction(st: *VisualPhysicsState, world: *engine.World, svc: *physics.PhysicsService) void {
    switch (st.mode) {
        .explosion => {
            const exp_center = [3]f32{ 0.0, 0.5, 0.0 };
            var hits: [16]physics.OverlapHit = undefined;
            if (svc.overlapSphere(exp_center, 7.0, .{}, &hits)) |res| {
                for (hits[0..res.count]) |hit| {
                    const target = hit.entity;
                    const xf = world.getConst(target, LocalTransform3D) orelse continue;
                    const dx = xf.translation[0] - exp_center[0];
                    const dy = (xf.translation[1] - exp_center[1]) + 1.8;
                    const dz = xf.translation[2] - exp_center[2];
                    const len = @sqrt(dx * dx + dy * dy + dz * dz);
                    const strength: f32 = 9.5;
                    const dir: [3]f32 = if (len > 1e-4) .{ dx / len, dy / len, dz / len } else .{ 0, 1, 0 };
                    svc.applyEntityImpulse(target, .{
                        dir[0] * strength,
                        dir[1] * strength,
                        dir[2] * strength,
                    }) catch {};
                }
            } else |_| {}
        },
        .kinematic => {
            st.platform_paused = !st.platform_paused;
        },
        .sensor => {
            for (st.spawned.items) |rec| {
                if (std.mem.eql(u8, rec.tagSlice(), "crate")) {
                    svc.teleport(world, rec.entity, .{ .pos = rec.start_pos, .rot = .{ 0, 0, 0, 1 } }) catch {};
                    svc.setEntityVelocity(world, rec.entity, .{}) catch {};
                }
            }
        },
        .force_field => {
            st.wind_dir = -st.wind_dir;
        },
        .raycast => {
            st.ray_layer_idx = (st.ray_layer_idx + 1) % 4;
        },
        .cannon => {
            for (st.spawned.items) |rec| {
                const tag = rec.tagSlice();
                if (std.mem.eql(u8, tag, "slider")) {
                    const dir_x: f32 = if (world.getConst(rec.entity, LocalTransform3D)) |xf|
                        (if (xf.translation[0] > 0) -10.0 else 10.0)
                    else
                        10.0;
                    _ = world.set(rec.entity, physics.ExternalImpulse, .{ .impulse = .{ dir_x, 0, 0 } }) catch {};
                } else if (std.mem.eql(u8, tag, "piston")) {
                    _ = world.set(rec.entity, physics.ExternalImpulse, .{ .impulse = .{ 0, 10.5, 0 } }) catch {};
                } else if (std.mem.eql(u8, tag, "free_crate")) {
                    _ = world.set(rec.entity, physics.ExternalImpulse, .{ .impulse = .{ -3.0, 9.0, 2.0 } }) catch {};
                }
            }
        },
    }
}

fn physicsSceneFixedSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(VisualPhysicsState) orelse return;
    if (st.paused) return;

    const dt = ctx.fixedDeltaSeconds();
    st.elapsed += dt;

    switch (st.mode) {
        .kinematic => {
            if (!st.platform_paused) {
                for (st.spawned.items) |rec| {
                    if (std.mem.eql(u8, rec.tagSlice(), "platform")) {
                        if (ctx.world.get(rec.entity, LocalTransform3D)) |xf| {
                            xf.translation[1] = 1.6 + @sin(st.elapsed * 1.6) * 1.15;
                        }
                    }
                }
            }
        },
        .force_field => {
            for (st.spawned.items) |rec| {
                if (!std.mem.eql(u8, rec.tagSlice(), "crate")) continue;
                const xf = ctx.world.getConst(rec.entity, LocalTransform3D) orelse continue;
                var fx: f32 = st.wind_dir * 7.5;
                var fy: f32 = 0.0;
                // Central updraft zone when |x| < 1.8 and y < 4.5.
                if (@abs(xf.translation[0]) < 1.8 and xf.translation[1] < 4.5) {
                    fy = 11.0;
                }
                // Soft side containment force so crates stay on screen.
                if (xf.translation[0] > 4.2) fx = -14.0;
                if (xf.translation[0] < -4.2) fx = 14.0;
                try ctx.world.set(rec.entity, physics.ExternalForce, .{ .force = .{ fx, fy, 0.0 } });
            }
        },
        .raycast => {
            const svc = ctx.resources.get(physics.PhysicsService) orelse return;
            const angle = @sin(st.elapsed * 1.2) * 0.72;
            st.ray_origin = .{ 0.0, 1.5, 4.5 };
            st.ray_dir = .{ @sin(angle), 0.0, -@cos(angle) };
            const mask: u32 = switch (st.ray_layer_idx) {
                1 => 1,
                2 => 2,
                3 => 4,
                else => 1 | 2 | 4,
            };
            st.last_ray_hit = svc.raycast(.{
                .origin = st.ray_origin,
                .direction = st.ray_dir,
                .max_distance = 14.0,
                .filter = .{ .layers = mask },
            }) catch null;
        },
        else => {},
    }
}

fn addLabel(tree: *ui_core.UiTree, parent: usize, text: []const u8, scale: f32) !void {
    _ = try tree.createNode(parent, .{
        .id = "",
        .kind = .label,
        .text = text,
        .style = .{
            .min_height = 18,
            .padding = 1,
            .font_scale = scale,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    });
}

fn createPlumePanel(st: *VisualPhysicsState) !void {
    st.plume_root = try st.tree.createNode(null, .{
        .id = "physics-controls",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .position = .absolute,
            .top = 16,
            .right = 16,
            .width = 340,
            .max_height = 540,
            .padding = 14,
            .gap = 6,
            .layer = .overlay,
            .clip_children = true,
            .bg_color = st.theme.color(.window_bg, .higher),
            .border_color = st.theme.color(.field_border, .higher),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    });

    try addLabel(st.tree, st.plume_root, "Physics Testbed (JSON)", 2.2);
    try addLabel(st.tree, st.plume_root, "Tab: Next | 1-6: Jump | F1: Menu | RMB+WASD/QE: Fly", 1.25);

    try addLabel(st.tree, st.plume_root, "Scene Selector (Dropdown)", 1.65);
    st.scene_select = try ui_plume.controls.overlays.select(
        st.tree,
        st.widget_manager,
        st.theme,
        st.plume_root,
        &scene_loader.SCENE_LABELS,
        0,
        "scene_pick",
        .floating,
    );

    const btn_row = try st.tree.createNode(st.plume_root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .gap = 4,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    });
    st.action_buttons[0] = try ui_plume.controls.button.button(st.tree, st.widget_manager, st.theme, btn_row, .{
        .label = "Next [Tab]",
        .width_spec = .{ .grow = 1 },
        .tag = "next_scene",
    });
    st.action_buttons[1] = try ui_plume.controls.button.button(st.tree, st.widget_manager, st.theme, btn_row, .{
        .label = "Action [Space]",
        .width_spec = .{ .grow = 1 },
        .tag = "scene_action",
    });
    st.action_buttons[2] = try ui_plume.controls.button.button(st.tree, st.widget_manager, st.theme, btn_row, .{
        .label = "Reset [R]",
        .width_spec = .{ .grow = 1 },
        .tag = "reload_scene",
    });

    const pause_row = try st.tree.createNode(st.plume_root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .align_items = .center,
            .justify_content = .space_between,
            .min_height = 26,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    });
    try addLabel(st.tree, pause_row, "Pause simulation", 1.55);
    st.pause_toggle = try ui_plume.controls.toggles.toggleSwitch(st.tree, st.widget_manager, st.theme, pause_row, .{
        .checked = false,
        .tag = "pause_sim",
    });

    const gizmo_row = try st.tree.createNode(st.plume_root, .{
        .id = "",
        .kind = .panel,
        .style = .{
            .direction = .row,
            .align_items = .center,
            .justify_content = .space_between,
            .min_height = 26,
            .padding = 0,
            .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 },
        },
    });
    try addLabel(st.tree, gizmo_row, "Debug gizmos", 1.55);
    st.gizmo_toggle = try ui_plume.controls.toggles.toggleSwitch(st.tree, st.widget_manager, st.theme, gizmo_row, .{
        .checked = true,
        .tag = "show_gizmos",
    });

    try addLabel(st.tree, st.plume_root, "Gravity Y (m/s^2)", 1.55);
    st.gravity_slider = try ui_plume.controls.inputs.slider(st.tree, st.widget_manager, st.theme, st.plume_root, .{
        .value = -9.81,
        .min = -20.0,
        .max = 2.0,
        .step = 0.5,
        .precision = 2,
        .tag = "gravity_y",
    });

    st.tree.layoutTree(1280, 720);
}

fn updateVisualPhysicsSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(VisualPhysicsState) orelse return;
    const svc = ctx.resources.get(physics.PhysicsService) orelse return;
    const keys = ctx.resources.get(input.KeyInput) orelse return;

    if (keys.justPressed(.f1)) st.plume_visible = !st.plume_visible;
    if (st.plume_root < st.tree.nodes.items.len) {
        st.tree.nodes.items[st.plume_root].style.visible = st.plume_visible;
    }

    if (keys.justPressed(.tab)) {
        try loadJsonScene(st, ctx.world, st.scene_index + 1);
    } else if (keys.justPressed(.digit_1)) {
        try loadJsonScene(st, ctx.world, 0);
    } else if (keys.justPressed(.digit_2)) {
        try loadJsonScene(st, ctx.world, 1);
    } else if (keys.justPressed(.digit_3)) {
        try loadJsonScene(st, ctx.world, 2);
    } else if (keys.justPressed(.digit_4)) {
        try loadJsonScene(st, ctx.world, 3);
    } else if (keys.justPressed(.digit_5)) {
        try loadJsonScene(st, ctx.world, 4);
    } else if (keys.justPressed(.digit_6)) {
        try loadJsonScene(st, ctx.world, 5);
    } else if (keys.justPressed(.key_r)) {
        try loadJsonScene(st, ctx.world, st.scene_index);
    }

    if (keys.justPressed(.space)) {
        triggerSceneAction(st, ctx.world, svc);
    }

    // Plume UI layout & widget events.
    const px = window_sdl3.pixelSize(st.app);
    const dpi = if (px) |p| (if (p.dpi_scale > 0) p.dpi_scale else 1.0) else 1.0;
    const w: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280;
    const h: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720;

    if (st.plume_visible) {
        st.tree.layoutTree(w, h);
        try st.widget_manager.processFrameWithDt(st.tree, st.input_service, st.window_service, w, h, ctx.dt * 1000.0);
        for (st.action_buttons) |b| ui_plume.controls.button.syncButtonStyle(st.tree, st.theme, b);
        ui_plume.controls.toggles.syncToggleStyle(st.tree, st.theme, st.pause_toggle);
        ui_plume.controls.toggles.syncToggleStyle(st.tree, st.theme, st.gizmo_toggle);
        ui_plume.controls.inputs.syncSlider(st.tree, st.widget_manager, st.theme, st.gravity_slider);

        for (st.widget_manager.eventsSlice()) |ev| {
            if (ev.payload == .activate) {
                if (std.mem.eql(u8, ev.tag, "next_scene")) {
                    try loadJsonScene(st, ctx.world, st.scene_index + 1);
                } else if (std.mem.eql(u8, ev.tag, "scene_action")) {
                    triggerSceneAction(st, ctx.world, svc);
                } else if (std.mem.eql(u8, ev.tag, "reload_scene")) {
                    try loadJsonScene(st, ctx.world, st.scene_index);
                } else if (std.mem.eql(u8, ev.tag, "scene_pick")) {
                    if (st.tree.resolveId(ev.node)) |ni| {
                        const txt = st.tree.nodes.items[ni].text;
                        for (scene_loader.SCENE_LABELS, 0..) |lbl, idx| {
                            if (std.mem.eql(u8, txt, lbl)) {
                                try loadJsonScene(st, ctx.world, idx);
                                break;
                            }
                        }
                    }
                }
            } else if (ev.payload == .value_f64 and std.mem.eql(u8, ev.tag, "gravity_y")) {
                svc.config.gravity[1] = @floatCast(ev.payload.value_f64);
            }
        }

        if (st.tree.resolveId(st.pause_toggle.root)) |idx| {
            st.paused = st.tree.nodes.items[idx].checked;
        }
        if (st.tree.resolveId(st.gizmo_toggle.root)) |idx| {
            st.show_gizmos = st.tree.nodes.items[idx].checked;
        }
        st.tree.layoutTree(w, h);
    }

    // Highlight hit pillars or active sensors via MeshRef.color, and copy LocalTransform3D -> render_3d.Transform3D.
    for (st.spawned.items) |rec| {
        if (ctx.world.get(rec.entity, render_3d.MeshRef)) |mr| {
            if (st.mode == .raycast and std.mem.eql(u8, rec.tagSlice(), "pillar")) {
                const is_hit = if (st.last_ray_hit) |hit| std.meta.eql(hit.entity, rec.entity) else false;
                mr.color = if (is_hit) .{ 1.0, 0.95, 0.20, 1.0 } else rec.base_color;
            } else if (st.mode == .sensor and rec.is_sensor) {
                mr.color = if (st.sensor_active_hits > 0) .{ 0.15, 0.95, 1.0, 0.70 } else rec.base_color;
            }
        }
        if (ctx.world.getConst(rec.entity, physics.PhysicsInterpolation)) |interp| {
            if (interp.enabled and interp.initialized) {
                if (ctx.world.get(rec.entity, render_3d.Transform3D)) |rxf| {
                    rxf.position = interp.interpolated_pos;
                    rxf.rotation_euler = physics.quatToEuler(interp.interpolated_rot);
                }
                continue;
            }
        }
        if (ctx.world.getConst(rec.entity, LocalTransform3D)) |lxf| {
            if (ctx.world.get(rec.entity, render_3d.Transform3D)) |rxf| {
                rxf.position = lxf.translation;
                rxf.rotation_euler = physics.quatToEuler(lxf.rotation);
            }
        }
    }

    // 3D Debug Gizmos (axes, grid, raycast beam, sensor/explosion/updraft markers).
    if (st.show_gizmos) {
        if (ctx.resources.get(gizmos.GizmoService)) |giz| {
            giz.axes(.{ 0, 0.05, 0 }, 1.5);
            giz.grid(.{ 0, -0.01, 0 }, .{ 16, 16 }, .{ 1.0, 1.0 }, .{ 0.25, 0.35, 0.45, 0.35 });
            switch (st.mode) {
                .explosion => giz.sphere(.{ 0, 0.5, 0 }, 7.0, 24, .{ 1.0, 0.55, 0.2, 0.45 }),
                .sensor => giz.cuboid(.{ 0, 2.5, 0 }, .{ 5.6, 1.3, 4.4 }, if (st.sensor_active_hits > 0) .{ 0.1, 1.0, 1.0, 0.95 } else .{ 0.3, 0.7, 0.8, 0.7 }),
                .force_field => {
                    giz.cuboid(.{ 0, 2.25, 0 }, .{ 3.6, 4.5, 3.6 }, .{ 0.3, 0.95, 0.55, 0.55 });
                    giz.arrow(.{ 0, 3.5, 0 }, .{ st.wind_dir * 2.5, 0, 0 }, .{ 0.4, 0.85, 1.0, 0.9 });
                },
                .raycast => {
                    const end_pt: [3]f32 = if (st.last_ray_hit) |hit|
                        hit.point
                    else
                        .{
                            st.ray_origin[0] + st.ray_dir[0] * 14.0,
                            st.ray_origin[1] + st.ray_dir[1] * 14.0,
                            st.ray_origin[2] + st.ray_dir[2] * 14.0,
                        };
                    giz.lineXray(st.ray_origin, end_pt, if (st.last_ray_hit != null) .{ 1.0, 0.95, 0.2, 1.0 } else .{ 1.0, 0.3, 0.3, 0.85 });
                    if (st.last_ray_hit) |hit| {
                        giz.sphere(hit.point, 0.22, 12, .{ 1.0, 0.95, 0.2, 1.0 });
                    }
                },
                else => {},
            }
        }
    }

    const h1 = std.fmt.bufPrint(
        &st.hud1,
        "{s} (steps: {d}, g_y: {d:.2})",
        .{ st.scene_name_buf[0..st.scene_name_len], svc.step_count, svc.config.gravity[1] },
    ) catch "Physics Showcase";
    st.hud1_len = h1.len;

    const layer_name: []const u8 = switch (st.ray_layer_idx) {
        1 => "RED(1)",
        2 => "GREEN(2)",
        3 => "BLUE(4)",
        else => "ALL",
    };
    const h2 = if (st.mode == .raycast)
        std.fmt.bufPrint(&st.hud2, "{s} | Filter: {s}", .{ st.scene_desc_buf[0..st.scene_desc_len], layer_name }) catch ""
    else
        std.fmt.bufPrint(&st.hud2, "{s}", .{st.scene_desc_buf[0..st.scene_desc_len]}) catch "";
    st.hud2_len = h2.len;
}

fn renderVisualPhysicsSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(VisualPhysicsState) orelse return;
    const r3d = ctx.resources.get(render_3d.Render3DService) orelse return;

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    if (ctx.resources.get(camera.CameraService)) |cam_svc| {
        cam_svc.setPrimaryTargetSize(px_w, px_h);
    }
    r3d.setViewportSize(@floatFromInt(px_w), @floatFromInt(px_h));

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.05, .g = 0.07, .b = 0.11, .a = 1.0 } },
        .{ .text = .{
            .x = 18.0,
            .y = 18.0,
            .content = st.hud1[0..st.hud1_len],
            .color = .{ .r = 0.96, .g = 0.98, .b = 1.0, .a = 1.0 },
        } },
        .{ .text = .{
            .x = 18.0,
            .y = 42.0,
            .content = st.hud2[0..st.hud2_len],
            .color = .{ .r = 0.78, .g = 0.88, .b = 0.98, .a = 1.0 },
        } },
    });

    for (r3d.extracted_draws.items) |draw| {
        const mesh_handle: gpu_3d.MeshHandle = @bitCast(draw.mesh_asset);
        try gpu_3d.queueMeshDraw(st.app, mesh_handle, draw.mvp_matrix.m, draw.color, null);
    }

    if (st.plume_visible) {
        var commands: std.ArrayList(graphics.DrawCommand) = .empty;
        defer commands.deinit(st.allocator);
        try st.tree.paint(st.allocator, &commands);
        try st.gfx.submitDrawCommands(st.rt, commands.items);
    }

    _ = try st.gfx.present(st.rt);
}

fn onSensorEntered(user_data: ?*anyopaque, _: engine.events.EventEnvelope) void {
    const st: *VisualPhysicsState = @ptrCast(@alignCast(user_data orelse return));
    st.sensor_active_hits += 1;
}

fn onSensorExited(user_data: ?*anyopaque, _: engine.events.EventEnvelope) void {
    const st: *VisualPhysicsState = @ptrCast(@alignCast(user_data orelse return));
    if (st.sensor_active_hits > 0) st.sensor_active_hits -= 1;
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    const allocator = gpa.allocator();

    var backend = ReferenceBackend.init(allocator);
    defer backend.deinit();

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{
        .profile = .desktop,
        .renderer = .{ .ui = true, .editor_tools = true },
    });

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy — Visual 3D Physics Testbed (JSON + Tab + F1 Menu)",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.addSystem(.{
        .name = "visual_physics.fixed_logic",
        .stage = .fixed_update,
        .after_sets = &.{physics.SetSyncIn.name},
        .before_sets = &.{physics.SetStep.name},
        .run = physicsSceneFixedSystem,
    });
    try app.addSystem(.{
        .name = "visual_physics.update",
        .stage = .update,
        .after_sets = &.{physics.SetInterpolate.name},
        .run = updateVisualPhysicsSystem,
    });
    try app.addSystem(.{
        .name = "visual_physics.render",
        .stage = .render_extract,
        .after = &.{"render3d.extract"},
        .run = renderVisualPhysicsSystem,
    });

    try app.initialize();

    const svc = app.resources.get(physics.PhysicsService).?;
    try svc.registerBackend(5010, ReferenceBackend.vtable(), &backend);
    defer if (app.resources.get(physics.PhysicsService)) |s| {
        s.unregisterBackend(5010) catch {};
    };

    const i_entry = try app.services.getService("engine.input", 1);
    const input_svc: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const w_entry = try app.services.getService("engine.window", 1);
    const window_svc: *window.WindowService = @ptrCast(@alignCast(@constCast(w_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));

    const tree = ui_core.treeOf(&app) orelse return error.UiTreeUnavailable;
    const mgr = app.resources.get(ui_widgets.WidgetManager) orelse return error.WidgetManagerUnavailable;
    const th = app.resources.get(ui_plume.UiTheme) orelse return error.PlumeThemeUnavailable;
    tree.measure_text_fn = draw_2d.measureTextWidth;
    tree.measure_text_with_font_fn = draw_2d.measureTextWidthWithFont;
    tree.measure_text_ctx = draw_2d.rendererOf(&app);

    var cube = try render_3d.gltf.createCubeMesh(allocator, 0.5);
    defer cube.deinit();
    const gpu_cube = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{});
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0.0, 4.5, 11.5 }, .{ 0.0, 1.5, 0.0 }, .{ 0.0, 1.0, 0.0 }));
    try app.world.set(cam_e, camera.FreeCamera, .{ .walk_speed = 8.0, .run_speed = 16.0 });

    const px = window_sdl3.pixelSize(&app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    const rt = try gfx.createSurface(1, px_w, px_h);

    try app.resources.insert(VisualPhysicsState, .{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx,
        .input_service = input_svc,
        .window_service = window_svc,
        .tree = tree,
        .widget_manager = mgr,
        .theme = th,
        .rt = rt,
        .gpu_cube = gpu_cube,
        .cube_bounds_radius = cube.bounds_radius,
        .cam_entity = cam_e,
    });
    const st = app.resources.get(VisualPhysicsState).?;

    _ = try app.events.subscribe(5010, "physics.sensor_entered", onSensorEntered, st);
    _ = try app.events.subscribe(5010, "physics.sensor_exited", onSensorExited, st);

    try createPlumePanel(st);
    try loadJsonScene(st, &app.world, 0);

    try window_sdl3.runVisualLoop(&app);
    std.debug.print("[visual-physics] closed after {d} frames\n", .{app.diagnostics.frame_count});
}
