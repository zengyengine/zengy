//! Procedural city rendering workload with static infrastructure and moving traffic.
//!
//! Controls: WASD + right mouse drag to fly, Shift to move faster, R to regenerate the city,
//! and Space to pause or resume traffic. The fixed seed keeps the default scene reproducible.
//! Run with: `zig build run-visual-city`. Use `zig build run-renderer-scale` for the fixed 1,024-object benchmark.

const std = @import("std");
const engine = @import("engine");
const zengy = @import("zengy");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const graphics_wgpu = @import("graphics_wgpu");
const gpu_3d = @import("gpu_3d");
const input = @import("input");
const camera = @import("camera");
const render_3d = @import("render_3d");
const draw_2d = @import("draw_2d");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const dev_tools = zengy.diagnostics.tools;

const INITIAL_SEED: u64 = 0x5A_454E_4759;
const GRID_X: usize = 38;
const GRID_Z: usize = 38;
const BLOCK_PITCH: f32 = 7.0;
const ROAD_WIDTH: f32 = 1.7;
const TRAFFIC_MIN_GAP: f32 = 2.8;
const TRAFFIC_BRAKE: f32 = 5.5;
const LAMP_HEAD_COLOR = [4]f32{ 0.92, 0.74, 0.46, 1 };
const LAMP_HEAD_OFF_COLOR = [4]f32{ 0.19, 0.17, 0.13, 1 };

const CityState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    window: *window.WindowService,
    tree: *ui_core.UiTree,
    widget_manager: *ui_widgets.WidgetManager,
    theme: *ui_plume.UiTheme,
    render_target: graphics.RenderTargetHandle,
    cube_mesh: gpu_3d.MeshHandle,
    pedestrian_mesh: gpu_3d.MeshHandle,
    static_entities: std.ArrayList(engine.EntityHandle) = .empty,
    static_buckets: std.ArrayList(StaticMeshBucket) = .empty,
    cars: std.ArrayList(Car) = .empty,
    routes: std.ArrayList(RouteGroup) = .empty,
    pedestrians: std.ArrayList(Pedestrian) = .empty,
    street_lights: std.ArrayList(engine.EntityHandle) = .empty,
    material_cache: std.ArrayList(CityMaterial) = .empty,
    camera_entity: engine.EntityHandle,
    yaw: f32 = 0,
    pitch: f32 = 0,
    elapsed: f32 = 0,
    paused: bool = false,
    seed: u64 = INITIAL_SEED,
    static_instance_count: usize = 0,
    car_count: usize = 0,
    fps_accumulator: f32 = 0,
    fps_frames: u32 = 0,
    fps: f32 = 0,
    frame_ms: f32 = 0,
    frame_time_history: [120]f32 = @splat(0),
    frame_time_head: usize = 0,
    frame_time_count: usize = 0,
    renderer_scale_mode: bool = false,
    plume_root: usize = 0,
    plume_visible: bool = true,
    plume_toggles: [7]ui_plume.controls.toggles.ToggleVisualMeta = undefined,
    plume_sliders: [7]ui_plume.controls.inputs.SliderVisualMeta = undefined,
    fog_controls_root: usize = 0,
    accordions: [3]ui_plume.controls.toggles.ToggleVisualMeta = undefined,
    global_controls_root: usize = 0,
    lighting_controls_root: usize = 0,
    effects_controls_root: usize = 0,
    tonemap_buttons: [4]ui_plume.controls.button.ButtonStyleMeta = undefined,
    sky_buttons: [3]ui_plume.controls.button.ButtonStyleMeta = undefined,
    sun_entity: engine.EntityHandle,
    lamp_mesh_entity: ?engine.EntityHandle = null,
    lamp_on_material: ?render_3d.pbr.MaterialHandle = null,
    lamp_off_material: ?render_3d.pbr.MaterialHandle = null,
    street_lights_enabled: bool = false,
    street_lamp_intensity: f32 = 650,
    lamp_material_intensity: f32 = -1,
    sky_preset: u8 = 0,
    selected_tonemap: u8 = 0,
};

const Car = struct {
    body: engine.EntityHandle,
    cabin: engine.EntityHandle,
    route_bounds: [4]f32,
    lane_offset: f32,
    distance: f32,
    speed: f32,
    current_speed: f32,
    route_id: usize,
    color: [4]f32,
};

const Pedestrian = struct {
    body: engine.EntityHandle,
    head: engine.EntityHandle,
    route_bounds: [4]f32,
    distance: f32,
    speed: f32,
};

const CityMaterial = struct {
    color: [4]f32,
    handle: render_3d.pbr.MaterialHandle,
};

const StaticMeshBucket = struct {
    color: [4]f32 = .{ 0, 0, 0, 0 },
    material: render_3d.pbr.MaterialHandle = .invalid,
    vertices: std.ArrayList(render_3d.gltf.Vertex3D) = .empty,
    indices: std.ArrayList(u32) = .empty,
    entity: ?engine.EntityHandle = null,
    mesh: ?gpu_3d.MeshHandle = null,
    active: bool = false,
};

const Vec3 = [3]f32;

const BlockKind = enum { residential, downtown, park };

const CityPalette = struct {
    walls: [6][4]f32,
    roofs: [6][4]f32,
    foliage: [5][4]f32,
    windows: [4]f32,
};

const RouteGroup = struct {
    bounds: [4]f32,
    lane_offset: f32,
    length: f32,
    first_car: usize,
    car_count: usize,
};

fn updateCity(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(CityState) orelse return;
    state.elapsed += ctx.dt;
    state.frame_time_history[state.frame_time_head] = ctx.dt * 1000.0;
    state.frame_time_head = (state.frame_time_head + 1) % state.frame_time_history.len;
    state.frame_time_count = @min(state.frame_time_count + 1, state.frame_time_history.len);

    if (!state.renderer_scale_mode and state.input.wasKeyPressed(@backingInt(input.KeyCode.key_r))) try regenerate(state, state.seed +% 1);
    if (state.input.wasKeyPressed(@backingInt(input.KeyCode.space))) state.paused = !state.paused;
    const keys = ctx.resources.get(input.KeyInput);
    if (keys) |key_input| if (key_input.justPressed(.f1)) {
        state.plume_visible = !state.plume_visible;
        if (state.plume_root < state.tree.nodes.items.len) state.tree.nodes.items[state.plume_root].style.visible = state.plume_visible;
    };
    updateCityPanel(ctx, state, keys);
    navigateCityCamera(ctx, state);
    state.fps_accumulator += @min(ctx.dt, 0.1);
    state.fps_frames += 1;
    if (state.fps_accumulator >= 0.5) {
        state.fps = @as(f32, @floatFromInt(state.fps_frames)) / state.fps_accumulator;
        state.frame_ms = 1000.0 / @max(state.fps, 0.001);
        state.fps_frames = 0;
        state.fps_accumulator = 0;
    }
    if (state.paused) return;

    for (state.pedestrians.items) |*pedestrian| {
        const width = pedestrian.route_bounds[1] - pedestrian.route_bounds[0];
        const depth = pedestrian.route_bounds[3] - pedestrian.route_bounds[2];
        pedestrian.distance = @mod(pedestrian.distance + pedestrian.speed * @min(ctx.dt, 0.05), 2.0 * (width + depth));
        const p = routePosition(pedestrian.distance, pedestrian.route_bounds, 0);
        if (ctx.world.get(pedestrian.body, render_3d.Transform3D)) |transform| {
            transform.position = .{ p[0], 0.48, p[1] };
            transform.rotation_euler[1] = p[2];
        }
        if (ctx.world.get(pedestrian.head, render_3d.Transform3D)) |transform| {
            transform.position = .{ p[0], 0.98, p[1] };
        }
    }

    for (state.cars.items, 0..) |*car, car_index| {
        const group = state.routes.items[car.route_id];
        var gap = group.length;
        for (state.cars.items[group.first_car .. group.first_car + group.car_count], 0..) |other, offset| {
            const other_index = group.first_car + offset;
            if (other_index == car_index) continue;
            const ahead = @mod(other.distance - car.distance, group.length);
            if (ahead > 0.001 and ahead < gap) gap = ahead;
        }
        const safe_gap = @max(gap - TRAFFIC_MIN_GAP, 0);
        const following_speed = @sqrt(2.0 * TRAFFIC_BRAKE * safe_gap);
        const cruise_speed = @min(car.speed, following_speed);
        const corner_distance = distanceToNextCorner(car.distance, group.bounds);
        const signal_phase = @mod(state.elapsed + @as(f32, @floatFromInt(car.route_id)) * 1.7, 8.0);
        const red_signal = signal_phase < 2.0;
        const braking_distance = car.current_speed * car.current_speed / (2.0 * TRAFFIC_BRAKE) + 1.2;
        const stop_for_signal = red_signal and corner_distance < @max(braking_distance, 1.2);
        const desired_speed = if (stop_for_signal) 0 else cruise_speed;
        const acceleration: f32 = if (desired_speed < car.current_speed) TRAFFIC_BRAKE else 2.2;
        car.current_speed = approach(car.current_speed, desired_speed, acceleration * @min(ctx.dt, 0.05));
        car.distance = @mod(car.distance + car.current_speed * @min(ctx.dt, 0.05), group.length);
        const p = routePosition(car.distance, car.route_bounds, car.lane_offset);
        if (ctx.world.get(car.body, render_3d.Transform3D)) |transform| {
            transform.position = .{ p[0], 0.25, p[1] };
            transform.rotation_euler[1] = p[2];
        }
        if (ctx.world.get(car.cabin, render_3d.Transform3D)) |transform| {
            transform.position = .{ p[0], 0.66, p[1] };
            transform.rotation_euler[1] = p[2];
        }
    }
}

