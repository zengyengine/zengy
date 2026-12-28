//! Camera and farm interaction demo (`examples/visual-camera/main.zig`).
//!
//! Demonstrates a follow rig, perspective and orthographic views, action mapping
//! shared by keyboard and gamepad, public picking, prompts, and game-owned intents.
//!
//! Controls: `WASD` or left stick to move, mouse wheel to zoom, left click to select,
//! `E` or gamepad A to interact, Space or gamepad X to use a tool on crops,
//! `1`/`2` to switch camera projection, and `F` to enter or leave the house.
//! `3` switches between the follow rig and the orbit controller: middle drag turns, Shift with middle drag pans,
//! the wheel zooms towards the pointer, and `Home` frames the player.
//!
//! Run with: `zig build run-visual-camera` with a desktop profile.

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const wgpu = @import("graphics_wgpu");
const draw_2d = @import("draw_2d");
const gpu_3d = @import("gpu_3d");
const input = @import("input");
const camera = @import("camera");
const render_3d = @import("render_3d");
const picking = zengy.interaction.picking;
const scene = @import("scene");

const DemoAction = enum { Move, Interact, UseTool };
const DemoActions = input.advanced.Mapper(DemoAction);

fn makeDemoActions() !DemoActions {
    var actions = try DemoActions.init(.{ .{ .kind = .vector2, .normalize = true }, .{}, .{} });
    const gameplay = try actions.addContext(.{ .priority = 0 });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .key = .key_d }, .component = .x });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .key = .key_a }, .component = .x, .scale = -1 });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .key = .key_w }, .component = .y, .scale = -1 });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .key = .key_s }, .component = .y });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .gamepad_axis = .{ .axis = .left_stick_x } }, .component = .x, .dead_zone = 0.18 });
    try actions.bind(.{ .action = .Move, .context = gameplay, .control = .{ .gamepad_axis = .{ .axis = .left_stick_y } }, .component = .y, .dead_zone = 0.18, .scale = -1 });
    try actions.bind(.{ .action = .Interact, .context = gameplay, .control = .{ .key = .key_e } });
    try actions.bind(.{ .action = .Interact, .context = gameplay, .control = .{ .gamepad_button = .{ .button = .south } } });
    try actions.bind(.{ .action = .UseTool, .context = gameplay, .control = .{ .key = .space } });
    try actions.bind(.{ .action = .UseTool, .context = gameplay, .control = .{ .gamepad_button = .{ .button = .west } } });
    return actions;
}

const CubeItem = struct {
    entity: engine.EntityHandle,
    name: []const u8,
};

const CropPlot = struct { watered: bool = false };

const VisualCameraState = struct {
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    rt: graphics.RenderTargetHandle,
    cube_mesh: gpu_3d.MeshHandle,
    checker_tex: graphics.TextureId,
    cam_entity: engine.EntityHandle,
    player_entity: engine.EntityHandle,
    floor_entity: engine.EntityHandle,
    actions: DemoActions,
    cubes: [4]CubeItem,
    hovered_idx: ?usize = null,
    inside_house: bool = false,
    /// Rig settings kept while the orbit controller drives the camera.
    rig: camera.CameraRig = .{},
    elapsed: f32 = 0.0,
    hud_buf: [256]u8 = @splat(0),
    hud_len: usize = 0,
};

fn promptForId(prompt_id: u64) []const u8 {
    return switch (prompt_id) {
        1001 => "Water the crop patch",
        1002 => "Open the barn door",
        1003 => "Talk to the neighbor",
        else => "Interact",
    };
}