fn createCitySphereMesh(allocator: std.mem.Allocator, radius: f32, stacks: u32, slices: u32) !render_3d.gltf.MeshData {
    var vertices: std.ArrayList(render_3d.gltf.Vertex3D) = .empty;
    errdefer vertices.deinit(allocator);
    var indices: std.ArrayList(u32) = .empty;
    errdefer indices.deinit(allocator);
    for (0..stacks + 1) |i| {
        const v = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(stacks));
        const phi = v * std.math.pi;
        const sin_phi = @sin(phi);
        const cos_phi = @cos(phi);
        for (0..slices + 1) |j| {
            const u = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(slices));
            const theta = u * 2.0 * std.math.pi;
            const nx = sin_phi * @cos(theta);
            const nz = sin_phi * @sin(theta);
            try vertices.append(allocator, .{ .x = nx * radius, .y = cos_phi * radius, .z = nz * radius, .nx = nx, .ny = cos_phi, .nz = nz, .u = u, .v = v });
        }
    }
    const row_stride = slices + 1;
    for (0..stacks) |i| for (0..slices) |j| {
        const a: u32 = @intCast(i * row_stride + j);
        const b: u32 = @intCast((i + 1) * row_stride + j);
        const c: u32 = @intCast((i + 1) * row_stride + j + 1);
        const d: u32 = @intCast(i * row_stride + j + 1);
        try indices.appendSlice(allocator, &.{ a, d, b, d, c, b });
    };
    return .{ .allocator = allocator, .vertices = try vertices.toOwnedSlice(allocator), .indices = try indices.toOwnedSlice(allocator), .bounds_center = .{ 0, 0, 0 }, .bounds_radius = radius };
}

fn navigateCityCamera(ctx: *engine.SystemContext, state: *CityState) void {
    const pose = ctx.world.get(state.camera_entity, camera.CameraPose) orelse return;
    const motion = ctx.resources.get(input.AccumulatedMouseMotion);
    const mouse = ctx.resources.get(input.MouseInput);
    if (mouse) |mouse_input| {
        if (mouse_input.pressed(.right)) {
            if (motion) |mouse_motion| {
                state.yaw += mouse_motion.delta()[0] * 0.0045;
                state.pitch = std.math.clamp(state.pitch - mouse_motion.delta()[1] * 0.0045, -1.48, 1.48);
            }
        }
    }
    const cp = @cos(state.pitch);
    const fwd: Vec3 = .{ @sin(state.yaw) * cp, @sin(state.pitch), -@cos(state.yaw) * cp };
    const right: Vec3 = .{ @cos(state.yaw), 0, @sin(state.yaw) };
    var move: Vec3 = .{ 0, 0, 0 };
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_w))) move = .{ move[0] + fwd[0], move[1] + fwd[1], move[2] + fwd[2] };
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_s))) move = .{ move[0] - fwd[0], move[1] - fwd[1], move[2] - fwd[2] };
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_d))) move = .{ move[0] + right[0], move[1] + right[1], move[2] + right[2] };
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_a))) move = .{ move[0] - right[0], move[1] - right[1], move[2] - right[2] };
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_e))) move[1] += 1;
    if (state.input.isKeyDown(@backingInt(input.KeyCode.key_q))) move[1] -= 1;
    const length = @sqrt(move[0] * move[0] + move[1] * move[1] + move[2] * move[2]);
    if (length > 0.001) {
        const speed: f32 = if (state.input.isKeyDown(225) or state.input.isKeyDown(229)) 50 else 18;
        const step = speed * @min(ctx.dt, 0.05) / length;
        pose.position[0] += move[0] * step;
        pose.position[1] += move[1] * step;
        pose.position[2] += move[2] * step;
    }
    pose.forward = fwd;
}

fn approach(value: f32, target: f32, amount: f32) f32 {
    if (value < target) return @min(value + amount, target);
    return @max(value - amount, target);
}

fn distanceToNextCorner(distance: f32, bounds: [4]f32) f32 {
    const width = bounds[1] - bounds[0];
    const depth = bounds[3] - bounds[2];
    const corners = [_]f32{ width, width + depth, 2 * width + depth, 2 * (width + depth) };
    for (corners) |corner| {
        const remaining = corner - distance;
        if (remaining >= 0) return remaining;
    }
    return 0;
}

fn renderCityOverlay(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(CityState) orelse return;
    const pixel_size = window_sdl3.pixelSize(state.app);
    const width: u32 = if (pixel_size) |size| size.width else 1280;
    const height: u32 = if (pixel_size) |size| size.height else 720;
    if (ctx.resources.get(camera.CameraService)) |camera_service| camera_service.setPrimaryTargetSize(width, height);
    const r3d = ctx.resources.get(render_3d.Render3DService) orelse return;
    r3d.setViewportSize(@floatFromInt(width), @floatFromInt(height));

    try state.gfx.beginFrame(state.render_target);
    try state.gfx.submitDrawCommands(state.render_target, &.{
        .{ .clear = .{ .r = 0.60, .g = 0.73, .b = 0.86, .a = 1 } },
        .{ .rounded_rect = .{ .x = 10, .y = 8, .width = 1160, .height = 58, .color = .{ .r = 0.06, .g = 0.09, .b = 0.13, .a = 0.82 }, .corner_radii = .{ 5, 5, 5, 5 } } },
        .{ .text = .{
            .x = 18,
            .y = 16,
            .content = if (state.renderer_scale_mode) "Renderer Scalability | fixed 1,024-cube scene | WASD + RMB: fly" else "Zengy Procedural City | WASD + RMB: fly | Shift: faster | R: new seed | Space: pause traffic",
            .color = .{ .r = 0.94, .g = 0.96, .b = 0.98, .a = 1 },
        } },
    });
    if (!state.renderer_scale_mode) {
        for (r3d.extracted_draws.items) |draw| {
            const mesh: gpu_3d.MeshHandle = @bitCast(draw.mesh_asset);
            try gpu_3d.queueMeshDraw(state.app, mesh, draw.mvp_matrix.m, draw.color, null);
        }
    }
    const fps_text = if (state.renderer_scale_mode) blk: {
        const profiler = ctx.resources.get(dev_tools.FrameProfilerService);
        const stats: dev_tools.FrameSubmissionStats = if (profiler) |p| p.submission else .{};
        const p50_ms = frameTimePercentileMs(state, 0.50);
        const p95_ms = frameTimePercentileMs(state, 0.95);
        break :blk try std.fmt.allocPrintSentinel(state.allocator, "{d:.0} FPS | frame p50 {d:.2} ms / p95 {d:.2} ms | {d} visible | {d} draw calls | {d} instanced batches / {d} instances | {d} B instance buffer", .{ state.fps, p50_ms, p95_ms, stats.visible_objects, stats.recorded_draw_calls, stats.instanced_batches, stats.instanced_objects, stats.instance_buffer_bytes }, 0);
    } else try std.fmt.allocPrintSentinel(state.allocator, "{d:.0} FPS | {d:.2} ms/frame | {d} static props / {d} batches | {d} cars | {d} pedestrians | {d} visible meshes | {d} culled | seed {d} | traffic {s}", .{ state.fps, state.frame_ms, state.static_instance_count, state.static_entities.items.len, state.car_count, state.pedestrians.items.len, r3d.extracted_draws.items.len, r3d.culled_count, state.seed, if (state.paused) "paused" else "running" }, 0);
    defer state.allocator.free(fps_text);
    try state.gfx.submitDrawCommands(state.render_target, &.{.{ .text = .{
        .x = 18,
        .y = 42,
        .content = fps_text,
        .color = .{ .r = 0.82, .g = 0.88, .b = 0.94, .a = 1 },
    } }});
    if (state.plume_visible) {
        var commands: std.ArrayList(graphics.DrawCommand) = .empty;
        defer commands.deinit(state.allocator);
        try state.tree.paint(state.allocator, &commands);
        try state.gfx.submitDrawCommands(state.render_target, commands.items);
    }
    _ = try state.gfx.present(state.render_target);
}

fn addCityLabel(state: *CityState, parent: usize, text: []const u8, scale: f32) !void {
    _ = try state.tree.createNode(parent, .{ .id = "", .kind = .label, .text = text, .style = .{ .min_height = 18, .padding = 1, .font_scale = scale, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } });
}

fn frameTimePercentileMs(state: *const CityState, percentile: f32) f32 {
    if (state.frame_time_count == 0) return 0;
    var samples: [120]f32 = undefined;
    @memcpy(samples[0..state.frame_time_count], state.frame_time_history[0..state.frame_time_count]);
    std.mem.sort(f32, samples[0..state.frame_time_count], {}, frameTimeLess);
    const p = std.math.clamp(percentile, 0, 1);
    const index: usize = @intFromFloat(@ceil(@as(f64, p) * @as(f64, @floatFromInt(state.frame_time_count - 1))));
    return samples[index];
}

fn frameTimeLess(_: void, a: f32, b: f32) bool {
    return a < b;
}

fn addCityToggle(state: *CityState, parent: usize, index: usize, label: []const u8, tag: []const u8, checked: bool) !void {
    const row = try state.tree.createNode(parent, .{ .id = "", .kind = .panel, .style = .{ .direction = .row, .align_items = .center, .justify_content = .space_between, .min_height = 26, .padding = 0, .gap = 8, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } });
    try addCityLabel(state, row, label, 1.65);
    state.plume_toggles[index] = try ui_plume.controls.toggles.toggleSwitch(state.tree, state.widget_manager, state.theme, row, .{ .checked = checked, .tag = tag });
}

fn addCitySlider(state: *CityState, parent: usize, index: usize, label: []const u8, tag: []const u8, value: f64, min: f64, max: f64, step: f64, precision: u8) !void {
    try addCityLabel(state, parent, label, 1.5);
    state.plume_sliders[index] = try ui_plume.controls.inputs.slider(state.tree, state.widget_manager, state.theme, parent, .{ .value = value, .min = min, .max = max, .step = step, .precision = precision, .tag = tag });
}

fn addCityButtons(state: *CityState, parent: usize, labels: []const []const u8, metas: []ui_plume.controls.button.ButtonStyleMeta, prefix: []const u8) !void {
    const row = try state.tree.createNode(parent, .{ .id = "", .kind = .panel, .style = .{ .direction = .row, .gap = 3, .padding = 0, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 } } });
    for (labels, 0..) |label, i| {
        const tag = if (std.mem.eql(u8, prefix, "tone")) switch (i) {
            0 => "tone_0",
            1 => "tone_1",
            2 => "tone_2",
            else => "tone_3",
        } else switch (i) {
            0 => "sky_0",
            1 => "sky_1",
            else => "sky_2",
        };
        metas[i] = try ui_plume.controls.button.button(state.tree, state.widget_manager, state.theme, row, .{ .label = label, .width_spec = .{ .grow = 1 }, .tag = tag });
    }
}

fn createCityControlPanel(state: *CityState) !void {
    state.plume_root = try state.tree.createNode(null, .{
        .id = "city-render-controls",
        .kind = .panel,
        .scrollable = true,
        .style = .{
            .position = .absolute,
            .top = 16,
            .right = 16,
            .width = 340,
            .max_height = 660,
            .padding = 14,
            .gap = 5,
            .layer = .overlay,
            .clip_children = true,
            .bg_color = state.theme.color(.window_bg, .higher),
            .border_color = state.theme.color(.field_border, .higher),
            .border_widths = .{ 1, 1, 1, 1 },
        },
    });
    try addCityLabel(state, state.plume_root, "City Rendering Controls", 2.4);
    try addCityLabel(state, state.plume_root, "F1 hides · scroll · RMB + WASD/QE to fly", 1.35);
    const global = try ui_plume.controls.toggles.accordion(state.tree, state.widget_manager, state.theme, state.plume_root, .{ .title = "Global presets", .expanded = true, .tag = "global_settings" });
    state.accordions[0] = global.meta;
    state.global_controls_root = global.body;
    try addCityLabel(state, global.body, "Tonemapping", 1.8);
    try addCityButtons(state, global.body, &.{ "AgX", "ACES", "PBR", "Neutral" }, &state.tonemap_buttons, "tone");
    for (&state.tonemap_buttons, 0..) |*meta, index| meta.variant = ui_plume.controls.button.ButtonVariant.selected(index == state.selected_tonemap);
    try addCityLabel(state, global.body, "Environment", 1.8);
    try addCityButtons(state, global.body, &.{ "Day", "Dusk", "Night" }, &state.sky_buttons, "sky");
    for (&state.sky_buttons, 0..) |*meta, index| meta.variant = ui_plume.controls.button.ButtonVariant.selected(index == state.sky_preset);
    const lighting = try ui_plume.controls.toggles.accordion(state.tree, state.widget_manager, state.theme, state.plume_root, .{ .title = "Lighting and atmosphere", .expanded = true, .tag = "lighting_settings" });
    state.accordions[1] = lighting.meta;
    state.lighting_controls_root = lighting.body;
    const effects = try ui_plume.controls.toggles.accordion(state.tree, state.widget_manager, state.theme, state.plume_root, .{ .title = "Post-processing", .expanded = false, .tag = "post_settings" });
    state.accordions[2] = effects.meta;
    state.effects_controls_root = effects.body;
    const pp = state.app.world.get(state.camera_entity, render_3d.pbr.PostProcessSettings).?;
    try addCityToggle(state, effects.body, 0, "Compute auto exposure", "auto_exposure", pp.auto_exposure.enabled);
    try addCityToggle(state, effects.body, 1, "HDR bloom", "bloom", pp.bloom.enabled);
    try addCityToggle(state, lighting.body, 2, "Atmospheric fog", "fog", state.app.resources.get(render_3d.pbr.FogSettings).?.enabled);
    try addCityToggle(state, lighting.body, 3, "Directional shadows", "shadows", state.app.world.get(state.sun_entity, render_3d.pbr.DirectionalLight).?.shadows_enabled);
    try addCityToggle(state, effects.body, 4, "SSAO", "ssao", pp.ssao.enabled);
    try addCityToggle(state, lighting.body, 5, "Physical atmosphere", "physical_sky", false);
    try addCityToggle(state, lighting.body, 6, "Streetlamp lighting", "street_lights", false);
    state.fog_controls_root = try state.tree.createNode(lighting.body, .{ .id = "city-fog-options", .kind = .panel, .style = .{ .direction = .column, .gap = 3, .padding = 0, .bg_color = .{ .r = 0, .g = 0, .b = 0, .a = 0 }, .visible = false } });
    try addCityLabel(state, state.fog_controls_root, "Fog controls", 1.7);
    const fog = state.app.resources.get(render_3d.pbr.FogSettings).?;
    try addCitySlider(state, state.fog_controls_root, 0, "Fog density (×1000)", "fog_density", fog.density * 1000.0, 0.1, 6.0, 0.1, 1);
    try addCitySlider(state, state.fog_controls_root, 1, "Start distance", "fog_start", fog.start_distance, 0, 300, 5, 0);
    try addCityLabel(state, lighting.body, "Lighting", 1.7);
    try addCitySlider(state, lighting.body, 2, "Sun illuminance (lux)", "sun_lux", 12000, 0, 24000, 500, 0);
    try addCitySlider(state, lighting.body, 3, "Ambient brightness", "ambient_brightness", 0.10, 0, 0.5, 0.01, 2);
    try addCitySlider(state, lighting.body, 4, "Streetlamp intensity (lumens)", "lamp_intensity", 650, 0, 1600, 25, 0);
    try addCitySlider(state, effects.body, 5, "Exposure compensation (EV)", "exposure_ev", 0, -4, 4, 0.1, 1);
    try addCitySlider(state, effects.body, 6, "Bloom strength", "bloom_strength", 0.22, 0, 1, 0.01, 2);
    state.tree.layoutTree(1280, 720);
}

fn updateCityPanel(ctx: *engine.SystemContext, state: *CityState, keys: ?*input.KeyInput) void {
    _ = keys;
    if (state.plume_visible) {
        const px = window_sdl3.pixelSize(state.app);
        const dpi = if (px) |p| (if (p.dpi_scale > 0) p.dpi_scale else 1.0) else 1.0;
        const width: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280;
        const height: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720;
        state.tree.layoutTree(width, height);
        state.widget_manager.processFrameWithDt(state.tree, state.input, state.window, width, height, ctx.dt * 1000.0) catch return;
        for (state.tonemap_buttons) |meta| ui_plume.controls.button.syncButtonStyle(state.tree, state.theme, meta);
        for (state.sky_buttons) |meta| ui_plume.controls.button.syncButtonStyle(state.tree, state.theme, meta);
        for (state.plume_toggles) |meta| ui_plume.controls.toggles.syncToggleStyle(state.tree, state.theme, meta);
        for (state.accordions) |meta| ui_plume.controls.toggles.syncToggleStyle(state.tree, state.theme, meta);
        for (state.plume_sliders) |meta| ui_plume.controls.inputs.syncSlider(state.tree, state.widget_manager, state.theme, meta);
    }
    const pp = ctx.world.get(state.camera_entity, render_3d.pbr.PostProcessSettings) orelse return;
    const fog = ctx.resources.get(render_3d.pbr.FogSettings) orelse return;
    const sun = ctx.world.get(state.sun_entity, render_3d.pbr.DirectionalLight) orelse return;
    if (state.fog_controls_root < state.tree.nodes.items.len) state.tree.nodes.items[state.fog_controls_root].style.visible = fog.enabled;
    if (state.plume_visible) {
        for (state.widget_manager.eventsSlice()) |event| {
            if (event.payload != .activate) continue;
            if (std.mem.startsWith(u8, event.tag, "tone_")) {
                const index = std.fmt.parseInt(u8, event.tag[5..], 10) catch continue;
                pp.tonemap_mode = switch (index) {
                    0 => .agx,
                    1 => .aces,
                    2 => .pbr_neutral,
                    else => .neutral,
                };
                state.selected_tonemap = index;
            } else if (std.mem.startsWith(u8, event.tag, "sky_")) {
                const index = std.fmt.parseInt(u8, event.tag[4..], 10) catch continue;
                applyCitySkyPreset(ctx, state, index);
                if (state.tree.resolveId(state.plume_toggles[5].root)) |node| state.tree.nodes.items[node].checked = false;
            }
        }
    }
    for (&state.tonemap_buttons, 0..) |*meta, index| meta.variant = ui_plume.controls.button.ButtonVariant.selected(index == state.selected_tonemap);
    for (&state.sky_buttons, 0..) |*meta, index| meta.variant = ui_plume.controls.button.ButtonVariant.selected(index == state.sky_preset);
    for (state.plume_toggles, 0..) |meta, index| {
        if (state.tree.resolveId(meta.root)) |node| {
            const enabled = state.tree.nodes.items[node].checked;
            switch (index) {
                0 => pp.auto_exposure.enabled = enabled,
                1 => pp.bloom.enabled = enabled,
                2 => fog.enabled = enabled,
                3 => sun.shadows_enabled = enabled,
                4 => pp.ssao.enabled = enabled,
                5 => {
                    if (ctx.resources.get(render_3d.pbr.SkyEnvironment)) |sky| sky.kind = if (enabled) .physical else .procedural;
                },
                6 => setStreetLights(state, enabled),
                else => {},
            }
        }
    }
    if (state.plume_visible) {
        for (state.plume_sliders, 0..) |meta, index| {
            if (state.widget_manager.findByNode(meta.root)) |widget| {
                if (widget.behavior != .slider) continue;
                const value: f32 = @floatCast(widget.behavior.slider.value);
                switch (index) {
                    0 => fog.density = value / 1000.0,
                    1 => fog.start_distance = value,
                    2 => sun.illuminance_lux = value,
                    3 => {
                        if (ctx.resources.get(render_3d.pbr.AmbientLight)) |ambient| ambient.brightness = value;
                    },
                    4 => setStreetLampIntensity(state, value),
                    5 => pp.color_adjustments.exposure_ev = value,
                    6 => pp.bloom.intensity = value,
                    else => {},
                }
            }
        }
    }
}