fn updateDemoSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(VisualCameraState) orelse return;
    const keys = ctx.resources.get(input.KeyInput) orelse return;
    const mouse = ctx.resources.get(input.MouseInput) orelse return;
    const motion = ctx.resources.get(input.AccumulatedMouseMotion) orelse return;

    st.elapsed += ctx.dt;

    // Same movement works with keyboard or the left gamepad stick.
    const player = ctx.world.get(st.player_entity, render_3d.Transform3D) orelse return;
    const input_service = ctx.resources.get(input.BevyInputService) orelse return;
    const raw_input = input_service.win_input orelse return;
    const snapshot = input.advanced.Snapshot.capture(raw_input, input_service.gamepads, true);
    try st.actions.sample(&snapshot, ctx.dt);
    const move = st.actions.state(.Move).value.vector2;
    const move_x = move[0];
    const move_z = move[1];
    const move_len = @sqrt(move_x * move_x + move_z * move_z);
    if (move_len > 1e-4) {
        player.position[0] += move_x / @max(move_len, 1) * 4.0 * ctx.dt;
        player.position[2] += move_z / @max(move_len, 1) * 4.0 * ctx.dt;
        if (ctx.world.get(st.player_entity, scene.incremental.PresentationTransform3D)) |presentation| {
            presentation.m[12] = player.position[0];
            presentation.m[13] = player.position[1];
            presentation.m[14] = player.position[2];
        }
    }
    if (ctx.world.get(st.cam_entity, camera.CameraRig)) |rig| {
        if (@abs(ctx.resources.get(input.AccumulatedMouseScroll).?.delta()[1]) > 0.001) {
            rig.zoomBy(std.math.pow(f32, 0.9, ctx.resources.get(input.AccumulatedMouseScroll).?.delta()[1]));
        }
        if (keys.justPressed(.key_f)) {
            st.inside_house = !st.inside_house;
            const z_offset: f32 = if (st.inside_house) 16 else 0;
            player.position = .{ 0, 0.2, z_offset };
            if (ctx.world.get(st.player_entity, scene.incremental.PresentationTransform3D)) |presentation| {
                presentation.m[12] = player.position[0];
                presentation.m[13] = player.position[1];
                presentation.m[14] = player.position[2];
            }
            if (ctx.world.get(st.cubes[1].entity, render_3d.Transform3D)) |crop| crop.position = .{ -3.2, 0.25, z_offset - 1.0 };
            if (ctx.world.get(st.cubes[2].entity, render_3d.Transform3D)) |door| door.position = .{ 0, 0.6, z_offset - 4 };
            if (ctx.world.get(st.cubes[3].entity, render_3d.Transform3D)) |resident| resident.position = .{ 3.2, 0.6, z_offset - 1.2 };
            if (ctx.world.get(st.floor_entity, render_3d.Transform3D)) |floor| floor.position = .{ 0, -1.2, z_offset };
            rig.target = st.player_entity;
            rig.bounds = if (st.inside_house) .{ .min = .{ -8, 1, 8 }, .max = .{ 8, 15, 32 } } else .{ .min = .{ -18, 1, -20 }, .max = .{ 18, 15, 20 } };
            rig.reset();
        }
    }

    // Let the neighbor stroll while the player explores either area.
    if (ctx.world.get(st.cubes[3].entity, render_3d.Transform3D)) |resident| {
        const room_offset: f32 = if (st.inside_house) 16 else 0;
        resident.position[0] = 3.2 + @cos(st.elapsed * 0.7) * 0.8;
        resident.position[2] = room_offset - 1.2 + @sin(st.elapsed * 0.7) * 0.6;
    }

    // Switch between the follow rig and the orbit controller (3).
    if (keys.justPressed(.digit_3)) {
        if (ctx.world.has(st.cam_entity, camera.OrbitCamera)) {
            _ = try ctx.world.remove(st.cam_entity, camera.OrbitCamera);
            try ctx.world.set(st.cam_entity, camera.CameraRig, st.rig);
        } else if (ctx.world.get(st.cam_entity, camera.CameraRig)) |rig| {
            st.rig = rig.*;
            st.rig.reset();
            _ = try ctx.world.remove(st.cam_entity, camera.CameraRig);
            try ctx.world.set(st.cam_entity, camera.OrbitCamera, .{ .distance = 10 });
        }
    }
    if (keys.justPressed(.home)) {
        if (ctx.world.get(st.cam_entity, camera.OrbitCamera)) |orbit| {
            const projection = ctx.world.get(st.cam_entity, camera.Projection) orelse return;
            const view = ctx.world.getConst(st.cam_entity, camera.Camera) orelse return;
            orbit.frame(projection, view.computed.viewport_size, player.position, 2);
        }
    }

    // Switch Perspective (1) vs Orthographic (2).
    if (keys.justPressed(.digit_1)) {
        try ctx.world.set(st.cam_entity, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0 } });
    } else if (keys.justPressed(.digit_2)) {
        try ctx.world.set(st.cam_entity, camera.Projection, .{ .orthographic = .{ .scaling_mode = .{ .fixed_vertical = 8.0 } } });
    }

    // Use public box picking, then feed the top hit to game-owned interaction rules.
    if (ctx.world.get(st.cam_entity, camera.Camera)) |cam| {
        const ray = cam.viewportToWorld(motion.position());
        const hit = if (ctx.resources.get(picking.PickingService)) |picker|
            try picker.pickTop(ctx.world, ctx.resources, motion.position())
        else
            null;
        st.hovered_idx = null;
        if (hit) |top_hit| {
            for (st.cubes, 0..) |item, i| {
                if (i != 0 and item.entity.index == top_hit.entity.index and item.entity.generation == top_hit.entity.generation) {
                    st.hovered_idx = i;
                    break;
                }
            }
        }
        if (ctx.resources.get(picking.InteractionService)) |interactions| {
            const focus = ctx.resources.get(picking.InputFocus);
            var ui_blocked = if (hit) |top_hit| top_hit.backend_kind == .ui else false;
            if (focus) |f| if (f.hovered_entity) |entity| {
                ui_blocked = ui_blocked or ctx.world.has(entity, picking.PickableUi);
            };
            const pose = ctx.world.get(st.cam_entity, camera.CameraPose) orelse return;
            const ray_origin = if (ray) |world_ray| world_ray.origin else pose.position;
            interactions.updateHover(ctx.world, hit, ray_origin, 8, 1, ui_blocked);
            if (mouse.justPressed(.left)) interactions.selectHovered();
            while (st.actions.nextEvent()) |event| {
                if (event.trigger != .pressed) continue;
                switch (event.action) {
                    .Move => {},
                    .Interact => if (interactions.confirm(ctx.world)) |intent| {
                        std.debug.print("Interaction intent: prompt={d} entity={d}\n", .{ intent.prompt_id, intent.target.index });
                    },
                    .UseTool => if (interactions.confirm(ctx.world)) |intent| {
                        if (intent.prompt_id == 1001) {
                            if (ctx.world.get(intent.target, CropPlot)) |crop| {
                                crop.watered = true;
                                if (ctx.world.get(intent.target, render_3d.MeshRef)) |mesh| {
                                    mesh.color = .{ 0.22, 0.92, 0.42, 1.0 };
                                }
                                std.debug.print("Watered crop patch, target={d}\n", .{intent.target.index});
                            }
                        }
                    },
                }
            }
        }
    }
}

fn renderDemoSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(VisualCameraState) orelse return;
    const cam_svc = ctx.resources.get(camera.CameraService) orelse return;

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    cam_svc.setPrimaryTargetSize(px_w, px_h);

    const cam = ctx.world.get(st.cam_entity, camera.Camera) orelse return;
    const proj_name: []const u8 = if (ctx.world.get(st.cam_entity, camera.Projection)) |p| switch (p.*) {
        .perspective => "Perspective [1]",
        .orthographic => "Orthographic [2]",
    } else "Perspective";
    const target_name: []const u8 = if (st.hovered_idx) |idx| st.cubes[idx].name else "none";
    const prompt: []const u8 = if (ctx.resources.get(picking.InteractionService)) |interactions|
        if (interactions.hovered) |intent| promptForId(intent.prompt_id) else "Move close and aim at a target"
    else
        "Move close and aim at a target";
    const hud = std.fmt.bufPrint(
        &st.hud_buf,
        "{s} {s} | Move: WASD/stick | Zoom: wheel | Target: {s} | Prompt: {s} | E/A interact, Space/X tool | F enter/leave house",
        .{ proj_name, if (st.inside_house) "House" else "Farm", target_name, prompt },
    ) catch "Camera Demo";
    st.hud_len = hud.len;

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.05, .g = 0.07, .b = 0.11, .a = 1.0 } },
        .{ .text = .{
            .x = 18.0,
            .y = 18.0,
            .content = st.hud_buf[0..st.hud_len],
            .color = .{ .r = 0.92, .g = 0.95, .b = 1.0, .a = 1.0 },
        } },
    });

    const vp = render_3d.math3d.Mat4{ .m = cam.computed.clip_from_world };

    // Draw floor + cubes using camera.Camera.computed.clip_from_world + frustum culling.
    var mesh_q = try ctx.query(.{ .read = .{ render_3d.Transform3D, render_3d.MeshRef } });
    defer mesh_q.deinit();
    while (mesh_q.next()) |row| {
        const t = row.read(render_3d.Transform3D);
        const m = row.read(render_3d.MeshRef);

        if (m.bounds_radius > 0.0) {
            const max_scale = @max(@abs(t.scale[0]), @max(@abs(t.scale[1]), @abs(t.scale[2])));
            if (!cam.computed.frustum.containsSphere(t.position, m.bounds_radius * max_scale)) {
                continue;
            }
        }

        var col = m.color;
        if (st.hovered_idx) |s_idx| {
            if (row.entity.index == st.cubes[s_idx].entity.index) {
                col = .{ 1.0, 0.85, 0.25, 1.0 };
            }
        }

        const model = t.toModelMatrix();
        const mvp = render_3d.math3d.Mat4.mul(vp, model);
        const tex: ?graphics.TextureId = if (m.material_id == 1) st.checker_tex else null;
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, mvp.m, col, tex);
    }

    _ = try st.gfx.present(st.rt);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        if (gpa.deinit() == .leak) std.debug.print("[visual-camera] WARNING: memory leak detected\n", .{});
    }
    const allocator = gpa.allocator();

    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop, .renderer = .{ .ui = false } });
    try app.registerModule(picking.module());
    var actions = try makeDemoActions();
    actions.saveDefaults();

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy - Camera & Farm Interaction Demo",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{ .name = "visual_camera.update", .stage = .update, .run = updateDemoSystem });
    try app.scheduler.addSystem(.{ .name = "visual_camera.render", .stage = .render_extract, .run = renderDemoSystem });

    try app.initialize();

    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));

    var cube = try render_3d.gltf.createCubeMesh(allocator, 0.75);
    defer cube.deinit();
    const gpu_cube = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    var tex_pixels: [32 * 32 * 4]u8 = undefined;
    for (0..32) |y| {
        for (0..32) |x| {
            const idx = (y * 32 + x) * 4;
            const checker = ((x / 4) + (y / 4)) % 2 == 0;
            tex_pixels[idx + 0] = if (checker) 245 else 75;
            tex_pixels[idx + 1] = if (checker) 235 else 145;
            tex_pixels[idx + 2] = if (checker) 210 else 230;
            tex_pixels[idx + 3] = 255;
        }
    }
    const checker_tex = try graphics.createTextureRgba8(&app, 32, 32, &tex_pixels);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0 });
    try app.world.set(cam_e, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0 } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(.{ 0.0, 2.4, 7.0 }, .{ 0.0, 0.0, 0.0 }, .{ 0.0, 1.0, 0.0 }));

    const center_cube = try app.world.spawn();
    try app.world.set(center_cube, render_3d.Transform3D, .{ .position = .{ 0.0, 0.2, 0.0 } });
    try app.world.set(center_cube, render_3d.MeshRef, .{
        .mesh_asset = @bitCast(gpu_cube),
        .material_id = 1,
        .bounds_radius = cube.bounds_radius,
        .color = .{ 1.0, 1.0, 1.0, 1.0 },
    });
    var player_pose = scene.incremental.PresentationTransform3D{};
    player_pose.m[13] = 0.2;
    try app.world.set(center_cube, scene.incremental.PresentationTransform3D, player_pose);
    try app.world.set(cam_e, camera.CameraRig, .{ .target = center_cube, .offset = .{ 0, 5.5, 8 }, .look_offset = .{ 0, 0.8, 0 }, .response = 9, .bounds = .{ .min = .{ -18, 1, -20 }, .max = .{ 18, 15, 20 } } });

    const crop_patch = try app.world.spawn();
    try app.world.set(crop_patch, render_3d.Transform3D, .{ .position = .{ 2.8, 0.25, 0.0 }, .scale = .{ 1.5, 0.35, 1.2 } });
    try app.world.set(crop_patch, render_3d.MeshRef, .{
        .mesh_asset = @bitCast(gpu_cube),
        .material_id = 0,
        .bounds_radius = cube.bounds_radius,
        .color = .{ 0.32, 0.72, 0.35, 1.0 },
    });
    try app.world.set(crop_patch, picking.Pickable3D, .{ .half_extents = .{ 0.75, 0.75, 0.75 } });
    try app.world.set(crop_patch, picking.Interactable, .{ .prompt_id = 1001, .range = 5, .priority = 1 });
    try app.world.set(crop_patch, CropPlot, .{});

    const barn_door = try app.world.spawn();
    try app.world.set(barn_door, render_3d.Transform3D, .{ .position = .{ -3.2, 0.6, -2.0 }, .scale = .{ 0.18, 1.8, 1.1 } });
    try app.world.set(barn_door, render_3d.MeshRef, .{
        .mesh_asset = @bitCast(gpu_cube),
        .material_id = 0,
        .bounds_radius = cube.bounds_radius,
        .color = .{ 0.85, 0.42, 0.38, 1.0 },
    });
    try app.world.set(barn_door, picking.Pickable3D, .{ .half_extents = .{ 0.75, 0.75, 0.75 } });
    try app.world.set(barn_door, picking.Interactable, .{ .prompt_id = 1002, .range = 7, .priority = 3 });

    const neighbor = try app.world.spawn();
    try app.world.set(neighbor, render_3d.Transform3D, .{ .position = .{ 3.2, 0.6, -2.0 }, .scale = .{ 0.45, 1.4, 0.45 } });
    try app.world.set(neighbor, render_3d.MeshRef, .{
        .mesh_asset = @bitCast(gpu_cube),
        .material_id = 0,
        .bounds_radius = cube.bounds_radius,
        .color = .{ 0.38, 0.58, 0.92, 1.0 },
    });
    try app.world.set(neighbor, picking.Pickable3D, .{ .half_extents = .{ 0.75, 0.75, 0.75 } });
    try app.world.set(neighbor, picking.Interactable, .{ .prompt_id = 1003, .range = 7, .priority = 2 });

    const floor_cube = try app.world.spawn();
    try app.world.set(floor_cube, render_3d.Transform3D, .{ .position = .{ 0.0, -1.2, 0.0 }, .scale = .{ 7.0, 0.12, 7.0 } });
    try app.world.set(floor_cube, render_3d.MeshRef, .{
        .mesh_asset = @bitCast(gpu_cube),
        .material_id = 0,
        .bounds_radius = cube.bounds_radius,
        .color = .{ 0.20, 0.24, 0.32, 1.0 },
    });

    const px = window_sdl3.pixelSize(&app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    const rt = try gfx.createSurface(1, px_w, px_h);

    try app.resources.insert(VisualCameraState, .{
        .app = &app,
        .gfx = gfx,
        .rt = rt,
        .cube_mesh = gpu_cube,
        .checker_tex = checker_tex,
        .cam_entity = cam_e,
        .player_entity = center_cube,
        .floor_entity = floor_cube,
        .actions = actions,
        .cubes = .{
            .{ .entity = center_cube, .name = "Player" },
            .{ .entity = crop_patch, .name = "Crop patch" },
            .{ .entity = barn_door, .name = "Barn door" },
            .{ .entity = neighbor, .name = "Neighbor" },
        },
    });

    try window_sdl3.runVisualLoop(&app);
}