fn setStreetLights(state: *CityState, enabled: bool) void {
    if (state.street_lights_enabled == enabled) return;
    state.street_lights_enabled = enabled;
    for (state.street_lights.items) |entity| {
        if (state.app.world.get(entity, render_3d.pbr.PointLight)) |light| light.intensity_lumens = if (enabled) state.street_lamp_intensity else 0;
    }
    if (state.lamp_mesh_entity) |entity| {
        if (state.app.world.get(entity, render_3d.MeshRef)) |mesh| {
            if (enabled) {
                if (state.lamp_on_material) |material| mesh.material_handle = material;
            } else if (state.lamp_off_material) |material| mesh.material_handle = material;
        }
    }
}

fn setStreetLampIntensity(state: *CityState, intensity_lumens: f32) void {
    const previous = state.street_lamp_intensity;
    state.street_lamp_intensity = std.math.clamp(intensity_lumens, 0, 1600);
    for (state.street_lights.items) |entity| {
        if (state.app.world.get(entity, render_3d.pbr.PointLight)) |light| light.intensity_lumens = if (state.street_lights_enabled) state.street_lamp_intensity else 0;
    }
    if (@abs(previous - state.street_lamp_intensity) > 0.5) {
        if (state.lamp_on_material) |handle| {
            if (state.app.resources.get(render_3d.pbr.MaterialRegistry)) |materials| {
                const gain = state.street_lamp_intensity / 650.0;
                _ = materials.update(handle, .{ .base_color = LAMP_HEAD_COLOR, .emissive = .{ 2.4 * gain, 1.2 * gain, 0.36 * gain, 1 }, .roughness = 0.88 });
                state.lamp_material_intensity = state.street_lamp_intensity;
            }
        }
    }
}

fn setCityToggle(state: *CityState, index: usize, checked: bool) void {
    if (index >= state.plume_toggles.len) return;
    const meta = state.plume_toggles[index];
    if (state.tree.resolveId(meta.root)) |node| state.tree.nodes.items[node].checked = checked;
    if (state.widget_manager.findByNode(meta.root)) |widget| {
        if (widget.behavior == .checkbox) widget.behavior.checkbox.checked = checked;
    }
}

fn setCitySlider(state: *CityState, index: usize, value: f64) void {
    if (index >= state.plume_sliders.len) return;
    const meta = state.plume_sliders[index];
    if (state.widget_manager.findByNode(meta.root)) |widget| {
        if (widget.behavior == .slider) widget.behavior.slider.value = value;
    }
}

fn applyCitySkyPreset(ctx: *engine.SystemContext, state: *CityState, index: u8) void {
    state.sky_preset = index;
    const sky = ctx.resources.get(render_3d.pbr.SkyEnvironment) orelse return;
    const ambient = ctx.resources.get(render_3d.pbr.AmbientLight) orelse return;
    const sun = ctx.world.get(state.sun_entity, render_3d.pbr.DirectionalLight) orelse return;
    sky.kind = .solid_color;
    switch (index) {
        0 => {
            sky.solid_color = .{ 0.60, 0.73, 0.86 };
            ambient.color = .{ 0.82, 0.88, 0.82 };
            ambient.brightness = 0.10;
            sun.color = .{ 1.0, 0.86, 0.68 };
            sun.illuminance_lux = 12000;
            if (ctx.world.get(state.camera_entity, render_3d.pbr.PostProcessSettings)) |pp| pp.auto_exposure.enabled = true;
            setCityToggle(state, 0, true);
            setCitySlider(state, 2, 12000);
            setCitySlider(state, 3, 0.10);
            setCityToggle(state, 6, false);
            setStreetLights(state, false);
        },
        1 => {
            sky.solid_color = .{ 0.48, 0.31, 0.30 };
            ambient.color = .{ 0.90, 0.55, 0.38 };
            ambient.brightness = 0.07;
            sun.color = .{ 1.0, 0.48, 0.24 };
            sun.illuminance_lux = 4200;
            if (ctx.world.get(state.camera_entity, render_3d.pbr.PostProcessSettings)) |pp| pp.auto_exposure.enabled = true;
            setCityToggle(state, 0, true);
            setCitySlider(state, 2, 4200);
            setCitySlider(state, 3, 0.07);
            setCityToggle(state, 6, false);
            setStreetLights(state, false);
        },
        else => {
            sky.solid_color = .{ 0.008, 0.014, 0.038 };
            ambient.color = .{ 0.10, 0.16, 0.32 };
            ambient.brightness = 0.012;
            sun.color = .{ 0.32, 0.42, 0.68 };
            sun.illuminance_lux = 80;
            setCitySlider(state, 2, 80);
            setCitySlider(state, 3, 0.012);
            setCityToggle(state, 0, false);
            if (ctx.world.get(state.camera_entity, render_3d.pbr.PostProcessSettings)) |pp| pp.auto_exposure.enabled = false;
            setCityToggle(state, 6, true);
            setStreetLights(state, true);
        },
    }
}

fn routePosition(distance: f32, bounds: [4]f32, lane_offset: f32) struct { f32, f32, f32 } {
    const x0 = bounds[0];
    const x1 = bounds[1];
    const z0 = bounds[2];
    const z1 = bounds[3];
    const width = x1 - x0;
    const depth = z1 - z0;
    if (distance < width) return .{ x0 + distance, z0 + lane_offset, 0 };
    if (distance < width + depth) return .{ x1 - lane_offset, z0 + distance - width, std.math.pi * 0.5 };
    if (distance < 2 * width + depth) return .{ x1 - (distance - width - depth), z1 - lane_offset, std.math.pi };
    return .{ x0 + lane_offset, z1 - (distance - 2 * width - depth), -std.math.pi * 0.5 };
}

fn hashUnit(seed: u64, x: i32, z: i32) f32 {
    var value = seed ^ (@as(u64, @bitCast(@as(i64, x))) *% 0x9E3779B185EBCA87) ^ (@as(u64, @bitCast(@as(i64, z))) *% 0xC2B2AE3D27D4EB4F);
    value +%= 0x9E3779B97F4A7C15;
    value = (value ^ (value >> 30)) *% 0xBF58476D1CE4E5B9;
    value = (value ^ (value >> 27)) *% 0x94D049BB133111EB;
    value ^= value >> 31;
    return @as(f32, @floatFromInt(value >> 40)) / 16777216.0;
}

fn smoothNoise(seed: u64, x: f32, z: f32, cell_size: f32) f32 {
    const gx = x / cell_size;
    const gz = z / cell_size;
    const ix: i32 = @intFromFloat(@floor(gx));
    const iz: i32 = @intFromFloat(@floor(gz));
    const fx0 = gx - @floor(gx);
    const fz0 = gz - @floor(gz);
    const fx = fx0 * fx0 * (3.0 - 2.0 * fx0);
    const fz = fz0 * fz0 * (3.0 - 2.0 * fz0);
    const a = std.math.lerp(hashUnit(seed, ix, iz), hashUnit(seed, ix + 1, iz), fx);
    const b = std.math.lerp(hashUnit(seed, ix, iz + 1), hashUnit(seed, ix + 1, iz + 1), fx);
    return std.math.lerp(a, b, fz);
}

fn blockNoise(seed: u64, x: usize, z: usize) f32 {
    const bx: f32 = @floatFromInt(x);
    const bz: f32 = @floatFromInt(z);
    return smoothNoise(seed, bx, bz, 5.0) * 0.66 + smoothNoise(seed ^ 0xA0761D6478BD642F, bx, bz, 2.4) * 0.24 + hashUnit(seed ^ 0xE7037ED1A0B428DB, @intCast(x), @intCast(z)) * 0.10;
}

fn selectBlockKind(seed: u64, x: usize, z: usize) BlockKind {
    const noise = blockNoise(seed, x, z);
    const local = hashUnit(seed ^ 0x8EBC6AF09C88C6E3, @intCast(x), @intCast(z));
    // Low frequency fields form legible districts; a small local override scatters tiny green pockets inside them.
    if (noise < 0.27 or (noise < 0.56 and local < 0.035)) return .park;
    if (noise > 0.70) return .downtown;
    return .residential;
}

fn addTrafficRoute(state: *CityState, materials: *render_3d.pbr.MaterialRegistry, random: std.Random, colors: []const [4]f32, bounds: [4]f32, route_id: usize) !void {
    const lane_offset: f32 = if (random.boolean()) -0.36 else 0.36;
    const length = 2.0 * ((bounds[1] - bounds[0]) + (bounds[3] - bounds[2]));
    const car_count: usize = 8 + @as(usize, @intFromBool(route_id < 8));
    const first_car = state.cars.items.len;
    try state.routes.append(state.allocator, .{ .bounds = bounds, .lane_offset = lane_offset, .length = length, .first_car = first_car, .car_count = car_count });
    for (0..car_count) |i| {
        const color = colors[random.intRangeAtMost(usize, 0, colors.len - 1)];
        const distance = length * (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(car_count)));
        const p = routePosition(distance, bounds, lane_offset);
        const body = (try spawnBox(state, materials, state.cube_mesh, .{ p[0], 0.25, p[1] }, .{ 1.27, 0.40, 0.68 }, color, false)) orelse unreachable;
        const cabin = (try spawnBox(state, materials, state.cube_mesh, .{ p[0], 0.66, p[1] }, .{ 0.68, 0.30, 0.52 }, .{ 0.23, 0.37, 0.45, 1 }, false)) orelse unreachable;
        try state.cars.append(state.allocator, .{
            .body = body,
            .cabin = cabin,
            .route_bounds = bounds,
            .lane_offset = lane_offset,
            .distance = distance,
            .speed = 3.2 + random.float(f32) * 1.6,
            .current_speed = 0,
            .route_id = route_id,
            .color = color,
        });
    }
}

fn addPedestrian(state: *CityState, materials: *render_3d.pbr.MaterialRegistry, random: std.Random, center_x: f32, center_z: f32) !void {
    const clothes = [_][4]f32{
        .{ 0.70, 0.16, 0.11, 1 }, .{ 0.12, 0.30, 0.68, 1 }, .{ 0.18, 0.44, 0.25, 1 },
        .{ 0.74, 0.53, 0.18, 1 }, .{ 0.38, 0.22, 0.47, 1 }, .{ 0.12, 0.15, 0.18, 1 },
    };
    const x0 = center_x - 2.31;
    const x1 = center_x + 2.31;
    const z0 = center_z - 2.31;
    const z1 = center_z + 2.31;
    const bounds = [4]f32{ x0, x1, z0, z1 };
    const loop_length = 2.0 * ((x1 - x0) + (z1 - z0));
    const distance = random.float(f32) * loop_length;
    const p = routePosition(distance, bounds, 0);
    const clothing = clothes[random.intRangeAtMost(usize, 0, clothes.len - 1)];
    const skin_tones = [_][4]f32{ .{ 0.83, 0.61, 0.44, 1 }, .{ 0.58, 0.36, 0.25, 1 }, .{ 0.91, 0.75, 0.60, 1 } };
    const skin = skin_tones[random.intRangeAtMost(usize, 0, skin_tones.len - 1)];
    const body = try spawnSphere(state, materials, .{ p[0], 0.48, p[1] }, .{ 0.52, 0.78, 0.44 }, clothing);
    errdefer _ = state.app.world.despawn(body) catch {};
    const head = try spawnSphere(state, materials, .{ p[0], 0.98, p[1] }, .{ 0.34, 0.34, 0.34 }, skin);
    try state.pedestrians.append(state.allocator, .{ .body = body, .head = head, .route_bounds = bounds, .distance = distance, .speed = 0.7 + random.float(f32) * 0.5 });
}

fn regenerate(state: *CityState, seed: u64) !void {
    for (state.static_entities.items) |entity| _ = try state.app.world.despawn(entity);
    for (state.static_buckets.items) |*bucket| {
        if (bucket.mesh) |mesh| gpu_3d.destroyMesh3D(state.app, mesh);
        bucket.mesh = null;
        bucket.entity = null;
        bucket.vertices.clearRetainingCapacity();
        bucket.indices.clearRetainingCapacity();
        bucket.active = false;
    }
    for (state.cars.items) |car| {
        _ = try state.app.world.despawn(car.body);
        _ = try state.app.world.despawn(car.cabin);
    }
    for (state.pedestrians.items) |pedestrian| {
        _ = try state.app.world.despawn(pedestrian.body);
        _ = try state.app.world.despawn(pedestrian.head);
    }
    for (state.street_lights.items) |entity| _ = try state.app.world.despawn(entity);
    state.static_entities.clearRetainingCapacity();
    state.cars.clearRetainingCapacity();
    state.pedestrians.clearRetainingCapacity();
    state.routes.clearRetainingCapacity();
    state.street_lights.clearRetainingCapacity();
    state.lamp_mesh_entity = null;
    state.street_lights_enabled = false;
    state.seed = seed;
    try buildCity(state, seed);
}

fn spawnBox(
    state: *CityState,
    materials: *render_3d.pbr.MaterialRegistry,
    mesh: gpu_3d.MeshHandle,
    position: Vec3,
    half_size: Vec3,
    color: [4]f32,
    is_static: bool,
) !?engine.EntityHandle {
    if (is_static) {
        try appendStaticBox(state, materials, position, half_size, color);
        return null;
    }
    const material = try cityMaterial(state, materials, color);
    const entity = try state.app.world.spawn();
    errdefer _ = state.app.world.despawn(entity) catch {};
    try state.app.world.set(entity, render_3d.Transform3D, .{ .position = position, .scale = half_size });
    try state.app.world.set(entity, render_3d.MeshRef, .{ .mesh_asset = @bitCast(mesh), .material_handle = material });
    return entity;
}

/// Builds a fixed grid of compatible entities for repeatable draw-call comparisons.
fn createRendererScaleBenchmark(state: *CityState) !void {
    const side: usize = 32;
    const object_count = side * side;
    try state.static_entities.ensureTotalCapacity(state.allocator, object_count);
    for (0..object_count) |index| {
        const x = (@as(f32, @floatFromInt(index % side)) - 15.5) * 1.7;
        const z = (@as(f32, @floatFromInt(index / side)) - 15.5) * 1.7;
        const entity = try state.app.world.spawn();
        errdefer _ = state.app.world.despawn(entity) catch {};
        try state.app.world.set(entity, render_3d.Transform3D, .{ .position = .{ x, 0.5, z } });
        try state.app.world.set(entity, render_3d.MeshRef, .{
            .mesh_asset = @bitCast(state.cube_mesh),
            .bounds_radius = 1,
        });
        try state.static_entities.append(state.allocator, entity);
    }
    state.static_instance_count = object_count;
}

fn spawnSphere(
    state: *CityState,
    materials: *render_3d.pbr.MaterialRegistry,
    position: Vec3,
    scale: Vec3,
    color: [4]f32,
) !engine.EntityHandle {
    const material = try cityMaterial(state, materials, color);
    const entity = try state.app.world.spawn();
    errdefer _ = state.app.world.despawn(entity) catch {};
    try state.app.world.set(entity, render_3d.Transform3D, .{ .position = position, .scale = scale });
    try state.app.world.set(entity, render_3d.MeshRef, .{ .mesh_asset = @bitCast(state.pedestrian_mesh), .material_handle = material, .bounds_radius = 0.7 });
    return entity;
}

fn appendStaticBox(
    state: *CityState,
    materials: *render_3d.pbr.MaterialRegistry,
    position: Vec3,
    half_size: Vec3,
    color: [4]f32,
) !void {
    var bucket: ?*StaticMeshBucket = null;
    for (state.static_buckets.items) |*candidate| {
        if (candidate.active and std.mem.eql(u8, std.mem.asBytes(&candidate.color), std.mem.asBytes(&color))) {
            bucket = candidate;
            break;
        }
    }
    if (bucket == null) {
        for (state.static_buckets.items) |*candidate| {
            if (!candidate.active) {
                bucket = candidate;
                break;
            }
        }
    }
    if (bucket == null) {
        try state.static_buckets.append(state.allocator, .{});
        bucket = &state.static_buckets.items[state.static_buckets.items.len - 1];
    }
    const target = bucket.?;
    target.active = true;
    target.color = color;
    target.material = try cityMaterial(state, materials, color);
    state.static_instance_count += 1;
    const cube_vertices = [_]render_3d.gltf.Vertex3D{
        .{ .x = -0.5, .y = -0.5, .z = 0.5, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 1 },
        .{ .x = 0.5, .y = -0.5, .z = 0.5, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 1 },
        .{ .x = 0.5, .y = 0.5, .z = 0.5, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 0 },
        .{ .x = -0.5, .y = 0.5, .z = 0.5, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 0 },
        .{ .x = 0.5, .y = -0.5, .z = -0.5, .nx = 0, .ny = 0, .nz = -1, .u = 0, .v = 1 },
        .{ .x = -0.5, .y = -0.5, .z = -0.5, .nx = 0, .ny = 0, .nz = -1, .u = 1, .v = 1 },
        .{ .x = -0.5, .y = 0.5, .z = -0.5, .nx = 0, .ny = 0, .nz = -1, .u = 1, .v = 0 },
        .{ .x = 0.5, .y = 0.5, .z = -0.5, .nx = 0, .ny = 0, .nz = -1, .u = 0, .v = 0 },
        .{ .x = -0.5, .y = 0.5, .z = 0.5, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 1 },
        .{ .x = 0.5, .y = 0.5, .z = 0.5, .nx = 0, .ny = 1, .nz = 0, .u = 1, .v = 1 },
        .{ .x = 0.5, .y = 0.5, .z = -0.5, .nx = 0, .ny = 1, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -0.5, .y = 0.5, .z = -0.5, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
        .{ .x = -0.5, .y = -0.5, .z = -0.5, .nx = 0, .ny = -1, .nz = 0, .u = 0, .v = 1 },
        .{ .x = 0.5, .y = -0.5, .z = -0.5, .nx = 0, .ny = -1, .nz = 0, .u = 1, .v = 1 },
        .{ .x = 0.5, .y = -0.5, .z = 0.5, .nx = 0, .ny = -1, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -0.5, .y = -0.5, .z = 0.5, .nx = 0, .ny = -1, .nz = 0, .u = 0, .v = 0 },
        .{ .x = 0.5, .y = -0.5, .z = 0.5, .nx = 1, .ny = 0, .nz = 0, .u = 0, .v = 1 },
        .{ .x = 0.5, .y = -0.5, .z = -0.5, .nx = 1, .ny = 0, .nz = 0, .u = 1, .v = 1 },
        .{ .x = 0.5, .y = 0.5, .z = -0.5, .nx = 1, .ny = 0, .nz = 0, .u = 1, .v = 0 },
        .{ .x = 0.5, .y = 0.5, .z = 0.5, .nx = 1, .ny = 0, .nz = 0, .u = 0, .v = 0 },
        .{ .x = -0.5, .y = -0.5, .z = -0.5, .nx = -1, .ny = 0, .nz = 0, .u = 0, .v = 1 },
        .{ .x = -0.5, .y = -0.5, .z = 0.5, .nx = -1, .ny = 0, .nz = 0, .u = 1, .v = 1 },
        .{ .x = -0.5, .y = 0.5, .z = 0.5, .nx = -1, .ny = 0, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -0.5, .y = 0.5, .z = -0.5, .nx = -1, .ny = 0, .nz = 0, .u = 0, .v = 0 },
    };
    const cube_indices = [_]u32{
        0,  1,  2,  0,  2,  3,  4,  5,  6,  4,  6,  7,  8,  9,  10, 8,  10, 11,
        12, 13, 14, 12, 14, 15, 16, 17, 18, 16, 18, 19, 20, 21, 22, 20, 22, 23,
    };
    const base: u32 = @intCast(target.vertices.items.len);
    try target.vertices.ensureUnusedCapacity(state.allocator, cube_vertices.len);
    for (cube_vertices) |vertex| target.vertices.appendAssumeCapacity(.{
        .x = position[0] + vertex.x * half_size[0],
        .y = position[1] + vertex.y * half_size[1],
        .z = position[2] + vertex.z * half_size[2],
        .nx = vertex.nx,
        .ny = vertex.ny,
        .nz = vertex.nz,
        .u = vertex.u,
        .v = vertex.v,
    });
    try target.indices.ensureUnusedCapacity(state.allocator, cube_indices.len);
    for (cube_indices) |index| target.indices.appendAssumeCapacity(base + index);
}

fn flushStaticBuckets(state: *CityState) !void {
    for (state.static_buckets.items) |*bucket| {
        if (!bucket.active or bucket.vertices.items.len == 0) continue;
        const mesh = try gpu_3d.createMesh3D(state.app, std.mem.sliceAsBytes(bucket.vertices.items), bucket.indices.items);
        errdefer gpu_3d.destroyMesh3D(state.app, mesh);
        const entity = try state.app.world.spawn();
        errdefer _ = state.app.world.despawn(entity) catch {};
        try state.app.world.set(entity, render_3d.Transform3D, .{});
        try state.app.world.set(entity, render_3d.MeshRef, .{ .mesh_asset = @bitCast(mesh), .material_handle = bucket.material });
        bucket.mesh = mesh;
        bucket.entity = entity;
        if (std.mem.eql(u8, std.mem.asBytes(&bucket.color), std.mem.asBytes(&LAMP_HEAD_COLOR))) {
            state.lamp_mesh_entity = entity;
            if (!state.street_lights_enabled) {
                if (state.app.world.get(entity, render_3d.MeshRef)) |mesh_ref| {
                    if (state.lamp_off_material) |off_material| mesh_ref.material_handle = off_material;
                }
            }
        }
        try state.static_entities.append(state.allocator, entity);
    }
}

fn cityMaterial(
    state: *CityState,
    materials: *render_3d.pbr.MaterialRegistry,
    color: [4]f32,
) !render_3d.pbr.MaterialHandle {
    for (state.material_cache.items) |cached| {
        if (std.mem.eql(u8, std.mem.asBytes(&cached.color), std.mem.asBytes(&color))) return cached.handle;
    }
    const gain = state.street_lamp_intensity / 650.0;
    const emissive = if (std.mem.eql(u8, std.mem.asBytes(&color), std.mem.asBytes(&LAMP_HEAD_COLOR))) [4]f32{ 2.4 * gain, 1.2 * gain, 0.36 * gain, 1 } else [4]f32{ 0, 0, 0, 1 };
    const handle = try materials.add(.{ .base_color = color, .emissive = emissive, .roughness = 0.88 });
    if (std.mem.eql(u8, std.mem.asBytes(&color), std.mem.asBytes(&LAMP_HEAD_COLOR))) state.lamp_material_intensity = state.street_lamp_intensity;
    try state.material_cache.append(state.allocator, .{ .color = color, .handle = handle });
    return handle;
}

fn generateCityBlock(
    state: *CityState,
    materials: *render_3d.pbr.MaterialRegistry,
    random: std.Random,
    palette: CityPalette,
    center_x: f32,
    center_z: f32,
    kind: BlockKind,
    has_point_light: bool,
) !void {
    const lot_size = BLOCK_PITCH - ROAD_WIDTH;
    const sidewalk_width: f32 = 0.44;
    const sidewalk_offset = lot_size * 0.5 - sidewalk_width * 0.5;
    _ = try spawnBox(state, materials, state.cube_mesh, .{ center_x, 0.026, center_z }, .{ lot_size, 0.052, lot_size }, .{ 0.65, 0.61, 0.52, 1 }, true);
    const sidewalk_color = [4]f32{ 0.62, 0.63, 0.59, 1 };
    for ([_]f32{ -sidewalk_offset, sidewalk_offset }) |offset| {
        _ = try spawnBox(state, materials, state.cube_mesh, .{ center_x, 0.077, center_z + offset }, .{ lot_size, 0.04, sidewalk_width }, sidewalk_color, true);
        _ = try spawnBox(state, materials, state.cube_mesh, .{ center_x + offset, 0.077, center_z }, .{ sidewalk_width, 0.04, lot_size - sidewalk_width * 2 }, sidewalk_color, true);
    }

    const lamp_color = [4]f32{ 0.17, 0.20, 0.22, 1 };
    // Pick distinct sidewalk positions from a dense perimeter set, then jitter each
    // within its segment so neighboring blocks do not form identical lamp rows.
    var lamp_slots = [_]u8{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22, 23 };
    const lamp_count = random.intRangeAtMost(usize, 2, 4);
    for (0..lamp_count) |lamp_index| {
        const pick = random.intRangeAtMost(usize, 0, lamp_slots.len - lamp_index - 1);
        const slot = lamp_slots[pick];
        lamp_slots[pick] = lamp_slots[lamp_slots.len - lamp_index - 1];
        const side = slot / 6;
        const segment = slot % 6;
        const along = (@as(f32, @floatFromInt(segment)) - 2.5) * 0.68 + (random.float(f32) * 2 - 1) * 0.22;
        const offset: [2]f32 = switch (side) {
            0 => .{ along, -sidewalk_offset },
            1 => .{ along, sidewalk_offset },
            2 => .{ -sidewalk_offset, along },
            else => .{ sidewalk_offset, along },
        };
        const lx = center_x + offset[0];
        const lz = center_z + offset[1];
        _ = try spawnBox(state, materials, state.cube_mesh, .{ lx, 1.62, lz }, .{ 0.075, 3.05, 0.075 }, lamp_color, true);
        _ = try spawnBox(state, materials, state.cube_mesh, .{ lx, 3.18, lz }, .{ 0.34, 0.12, 0.22 }, LAMP_HEAD_COLOR, true);
        if (!has_point_light or lamp_index != 0) continue;
        const light_entity = try state.app.world.spawn();
        errdefer _ = state.app.world.despawn(light_entity) catch {};
        try state.app.world.set(light_entity, render_3d.Transform3D, .{ .position = .{ lx, 3.22, lz } });
        try state.app.world.set(light_entity, render_3d.pbr.PointLight, .{
            .color = .{ 1.0, 0.72, 0.40 },
            .intensity_lumens = if (state.street_lights_enabled) state.street_lamp_intensity else 0,
            .range = 12,
            .radius = 0.18,
            .shadows_enabled = false,
        });
        try state.street_lights.append(state.allocator, light_entity);
    }

    if (kind == .park) {
        _ = try spawnBox(state, materials, state.cube_mesh, .{ center_x, 0.064, center_z }, .{ lot_size - sidewalk_width * 2 - 0.04, 0.028, lot_size - sidewalk_width * 2 - 0.04 }, .{ 0.25, 0.44, 0.22, 1 }, true);
        const tree_count = random.intRangeAtMost(usize, 8, 13);
        for (0..tree_count) |tree_index| {
            const scale = 0.8 + random.float(f32) * 0.35;
            const grid_x: f32 = @as(f32, @floatFromInt(tree_index % 4)) - 1.5;
            const grid_z: f32 = @as(f32, @floatFromInt(tree_index / 4)) - 1.0;
            const x = center_x + grid_x * 0.98 + (random.float(f32) * 2 - 1) * 0.18;
            const z = center_z + grid_z * 1.00 + (random.float(f32) * 2 - 1) * 0.18;
            const green = palette.foliage[random.intRangeAtMost(usize, 0, palette.foliage.len - 1)];
            _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + scale * 0.62, z }, .{ 0.34 * scale, 1.24 * scale, 0.34 * scale }, .{ 0.34, 0.21, 0.11, 1 }, true);
            _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + scale * 1.48, z }, .{ 1.20 * scale, 1.14 * scale, 1.20 * scale }, green, true);
            _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + scale * 2.24, z }, .{ 0.90 * scale, 0.96 * scale, 0.90 * scale }, green, true);
        }
        return;
    }

    _ = try spawnBox(state, materials, state.cube_mesh, .{ center_x, 0.062, center_z }, .{ lot_size - sidewalk_width * 2 - 0.04, 0.026, lot_size - sidewalk_width * 2 - 0.04 }, .{ 0.30, 0.48, 0.26, 1 }, true);
    if (kind == .downtown) {
        const count = random.intRangeAtMost(usize, 1, 2);
        for (0..count) |_| {
            const width = 1.6 + random.float(f32) * 0.65;
            const depth = 1.6 + random.float(f32) * 0.65;
            const height = 4.0 + random.float(f32) * 6.0;
            const x = center_x + (random.float(f32) * 2 - 1) * 0.58;
            const z = center_z + (random.float(f32) * 2 - 1) * 0.58;
            const wall = palette.walls[random.intRangeAtMost(usize, 0, palette.walls.len - 1)];
            _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + height * 0.5, z }, .{ width, height, depth }, wall, true);
            _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + height + 0.10, z }, .{ width + 0.18, 0.20, depth + 0.18 }, .{ 0.30, 0.34, 0.38, 1 }, true);
            // Repeated facade strips read as windows at the bird's-eye camera distance.
            const window_rows: usize = @intFromFloat(@min(@floor(height / 1.3), 7));
            for (0..window_rows) |row| {
                const wy = 0.25 + @as(f32, @floatFromInt(row)) * (height / @as(f32, @floatFromInt(window_rows)));
                for ([_]f32{ -0.48, 0, 0.48 }) |offset| {
                    _ = try spawnBox(state, materials, state.cube_mesh, .{ x + offset, wy, z + depth * 0.5 + 0.025 }, .{ 0.30, 0.42, 0.05 }, palette.windows, true);
                }
            }
        }
        return;
    }

    const sites = [_][2]f32{ .{ -1.05, -1.05 }, .{ 1.05, -1.05 }, .{ -1.05, 1.05 }, .{ 1.05, 1.05 } };
    const count = random.intRangeAtMost(usize, 2, sites.len);
    for (sites[0..count]) |site| {
        const x = center_x + site[0] + (random.float(f32) * 2 - 1) * 0.08;
        const z = center_z + site[1] + (random.float(f32) * 2 - 1) * 0.08;
        const width = 1.55 + random.float(f32) * 0.33;
        const depth = 1.45 + random.float(f32) * 0.38;
        const floors = random.intRangeAtMost(u32, 1, 2);
        const height = @as(f32, @floatFromInt(floors)) * (0.95 + random.float(f32) * 0.18);
        const wall = palette.walls[random.intRangeAtMost(usize, 0, palette.walls.len - 1)];
        const roof = palette.roofs[random.intRangeAtMost(usize, 0, palette.roofs.len - 1)];
        _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + height * 0.5, z }, .{ width, height, depth }, wall, true);
        _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + height + 0.12, z }, .{ width + 0.22, 0.24, depth + 0.22 }, roof, true);
        _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.10 + height + 0.31, z }, .{ 0.18, 0.18, depth + 0.24 }, roof, true);
        for (0..floors) |row| {
            const wy = 0.10 + @as(f32, @floatFromInt(row)) * 0.94 + 0.60;
            for ([_]f32{ -0.43, 0.43 }) |offset| {
                _ = try spawnBox(state, materials, state.cube_mesh, .{ x + offset, wy, z + depth * 0.5 + 0.025 }, .{ 0.32, 0.36, 0.05 }, palette.windows, true);
                _ = try spawnBox(state, materials, state.cube_mesh, .{ x + offset, wy, z - depth * 0.5 - 0.025 }, .{ 0.32, 0.36, 0.05 }, palette.windows, true);
            }
            for ([_]f32{ -0.36, 0.36 }) |offset| {
                _ = try spawnBox(state, materials, state.cube_mesh, .{ x + width * 0.5 + 0.025, wy, z + offset }, .{ 0.05, 0.36, 0.30 }, palette.windows, true);
                _ = try spawnBox(state, materials, state.cube_mesh, .{ x - width * 0.5 - 0.025, wy, z + offset }, .{ 0.05, 0.36, 0.30 }, palette.windows, true);
            }
        }
        _ = try spawnBox(state, materials, state.cube_mesh, .{ x, 0.50, z + depth * 0.5 + 0.035 }, .{ 0.36, 0.78, 0.07 }, .{ 0.32, 0.21, 0.12, 1 }, true);
    }
}

fn buildCity(state: *CityState, seed: u64) !void {
    const materials = state.app.resources.get(render_3d.pbr.MaterialRegistry) orelse return error.MaterialRegistryUnavailable;
    state.lamp_on_material = try cityMaterial(state, materials, LAMP_HEAD_COLOR);
    if (state.lamp_off_material == null) state.lamp_off_material = try materials.add(.{ .base_color = LAMP_HEAD_OFF_COLOR, .roughness = 0.88 });
    var prng = std.Random.DefaultPrng.init(seed);
    const random = prng.random();
    state.static_instance_count = 0;
    const city_width = @as(f32, @floatFromInt(GRID_X)) * BLOCK_PITCH;
    const city_depth = @as(f32, @floatFromInt(GRID_Z)) * BLOCK_PITCH;
    const half_width = city_width * 0.5;
    const half_depth = city_depth * 0.5;

    const palette = CityPalette{
        .walls = .{
            .{ 0.82, 0.54, 0.32, 1 }, .{ 0.76, 0.78, 0.73, 1 }, .{ 0.78, 0.36, 0.22, 1 },
            .{ 0.84, 0.70, 0.50, 1 }, .{ 0.45, 0.63, 0.57, 1 }, .{ 0.68, 0.56, 0.44, 1 },
        },
        .roofs = .{
            .{ 0.66, 0.20, 0.12, 1 }, .{ 0.18, 0.25, 0.36, 1 }, .{ 0.31, 0.28, 0.25, 1 },
            .{ 0.82, 0.31, 0.12, 1 }, .{ 0.32, 0.42, 0.33, 1 }, .{ 0.52, 0.35, 0.23, 1 },
        },
        .foliage = .{
            .{ 0.12, 0.31, 0.14, 1 }, .{ 0.21, 0.42, 0.16, 1 }, .{ 0.30, 0.50, 0.19, 1 },
            .{ 0.10, 0.27, 0.16, 1 }, .{ 0.39, 0.53, 0.23, 1 },
        },
        .windows = .{ 0.10, 0.28, 0.38, 1 },
    };

    _ = try spawnBox(state, materials, state.cube_mesh, .{ 0, -0.34, 0 }, .{ city_width + ROAD_WIDTH, 0.68, city_depth + ROAD_WIDTH }, .{ 0.32, 0.42, 0.31, 1 }, true);

    // First lay out the connected road grid; generated blocks occupy the cells between these bands.
    const road_color = [4]f32{ 0.15, 0.18, 0.21, 1 };
    const lane_color = [4]f32{ 0.77, 0.68, 0.47, 1 };
    const segment_length = BLOCK_PITCH - ROAD_WIDTH;
    for (0..GRID_X + 1) |x| {
        const world_x = -half_width + @as(f32, @floatFromInt(x)) * BLOCK_PITCH;
        for (0..GRID_Z) |z| {
            const world_z = -half_depth + (@as(f32, @floatFromInt(z)) + 0.5) * BLOCK_PITCH;
            _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x, -0.035, world_z }, .{ ROAD_WIDTH, 0.12, segment_length }, road_color, true);
            _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x, 0.034, world_z }, .{ 0.075, 0.018, segment_length * 0.72 }, lane_color, true);
        }
    }
    for (0..GRID_Z + 1) |z| {
        const world_z = -half_depth + @as(f32, @floatFromInt(z)) * BLOCK_PITCH;
        for (0..GRID_X) |x| {
            const world_x = -half_width + (@as(f32, @floatFromInt(x)) + 0.5) * BLOCK_PITCH;
            _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x, -0.035, world_z }, .{ segment_length, 0.12, ROAD_WIDTH }, road_color, true);
            _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x, 0.034, world_z }, .{ segment_length * 0.72, 0.018, 0.075 }, lane_color, true);
        }
    }
    for (0..GRID_X + 1) |x| for (0..GRID_Z + 1) |z| {
        const world_x = -half_width + @as(f32, @floatFromInt(x)) * BLOCK_PITCH;
        const world_z = -half_depth + @as(f32, @floatFromInt(z)) * BLOCK_PITCH;
        _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x, -0.035, world_z }, .{ ROAD_WIDTH, 0.12, ROAD_WIDTH }, road_color, true);
        const crosswalk_color = [4]f32{ 0.79, 0.80, 0.76, 1 };
        for ([_]f32{ -0.38, 0, 0.38 }) |stripe| {
            _ = try spawnBox(state, materials, state.cube_mesh, .{ world_x + stripe, 0.036, world_z }, .{ 0.12, 0.016, ROAD_WIDTH * 0.70 }, crosswalk_color, true);
        }
    };

    // Generate reusable block contents, then place each randomized block in the street grid.
    for (0..GRID_X) |x| for (0..GRID_Z) |z| {
        const center_x = -half_width + (@as(f32, @floatFromInt(x)) + 0.5) * BLOCK_PITCH;
        const center_z = -half_depth + (@as(f32, @floatFromInt(z)) + 0.5) * BLOCK_PITCH;
        const kind = selectBlockKind(seed, x, z);
        const has_point_light = x % 4 == 1 and z % 4 == 1;
        try generateCityBlock(state, materials, random, palette, center_x, center_z, kind, has_point_light);
    };

    const car_colors = [_][4]f32{
        .{ 0.78, 0.10, 0.08, 1 }, .{ 0.91, 0.66, 0.10, 1 }, .{ 0.09, 0.24, 0.68, 1 },
        .{ 0.80, 0.83, 0.80, 1 }, .{ 0.08, 0.10, 0.12, 1 }, .{ 0.12, 0.39, 0.22, 1 },
        .{ 0.84, 0.32, 0.12, 1 },
    };
    // Each 6x6-cell district gets one randomized 2-5 block circuit. The one-cell gap
    // between districts keeps routes from sharing intersections while cars form a spaced queue.
    var route_id: usize = 0;
    var district_x: usize = 0;
    while (district_x < GRID_X) : (district_x += 6) {
        var district_z: usize = 0;
        while (district_z < GRID_Z) : (district_z += 6) {
            const capacity_x = @min(5, GRID_X - district_x);
            const capacity_z = @min(5, GRID_Z - district_z);
            if (capacity_x < 2 or capacity_z < 2) continue;
            const span_x = random.intRangeAtMost(usize, 2, capacity_x);
            const span_z = random.intRangeAtMost(usize, 2, capacity_z);
            const x0 = district_x + random.intRangeAtMost(usize, 0, capacity_x - span_x);
            const z0 = district_z + random.intRangeAtMost(usize, 0, capacity_z - span_z);
            const bounds = [4]f32{
                -half_width + @as(f32, @floatFromInt(x0)) * BLOCK_PITCH,
                -half_width + @as(f32, @floatFromInt(x0 + span_x)) * BLOCK_PITCH,
                -half_depth + @as(f32, @floatFromInt(z0)) * BLOCK_PITCH,
                -half_depth + @as(f32, @floatFromInt(z0 + span_z)) * BLOCK_PITCH,
            };
            try addTrafficRoute(state, materials, random, &car_colors, bounds, route_id);
            route_id += 1;
        }
    }
    for (0..GRID_X) |x| for (0..GRID_Z) |z| {
        if (x % 3 != 1 or z % 3 != 1 or random.float(f32) > 0.74) continue;
        const center_x = -half_width + (@as(f32, @floatFromInt(x)) + 0.5) * BLOCK_PITCH;
        const center_z = -half_depth + (@as(f32, @floatFromInt(z)) + 0.5) * BLOCK_PITCH;
        try addPedestrian(state, materials, random, center_x, center_z);
    };
    try flushStaticBuckets(state);
    state.car_count = state.cars.items.len;
}

pub fn main(init: std.process.Init) !void {
    var debug_allocator: std.heap.DebugAllocator(.{}) = .init;
    defer _ = debug_allocator.deinit();
    const allocator = debug_allocator.allocator();

    var args = try init.minimal.args.iterateAllocator(allocator);
    defer args.deinit();
    _ = args.next();
    var renderer_scale_mode = false;
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--renderer-scale")) renderer_scale_mode = true;
    }

    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop, .renderer = .{ .ui = true } });
    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy | Procedural City Rendering Workload",
        .width = 1440,
        .height = 900,
        .resizable = true,
    });
    try app.addSystem(.{ .name = "visual_city.update", .stage = .update, .run = updateCity });
    try app.addSystem(.{ .name = "visual_city.overlay", .stage = .render_extract, .after = &.{"render3d.extract"}, .run = renderCityOverlay });
    try app.initialize();

    const input_entry = try app.services.getService("engine.input", 1);
    const input_service: *window.InputService = @ptrCast(@alignCast(@constCast(input_entry.api_ptr)));
    const window_entry = try app.services.getService("engine.window", 1);
    const window_service: *window.WindowService = @ptrCast(@alignCast(@constCast(window_entry.api_ptr)));
    const graphics_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(graphics_entry.api_ptr)));
    _ = graphics_wgpu;
    const tree = ui_core.treeOf(&app) orelse return error.UiTreeUnavailable;
    const widget_manager = app.resources.get(ui_widgets.WidgetManager) orelse return error.WidgetManagerUnavailable;
    const theme = app.resources.get(ui_plume.UiTheme) orelse return error.PlumeThemeUnavailable;
    tree.measure_text_fn = draw_2d.measureTextWidth;
    tree.measure_text_with_font_fn = draw_2d.measureTextWidthWithFont;
    tree.measure_text_ctx = draw_2d.rendererOf(&app);

    var cube = try render_3d.gltf.createCubeMesh(allocator, 0.5);
    defer cube.deinit();
    const cube_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var sphere = try createCitySphereMesh(allocator, 0.5, 8, 12);
    defer sphere.deinit();
    const pedestrian_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(sphere.vertices), sphere.indices);

    const camera_entity = try app.world.spawn();
    try app.world.set(camera_entity, camera.Camera, .{ .order = 0 });
    try app.world.set(camera_entity, camera.Projection, .{ .perspective = .{ .fov_rad = std.math.pi / 3.0, .near = 0.1, .far = 1000 } });
    const center: Vec3 = .{ 0, 0, 0 };
    const initial_pose = if (renderer_scale_mode)
        camera.CameraPose.lookAt(.{ -70, 80, 100 }, center, .{ 0, 1, 0 })
    else
        camera.CameraPose.lookAt(.{ -140, 180, 240 }, center, .{ 0, 1, 0 });
    try app.world.set(camera_entity, camera.CameraPose, initial_pose);
    try app.world.set(camera_entity, render_3d.pbr.PostProcessSettings, .{
        .auto_exposure = .{ .enabled = true, .min_ev100 = -2, .max_ev100 = 4, .speed_brighten = 1.2, .speed_darken = 2.5 },
        .bloom = .{ .enabled = true, .intensity = 0.22, .threshold = 1.1, .scatter = 0.65 },
        .tonemap_mode = .agx,
        .ssao = .{ .enabled = false },
    });
    try app.resources.insert(render_3d.pbr.AmbientLight, .{ .color = .{ 0.82, 0.88, 0.82 }, .brightness = 0.10 });
    try app.resources.insert(render_3d.pbr.SkyEnvironment, .{ .kind = .solid_color, .solid_color = .{ 0.60, 0.73, 0.86 } });
    try app.resources.insert(render_3d.pbr.FogSettings, .{
        .enabled = true,
        .color = .{ 0.55, 0.65, 0.76 },
        .density = 0.0004,
        .start_distance = 90,
    });
    const sun = try app.world.spawn();
    try app.world.set(sun, render_3d.pbr.DirectionalLight, .{
        .color = .{ 1.0, 0.86, 0.68 },
        .illuminance_lux = 12000,
        .direction = .{ -0.48, -0.82, -0.36 },
        .shadows_enabled = false,
        .cascade_count = 4,
        .cascades = .{ .maximum_distance = 180, .first_cascade_far_bound = 24 },
    });

    const target = try gfx.createSurface(1, 1440, 900);
    defer if (graphics.getDeviceService(&app)) |service| {
        _ = service.destroySurface(target);
    };
    const state = CityState{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx,
        .input = input_service,
        .window = window_service,
        .tree = tree,
        .widget_manager = widget_manager,
        .theme = theme,
        .render_target = target,
        .cube_mesh = cube_mesh,
        .pedestrian_mesh = pedestrian_mesh,
        .camera_entity = camera_entity,
        .sun_entity = sun,
        .yaw = std.math.atan2(initial_pose.forward[0], -initial_pose.forward[2]),
        .pitch = std.math.asin(std.math.clamp(initial_pose.forward[1], -0.999, 0.999)),
        .renderer_scale_mode = renderer_scale_mode,
        .plume_visible = !renderer_scale_mode,
    };
    try app.resources.insert(CityState, state);
    const city_state = app.resources.get(CityState).?;
    defer city_state.static_entities.deinit(allocator);
    defer city_state.cars.deinit(allocator);
    defer city_state.routes.deinit(allocator);
    defer city_state.pedestrians.deinit(allocator);
    defer city_state.street_lights.deinit(allocator);
    defer city_state.material_cache.deinit(allocator);
    defer {
        for (city_state.static_buckets.items) |*bucket| {
            if (bucket.mesh) |mesh| gpu_3d.destroyMesh3D(&app, mesh);
            bucket.vertices.deinit(allocator);
            bucket.indices.deinit(allocator);
        }
        city_state.static_buckets.deinit(allocator);
    }
    try createCityControlPanel(city_state);
    if (renderer_scale_mode) try createRendererScaleBenchmark(city_state) else try regenerate(city_state, INITIAL_SEED);
    try window_sdl3.runVisualLoop(&app);
}
