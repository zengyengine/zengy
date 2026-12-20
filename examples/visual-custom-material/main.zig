//! Visual Shader & Material Framework Showcase (`zig build run-visual-custom-material -Dzengy-profile=desktop`).
//!
//! Demonstrates WESL modular imports (`zengy::pbr::*`), `@if` feature flags,
//! `ExtendedMaterial(StandardMaterial, Ext)`, custom typed materials, multiple
//! instances sharing a material type, interactive camera orbit, and live WESL
//! hot-reload with diagnostic line mapping and fallback rollback.

const std = @import("std");
const zengy = @import("zengy");
const gpu_3d = @import("gpu_3d");

const engine = zengy.core;
const shaders = zengy.renderer.shaders;
const materials = zengy.renderer.materials;
const render_3d = zengy.renderer.render_3d;
const shapes = zengy.renderer.geometry;
const camera = zengy.renderer.camera;
const graphics = zengy.renderer.gpu;
const window = zengy.platform.window;
const scene = zengy.scene.graph;

// Separate types give each effect its own material registration.
const LavaMaterial = struct { tint: [4]f32 = .{ 2.8, 0.32, 0.025, 1 }, time: f32 = 0, scale: f32 = 7, _pad0: f32 = 0, _pad1: f32 = 0 };
const RadarMaterial = struct { tint: [4]f32 = .{ 0.08, 1.5, 0.45, 1 }, time: f32 = 0, scale: f32 = 5, _pad0: f32 = 0, _pad1: f32 = 0 };
const CeramicMaterial = struct { tint: [4]f32 = .{ 0.08, 0.55, 0.85, 1 }, time: f32 = 0, scale: f32 = 12, _pad0: f32 = 0, _pad1: f32 = 0 };

const PulseExt = struct {
    tint: [4]f32 = .{ 0.15, 0.9, 1.0, 1.0 },
    speed: f32 = 2.5,
    time: f32 = 0.0,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const DissolveExt = struct {
    edge_color: [4]f32 = .{ 3.5, 0.85, 0.1, 1.0 },
    cutoff: f32 = 0.0,
    edge_width: f32 = 0.09,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const WindExt = struct {
    wind_dir: [4]f32 = .{ 1.0, 0.0, 0.35, 0.25 },
    frequency: f32 = 3.2,
    time: f32 = 0.0,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const ToonMaterial = struct {
    base_color: [4]f32 = .{ 0.95, 0.45, 0.15, 1.0 },
    bands: f32 = 4.0,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
    _pad2: f32 = 0.0,
};
const IridescentMaterial = struct {
    shift: f32 = 0.0,
    intensity: f32 = 1.6,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const PlasmaMaterial = struct {
    time: f32 = 0.0,
    scale: f32 = 4.5,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const WaterMaterial = struct {
    deep_color: [4]f32 = .{ 0.01, 0.10, 0.22, 0.92 },
    time: f32 = 0.0,
    wave_height: f32 = 0.06,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};
const StylizedWaterMaterial = struct {
    base_color: [4]f32 = .{ 0.06, 0.55, 0.85, 0.92 },
    time: f32 = 0.0,
    wave_height: f32 = 0.07,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};

const PulseMaterial = materials.ExtendedMaterial(render_3d.pbr.StandardMaterial, PulseExt);
const DissolveMaterial = materials.ExtendedMaterial(render_3d.pbr.StandardMaterial, DissolveExt);
const WindMaterial = materials.ExtendedMaterial(render_3d.pbr.StandardMaterial, WindExt);

const DemoState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    rt: graphics.RenderTargetHandle,
    cam_ent: engine.EntityHandle,
    mat_reg: *render_3d.pbr.MaterialRegistry,
    lava_h: render_3d.pbr.MaterialHandle,
    radar_h: render_3d.pbr.MaterialHandle,
    pulse_h: render_3d.pbr.MaterialHandle,
    dissolve_h: render_3d.pbr.MaterialHandle,
    wind_h: render_3d.pbr.MaterialHandle,
    toon_h: render_3d.pbr.MaterialHandle,
    iridescent_h: render_3d.pbr.MaterialHandle,
    plasma_h: render_3d.pbr.MaterialHandle,
    water_h: render_3d.pbr.MaterialHandle,
    stylized_water_h: render_3d.pbr.MaterialHandle,
    wind_ent: engine.EntityHandle,
    cam_pos: [3]f32 = .{ 2.2, 4.6, 12.8 },
    cam_yaw: f32 = 0.158,
    cam_pitch: f32 = -0.256,
    effect_speed: f32 = 1.0,
    slower_was_down: bool = false,
    faster_was_down: bool = false,
    elapsed: f32 = 0.0,
    paused: bool = false,
    p_was_down: bool = false,
    r_was_down: bool = false,
    reload_count: u32 = 0,
    wesl_line_count: usize = 0,
    last_diag_msg: []const u8 = "OK (WESL linked)",
    lib: *shaders.ShaderLibrary,
    holo_reloaded_src: ?[]u8 = null,
};

fn demoUpdateSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    const dt: f32 = @floatCast(ctx.dt);

    if (st.input.isKeyDown(41)) { // Esc
        st.app.quit();
        return;
    }

    // FreeFly camera: WASD move, Q/E down/up, Arrow keys look (Right=79, Left=80, Down=81, Up=82).
    if (st.input.isKeyDown(80)) st.cam_yaw += 1.8 * dt;
    if (st.input.isKeyDown(79)) st.cam_yaw -= 1.8 * dt;
    if (st.input.isKeyDown(82)) st.cam_pitch = @min(1.2, st.cam_pitch + 1.4 * dt);
    if (st.input.isKeyDown(81)) st.cam_pitch = @max(-1.2, st.cam_pitch - 1.4 * dt);

    const cp = @cos(st.cam_pitch);
    const sp = @sin(st.cam_pitch);
    const sy = @sin(st.cam_yaw);
    const cy = @cos(st.cam_yaw);
    const fwd = [3]f32{ -sy * cp, sp, -cy * cp };
    const right = [3]f32{ cy, 0.0, -sy };
    const speed: f32 = 5.5 * dt;
    if (st.input.isKeyDown(26)) { // W
        st.cam_pos[0] += fwd[0] * speed;
        st.cam_pos[1] += fwd[1] * speed;
        st.cam_pos[2] += fwd[2] * speed;
    }
    if (st.input.isKeyDown(22)) { // S
        st.cam_pos[0] -= fwd[0] * speed;
        st.cam_pos[1] -= fwd[1] * speed;
        st.cam_pos[2] -= fwd[2] * speed;
    }
    if (st.input.isKeyDown(4)) { // A
        st.cam_pos[0] -= right[0] * speed;
        st.cam_pos[2] -= right[2] * speed;
    }
    if (st.input.isKeyDown(7)) { // D
        st.cam_pos[0] += right[0] * speed;
        st.cam_pos[2] += right[2] * speed;
    }
    if (st.input.isKeyDown(20)) st.cam_pos[1] -= speed; // Q
    if (st.input.isKeyDown(8)) st.cam_pos[1] += speed; // E

    if (ctx.world.get(st.cam_ent, camera.CameraPose)) |pose| {
        const target = [3]f32{ st.cam_pos[0] + fwd[0], st.cam_pos[1] + fwd[1], st.cam_pos[2] + fwd[2] };
        pose.* = camera.CameraPose.lookAt(st.cam_pos, target, .{ 0.0, 1.0, 0.0 });
    }

    // Toggle pause with P (scancode 19).
    const p_down = st.input.isKeyDown(19);
    if (p_down and !st.p_was_down) st.paused = !st.paused;
    st.p_was_down = p_down;

    // Trigger simulated WESL hot-reload with R (scancode 21).
    const r_down = st.input.isKeyDown(21);
    if (r_down and !st.r_was_down) {
        st.reload_count += 1;
        // Alternate between valid reload and cycle-rejected rollback to demonstrate diagnostics.
        if (st.reload_count % 2 == 1) {
            try st.lib.register("game://hologram_fs.wesl",
                \\import zengy::pbr::lighting;
                \\struct HologramParams {
                \\    tint: vec4<f32>,
                \\    speed: f32,
                \\    time: f32,
                \\    _pad0: f32,
                \\    _pad1: f32,
                \\}
                \\struct FrameInfo {
                \\    camera_pos_fog: vec4<f32>,
                \\}
                \\struct FragOut {
                \\    @location(0) color: vec4<f32>,
                \\    @location(1) motion: vec4<f32>,
                \\}
                \\@group(0) @binding(3) var<uniform> custom: HologramParams;
                \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
                \\@fragment
                \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
                \\    let N = normalize(v_world_normal);
                \\    let V = normalize(frame_u.camera_pos_fog.xyz - v_world_pos);
                \\    let fresnel = pow(max(1.0 - max(dot(N, V), 0.0), 0.0001), 1.8);
                \\    let bands = 0.5 + 0.5 * sin(v_world_pos.x * 28.0 + v_world_pos.y * 28.0 - custom.time * 6.0);
                \\    let col = mix(vec3<f32>(1.0, 0.2, 0.8), custom.tint.rgb, bands) * (0.4 + 2.6 * fresnel);
                \\    return FragOut(vec4<f32>(col, clamp(0.35 + fresnel * 0.65, 0.3, 0.96)), vec4<f32>(0.0));
                \\}
                \\
            );
            var composed = try shaders.composeWithFeatures(st.allocator, "game://hologram_fs.wesl", st.lib.asResolver(), .{});
            defer composed.deinit();
            _ = try st.mat_reg.updateShaderSources(PulseMaterial, null, composed.source);
            st.wesl_line_count = std.mem.count(u8, composed.source, "\n");
            st.last_diag_msg = "Hot reload OK (live GPU shader updated)";
        } else {
            try st.lib.register("game://bad_a.wesl", "import bad_b;\n");
            try st.lib.register("game://bad_b.wesl", "import bad_a;\n");
            if (shaders.compose(st.allocator, "game://bad_a.wesl", st.lib.asResolver())) |c| {
                var cc = c;
                cc.deinit();
            } else |_| {
                const diag = shaders.mapDiagnostic(null, "game://bad_a.wesl", .compose, 1, "ShaderImportCycle -> rolled back to last valid revision");
                st.last_diag_msg = diag.message;
            }
        }
    }
    st.r_was_down = r_down;

    const slower = st.input.isKeyDown(47); // [
    const faster = st.input.isKeyDown(48); // ]
    if (slower and !st.slower_was_down) st.effect_speed = @max(0.25, st.effect_speed * 0.5);
    if (faster and !st.faster_was_down) st.effect_speed = @min(4.0, st.effect_speed * 2.0);
    st.slower_was_down = slower;
    st.faster_was_down = faster;
    if (!st.paused) st.elapsed += dt * st.effect_speed;

    // 1. Update Hologram / Pulse ExtendedMaterial
    const pulse = 0.5 + 0.5 * @sin(st.elapsed * 2.5);
    _ = try st.mat_reg.updateTyped(PulseMaterial, st.pulse_h, .{
        .base = .{
            .base_color = .{ 0.1, 0.85, 1.0, 0.85 },
            .alpha_mode = .blend,
            .double_sided = true,
            .roughness = 0.2,
        },
        .extension = .{
            .tint = .{ 0.1 + 0.5 * pulse, 0.85, 1.0, 1.0 },
            .speed = 2.5,
            .time = st.elapsed,
        },
    });

    // 2. Update Dissolve ExtendedMaterial (procedural 3D noise + glowing edge + discard)
    const cutoff = 0.12 + 0.68 * (0.5 + 0.5 * @sin(st.elapsed * 1.1));
    _ = try st.mat_reg.updateTyped(DissolveMaterial, st.dissolve_h, .{
        .base = .{
            .base_color = .{ 0.25, 0.28, 0.36, 1.0 },
            .alpha_mode = .mask,
            .alpha_cutoff = cutoff,
            .double_sided = true,
            .roughness = 0.35,
        },
        .extension = .{
            .edge_color = .{ 4.0, 0.9, 0.12, 1.0 },
            .cutoff = cutoff,
            .edge_width = 0.09,
        },
    });

    // 3. Update Wind sway ExtendedMaterial (vertex shader wave deformation)
    _ = try st.mat_reg.updateTyped(WindMaterial, st.wind_h, .{
        .base = .{
            .base_color = .{ 0.2, 0.85, 0.4, 1.0 },
            .double_sided = true,
            .roughness = 0.45,
        },
        .extension = .{
            .wind_dir = .{ 1.0, 0.45, 0.0, 0.0 },
            .frequency = 3.2,
            .time = st.elapsed,
        },
    });

    _ = try st.mat_reg.updateTyped(LavaMaterial, st.lava_h, .{ .time = st.elapsed });
    _ = try st.mat_reg.updateTyped(RadarMaterial, st.radar_h, .{ .time = st.elapsed });

    // 4. Update Iridescent, Plasma & Water materials
    _ = try st.mat_reg.updateTyped(IridescentMaterial, st.iridescent_h, .{ .shift = st.elapsed * 0.8, .intensity = 1.6 });
    _ = try st.mat_reg.updateTyped(PlasmaMaterial, st.plasma_h, .{ .time = st.elapsed, .scale = 4.5 });
    _ = try st.mat_reg.updateTyped(WaterMaterial, st.water_h, .{ .time = st.elapsed, .wave_height = 0.06 });
    _ = try st.mat_reg.updateTyped(StylizedWaterMaterial, st.stylized_water_h, .{ .time = st.elapsed, .wave_height = 0.07 });
}

fn demoRenderSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoState) orelse return;
    var hud_buf: [256]u8 = undefined;
    const hud = std.fmt.bufPrint(&hud_buf, "Shader lab | WASD move | Q/E height | Arrows look | P pause | [/] speed {d:.2}x | R reload ({d}): {s}", .{
        st.effect_speed,
        st.reload_count,
        st.last_diag_msg,
    }) catch "visual-custom-material";
    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.06, .g = 0.08, .b = 0.12, .a = 1.0 } },
        .{ .text = .{ .x = 20.0, .y = 20.0, .content = hud, .color = .{ .r = 0.92, .g = 0.95, .b = 1.0, .a = 1.0 } } },
        .{ .text = .{ .x = 20.0, .y = 44.0, .content = "Back row: cellular lava | radar sweep | glazed tiles", .color = .{ .r = 0.65, .g = 0.85, .b = 0.95, .a = 1.0 } } },
    });
    _ = try st.gfx.present(st.rt);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var lib = shaders.ShaderLibrary.init(allocator);
    defer lib.deinit();
    try shaders.builtin.registerBuiltinModules(&lib);
    try lib.register("game://hologram_fs.wesl",
        \\import zengy::pbr::lighting;
        \\struct HologramParams {
        \\    tint: vec4<f32>,
        \\    speed: f32,
        \\    time: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FrameInfo {
        \\    camera_pos_fog: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: HologramParams;
        \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
        \\    let N = normalize(v_world_normal);
        \\    let V = normalize(frame_u.camera_pos_fog.xyz - v_world_pos);
        \\    let fresnel = pow(max(1.0 - max(dot(N, V), 0.0), 0.0001), 2.2);
        \\    let scan = 0.45 + 0.55 * sin(v_world_pos.y * 42.0 - custom.time * custom.speed * 4.0);
        \\    let grid = 0.85 + 0.15 * sin(v_world_pos.x * 24.0 + custom.time * 2.0);
        \\    let col = custom.tint.rgb * (0.25 + 2.4 * fresnel) * scan * grid;
        \\    return FragOut(vec4<f32>(col, clamp(0.28 + fresnel * 0.72, 0.25, 0.95)), vec4<f32>(0.0));
        \\}
        \\
    );
    try lib.register("game://dissolve_fs.wesl",
        \\struct DissolveParams {
        \\    edge_color: vec4<f32>,
        \\    cutoff: f32,
        \\    edge_width: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FrameInfo {
        \\    camera_pos_fog: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: DissolveParams;
        \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>, @builtin(front_facing) ff: bool) -> FragOut {
        \\    let p = v_world_pos * 4.2;
        \\    let n = 0.5 + 0.5 * (sin(p.x + cos(p.y * 1.7)) * cos(p.z * 1.3 + sin(p.x * 1.1)));
        \\    if (n < custom.cutoff) { discard; }
        \\    var N = normalize(v_world_normal);
        \\    if (!ff) { N = -N; }
        \\    let L = normalize(vec3<f32>(0.55, 0.85, 0.45));
        \\    let diff = max(dot(N, L), 0.0) * 0.8 + 0.2;
        \\    let base = vec3<f32>(0.18, 0.22, 0.28) * diff;
        \\    let edge_t = 1.0 - smoothstep(custom.cutoff, custom.cutoff + custom.edge_width, n);
        \\    let col = mix(base, custom.edge_color.rgb, edge_t);
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    try lib.register("game://wind_vs.wesl",
        \\struct PbrVertUniforms {
        \\    model: mat4x4<f32>,
        \\    normal_matrix: mat4x4<f32>,
        \\    mvp: mat4x4<f32>,
        \\    prev_mvp: mat4x4<f32>,
        \\    light_vp: array<mat4x4<f32>, 4>,
        \\    shadow_offset: vec4<f32>,
        \\    cascade_texel: vec4<f32>,
        \\    to_sun: vec4<f32>,
        \\}
        \\struct WindParams {
        \\    wind_dir: vec4<f32>,
        \\    frequency: f32,
        \\    time: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct VertexOutput {
        \\    @builtin(position) @invariant gl_Position: vec4<f32>,
        \\    @location(0) v_world_pos: vec3<f32>,
        \\    @location(1) v_world_normal: vec3<f32>,
        \\    @location(2) v_uv: vec2<f32>,
        \\    @location(3) v_light_pos: vec4<f32>,
        \\    @location(4) v_light_pos_1: vec4<f32>,
        \\    @location(5) v_light_pos_2: vec4<f32>,
        \\    @location(6) v_light_pos_3: vec4<f32>,
        \\    @location(7) v_prev_clip_pos: vec4<f32>,
        \\    @location(8) v_curr_clip_pos: vec4<f32>,
        \\    @location(9) motion_history_valid: f32,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: WindParams;
        \\@group(1) @binding(0) var<uniform> global: PbrVertUniforms;
        \\@vertex
        \\fn main(@location(0) in_pos: vec3<f32>, @location(1) in_normal: vec3<f32>, @location(2) in_uv: vec2<f32>) -> VertexOutput {
        \\    let h = clamp(in_pos.y + 0.5, 0.0, 1.0);
        \\    let wave = sin(in_pos.y * 4.0 + custom.time * custom.frequency) * 0.35 * h * h;
        \\    let disp_pos = in_pos + vec3<f32>(custom.wind_dir.x * wave, 0.0, custom.wind_dir.y * wave);
        \\    let wp = (global.model * vec4<f32>(disp_pos, 1.0)).xyz;
        \\    let wn = normalize((mat3x3<f32>(global.normal_matrix[0].xyz, global.normal_matrix[1].xyz, global.normal_matrix[2].xyz)) * in_normal);
        \\    let clip = global.mvp * vec4<f32>(disp_pos, 1.0);
        \\    let pclip = global.prev_mvp * vec4<f32>(disp_pos, 1.0);
        \\    let z4 = vec4<f32>(0.0);
        \\    return VertexOutput(clip, wp, wn, in_uv, z4, z4, z4, z4, pclip, clip, 0.0);
        \\}
        \\
    );
    try lib.register("game://wind_fs.wesl",
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
        \\    let N = normalize(v_world_normal);
        \\    let L = normalize(vec3<f32>(0.55, 0.85, 0.45));
        \\    let diff = max(dot(N, L), 0.0);
        \\    let h = clamp(v_world_pos.y * 0.5, 0.0, 1.0);
        \\    let tip = mix(vec3<f32>(0.12, 0.45, 0.22), vec3<f32>(0.45, 0.95, 0.38), h);
        \\    let col = tip * (0.28 + 0.85 * diff);
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    try lib.register("game://toon_fs.wesl",
        \\struct ToonParams {
        \\    base_color: vec4<f32>,
        \\    bands: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\    _pad2: f32,
        \\}
        \\struct FrameInfo {
        \\    camera_pos_fog: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: ToonParams;
        \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
        \\    let N = normalize(v_world_normal);
        \\    let L = normalize(vec3<f32>(0.55, 0.85, 0.45));
        \\    let V = normalize(frame_u.camera_pos_fog.xyz - v_world_pos);
        \\    let ndotl = max(dot(N, L), 0.0);
        \\    let q = floor(ndotl * custom.bands) / max(custom.bands, 1.0);
        \\    let H = normalize(L + V);
        \\    let spec = step(0.92, max(dot(N, H), 0.0)) * 0.75;
        \\    let rim = step(0.68, 1.0 - max(dot(N, V), 0.0));
        \\    let col = custom.base_color.rgb * (0.22 + 0.85 * q) + vec3<f32>(spec) - vec3<f32>(rim * 0.25);
        \\    return FragOut(vec4<f32>(max(col, vec3<f32>(0.02)), 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    var holo_fs_comp = try shaders.composeWithFeatures(allocator, "game://hologram_fs.wesl", lib.asResolver(), .{});
    defer holo_fs_comp.deinit();
    var dis_fs_comp = try shaders.composeWithFeatures(allocator, "game://dissolve_fs.wesl", lib.asResolver(), .{});
    defer dis_fs_comp.deinit();
    var wind_vs_comp = try shaders.composeWithFeatures(allocator, "game://wind_vs.wesl", lib.asResolver(), .{});
    defer wind_vs_comp.deinit();
    var wind_fs_comp = try shaders.composeWithFeatures(allocator, "game://wind_fs.wesl", lib.asResolver(), .{});
    defer wind_fs_comp.deinit();
    var toon_fs_comp = try shaders.composeWithFeatures(allocator, "game://toon_fs.wesl", lib.asResolver(), .{});
    defer toon_fs_comp.deinit();
    try lib.register("game://iridescent_fs.wesl",
        \\struct IridescentParams {
        \\    shift: f32,
        \\    intensity: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FrameInfo {
        \\    camera_pos_fog: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: IridescentParams;
        \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>) -> FragOut {
        \\    let N = normalize(v_world_normal);
        \\    let V = normalize(frame_u.camera_pos_fog.xyz - v_world_pos);
        \\    let L = normalize(vec3<f32>(0.55, 0.85, 0.45));
        \\    let fresnel = pow(max(1.0 - max(dot(N, V), 0.0), 0.0001), 1.6);
        \\    let phase = fresnel * 10.0 + custom.shift;
        \\    let rainbow = 0.5 + 0.5 * cos(phase + vec3<f32>(0.0, 2.094, 4.188));
        \\    let spec = pow(max(dot(N, normalize(L + V)), 0.0001), 48.0) * 1.2;
        \\    let col = rainbow * (0.35 + fresnel * custom.intensity) + vec3<f32>(spec);
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    try lib.register("game://plasma_fs.wesl",
        \\struct PlasmaParams {
        \\    time: f32,
        \\    scale: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: PlasmaParams;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    let p = v_world_pos * custom.scale;
        \\    let t = custom.time * 2.2;
        \\    let v = sin(p.x + t) + sin(p.y * 1.3 - t * 0.8) + sin(p.z * 1.1 + p.x * 0.7 + t * 1.2);
        \\    let n = 0.5 + 0.5 * sin(v * 2.0);
        \\    let col = mix(vec3<f32>(0.15, 0.04, 0.35), vec3<f32>(1.8, 0.35, 1.2), n) + vec3<f32>(0.1, 0.7, 1.5) * pow(max(n, 0.0001), 4.0);
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    var irid_fs_comp = try shaders.composeWithFeatures(allocator, "game://iridescent_fs.wesl", lib.asResolver(), .{});
    defer irid_fs_comp.deinit();
    var plasma_fs_comp = try shaders.composeWithFeatures(allocator, "game://plasma_fs.wesl", lib.asResolver(), .{});
    defer plasma_fs_comp.deinit();
    try lib.register("game://water_vs.wesl",
        \\struct PbrVertUniforms {
        \\    model: mat4x4<f32>,
        \\    normal_matrix: mat4x4<f32>,
        \\    mvp: mat4x4<f32>,
        \\    prev_mvp: mat4x4<f32>,
        \\    light_vp: array<mat4x4<f32>, 4>,
        \\    shadow_offset: vec4<f32>,
        \\    cascade_texel: vec4<f32>,
        \\    to_sun: vec4<f32>,
        \\}
        \\struct WaterParams {
        \\    deep_color: vec4<f32>,
        \\    time: f32,
        \\    wave_height: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct VertexOutput {
        \\    @builtin(position) @invariant gl_Position: vec4<f32>,
        \\    @location(0) v_world_pos: vec3<f32>,
        \\    @location(1) v_world_normal: vec3<f32>,
        \\    @location(2) v_uv: vec2<f32>,
        \\    @location(3) v_light_pos: vec4<f32>,
        \\    @location(4) v_light_pos_1: vec4<f32>,
        \\    @location(5) v_light_pos_2: vec4<f32>,
        \\    @location(6) v_light_pos_3: vec4<f32>,
        \\    @location(7) v_prev_clip_pos: vec4<f32>,
        \\    @location(8) v_curr_clip_pos: vec4<f32>,
        \\    @location(9) motion_history_valid: f32,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: WaterParams;
        \\@group(1) @binding(0) var<uniform> global: PbrVertUniforms;
        \\@vertex
        \\fn main(@location(0) in_pos: vec3<f32>, @location(1) in_normal: vec3<f32>, @location(2) in_uv: vec2<f32>) -> VertexOutput {
        \\    let t = custom.time;
        \\    let amp = custom.wave_height;
        \\    let p1 = dot(in_pos.xz, vec2<f32>(1.3, 0.8)) + t * 2.1;
        \\    let p2 = dot(in_pos.xz, vec2<f32>(-0.9, 1.5)) + t * 2.7;
        \\    let p3 = dot(in_pos.xz, vec2<f32>(2.1, -1.7)) + t * 3.4;
        \\    let h1 = sin(p1) * amp;
        \\    let h2 = sin(p2) * amp * 0.55;
        \\    let h3 = sin(p3) * amp * 0.30;
        \\    let disp = in_pos + vec3<f32>(cos(p1) * amp * 0.35, h1 + h2 + h3, cos(p2) * amp * 0.25);
        \\    let dx = cos(p1) * 1.3 * amp - cos(p2) * 0.9 * amp * 0.55 + cos(p3) * 2.1 * amp * 0.30;
        \\    let dz = cos(p1) * 0.8 * amp + cos(p2) * 1.5 * amp * 0.55 - cos(p3) * 1.7 * amp * 0.30;
        \\    let wn = normalize(vec3<f32>(-dx, 1.0, -dz));
        \\    let crest = clamp((h1 + h2 + h3) / max(amp * 1.4, 0.001) * 0.5 + 0.5, 0.0, 1.0);
        \\    let wp = (global.model * vec4<f32>(disp, 1.0)).xyz;
        \\    let clip = global.mvp * vec4<f32>(disp, 1.0);
        \\    let z4 = vec4<f32>(0.0);
        \\    return VertexOutput(clip, wp, wn, vec2<f32>(crest, in_uv.y), z4, z4, z4, z4, clip, clip, 0.0);
        \\}
        \\
    );
    try lib.register("game://water_fs.wesl",
        \\import zengy::prepass;
        \\struct WaterParams {
        \\    deep_color: vec4<f32>,
        \\    time: f32,
        \\    wave_height: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FrameInfo {
        \\    camera_pos_fog: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: WaterParams;
        \\@group(3) @binding(0) var<uniform> frame_u: FrameInfo;
        \\fn mod289_3(x: vec3<f32>) -> vec3<f32> { return x - floor(x * (1.0 / 289.0)) * 289.0; }
        \\fn mod289_2(x: vec2<f32>) -> vec2<f32> { return x - floor(x * (1.0 / 289.0)) * 289.0; }
        \\fn permute3(x: vec3<f32>) -> vec3<f32> { return mod289_3(((x * 34.0) + 1.0) * x); }
        \\fn snoise(v: vec2<f32>) -> f32 {
        \\    let C = vec4<f32>(0.211324865405187, 0.366025403784439, -0.577350269189626, 0.024390243902439);
        \\    var i = floor(v + dot(v, C.yy));
        \\    let x0 = v - i + dot(i, C.xx);
        \\    let i1 = select(vec2<f32>(0.0, 1.0), vec2<f32>(1.0, 0.0), x0.x > x0.y);
        \\    var x12 = x0.xyxy + C.xxzz;
        \\    x12 = vec4<f32>(x12.xy - i1, x12.zw);
        \\    i = mod289_2(i);
        \\    let p = permute3(permute3(i.y + vec3<f32>(0.0, i1.y, 1.0)) + i.x + vec3<f32>(0.0, i1.x, 1.0));
        \\    var m = max(0.5 - vec3<f32>(dot(x0, x0), dot(x12.xy, x12.xy), dot(x12.zw, x12.zw)), vec3<f32>(0.0));
        \\    m = m * m;
        \\    m = m * m;
        \\    let x = 2.0 * fract(p * C.www) - 1.0;
        \\    let h = abs(x) - 0.5;
        \\    let ox = floor(x + 0.5);
        \\    let a0 = x - ox;
        \\    m *= 1.79284291400159 - 0.85373472095314 * (a0 * a0 + h * h);
        \\    let g = vec3<f32>(a0.x * x0.x + h.x * x0.y, a0.y * x12.x + h.y * x12.y, a0.z * x12.z + h.z * x12.w);
        \\    return 130.0 * dot(m, g);
        \\}
        \\fn water_fbm(p_in: vec2<f32>, t: f32) -> f32 {
        \\    let rot = mat2x2<f32>(0.8, 0.6, -0.6, 0.8);
        \\    var p = p_in;
        \\    var v = 0.0;
        \\    var amp = 0.5;
        \\    for (var i = 0; i < 4; i = i + 1) {
        \\        let drift = vec2<f32>(t * (0.28 + f32(i) * 0.08), -t * (0.19 + f32(i) * 0.06));
        \\        v += amp * snoise(p + drift);
        \\        p = (rot * p) * 2.03 + vec2<f32>(4.7, 2.3);
        \\        amp *= 0.48;
        \\    }
        \\    return v;
        \\}
        \\@fragment
        \\fn main(@builtin(position) frag_coord: vec4<f32>, @location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
        \\    let t = custom.time;
        \\    let p = v_world_pos.xz * 1.1;
        \\    let e = 0.04;
        \\    let h_c = water_fbm(p, t);
        \\    let h_x = water_fbm(p + vec2<f32>(e, 0.0), t);
        \\    let h_z = water_fbm(p + vec2<f32>(0.0, e), t);
        \\    let ripple_n = vec3<f32>((h_c - h_x) / e * 0.14, 0.0, (h_c - h_z) / e * 0.14);
        \\    let N = normalize(v_world_normal + ripple_n);
        \\    let V = normalize(frame_u.camera_pos_fog.xyz - v_world_pos);
        \\    let L = normalize(vec3<f32>(0.55, 0.85, 0.45));
        \\    let R = reflect(-V, N);
        \\    let fresnel = 0.04 + 0.96 * pow(max(1.0 - max(dot(N, V), 0.0), 0.0001), 4.5);
        \\    let sky_grad = mix(vec3<f32>(0.72, 0.85, 0.96), vec3<f32>(0.24, 0.50, 0.82), clamp(R.y, 0.0, 1.0));
        \\    let dims = vec2<f32>(textureDimensions(zengy_scene_depth_tex, 0));
        \\    let screen_uv = frag_coord.xy / max(dims, vec2<f32>(1.0));
        \\    let refract_uv = screen_uv + N.xz * 0.02;
        \\    let bg_col = zengy_scene_color(refract_uv);
        \\    let bg_d = zengy_linear_depth(zengy_scene_depth(frag_coord), 0.1, 200.0);
        \\    let surf_d = zengy_linear_depth(frag_coord.z, 0.1, 200.0);
        \\    let water_depth = max(bg_d - surf_d, 0.0);
        \\    let shallow_col = vec3<f32>(0.06, 0.44, 0.50);
        \\    let deep_col = vec3<f32>(0.02, 0.16, 0.30);
        \\    let depth_t = 1.0 - exp(-water_depth * 0.95);
        \\    let body_col = mix(shallow_col, deep_col, depth_t);
        \\    let refracted = mix(bg_col * mix(vec3<f32>(1.0), body_col * 2.2, depth_t), body_col, clamp(depth_t * 0.85, 0.15, 0.88));
        \\    let sss = vec3<f32>(0.04, 0.48, 0.52) * pow(max(dot(V, -L + N * 0.45), 0.0001), 3.0) * (0.35 + 0.65 * v_uv.x);
        \\    let H = normalize(L + V);
        \\    let spec = pow(max(dot(N, H), 0.0001), 260.0) * 3.8 + pow(max(dot(N, H), 0.0001), 36.0) * 0.22;
        \\    let shore_raw = zengy_water_shore_foam(frag_coord, 0.1, 200.0, 0.38);
        \\    let shore_foam = smoothstep(0.45, 0.85, shore_raw * (0.75 + 0.35 * h_c));
        \\    let water_col = mix(refracted + sss, sky_grad, fresnel) + vec3<f32>(spec);
        \\    let col = mix(water_col, vec3<f32>(0.93, 0.97, 1.0), clamp(shore_foam, 0.0, 0.82));
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
        \\
    );
    var water_vs_comp = try shaders.composeWithFeatures(allocator, "game://water_vs.wesl", lib.asResolver(), .{});
    defer water_vs_comp.deinit();
    var water_fs_comp = try shaders.composeWithFeatures(allocator, "game://water_fs.wesl", lib.asResolver(), .{});
    defer water_fs_comp.deinit();
    try lib.register("game://stylized_water_fs.wesl",
        \\import zengy::prepass;
        \\struct WaterParams {
        \\    base_color: vec4<f32>,
        \\    time: f32,
        \\    wave_height: f32,
        \\    _pad0: f32,
        \\    _pad1: f32,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: WaterParams;
        \\fn cell2(p: vec2<f32>) -> vec2<f32> {
        \\    return fract(sin(vec2<f32>(dot(p, vec2<f32>(127.1, 311.7)), dot(p, vec2<f32>(269.5, 183.3)))) * 43758.5453);
        \\}
        \\fn voronoi_edge(x: vec2<f32>, t: f32) -> f32 {
        \\    let n = floor(x);
        \\    let f = x - n;
        \\    var md = 8.0;
        \\    for (var j = -1; j <= 1; j = j + 1) {
        \\        for (var i = -1; i <= 1; i = i + 1) {
        \\            let g = vec2<f32>(f32(i), f32(j));
        \\            var o = cell2(n + g);
        \\            o = 0.5 + 0.5 * sin(t * 1.4 + 6.2831 * o);
        \\            let r = g + o - f;
        \\            md = min(md, dot(r, r));
        \\        }
        \\    }
        \\    return sqrt(md);
        \\}
        \\@fragment
        \\fn main(@builtin(position) frag_coord: vec4<f32>, @location(0) v_world_pos: vec3<f32>, @location(1) v_world_normal: vec3<f32>, @location(2) v_uv: vec2<f32>) -> FragOut {
        \\    let v1 = voronoi_edge(v_world_pos.xz * 1.6, custom.time);
        \\    let band = floor(v_uv.x * 3.0) / 3.0;
        \\    let water = mix(custom.base_color.rgb * 0.65, custom.base_color.rgb * 1.25, band);
        \\    let caustic = step(0.78, v1);
        \\    let shore = step(0.45, zengy_water_shore_foam(frag_coord, 0.1, 200.0, 0.42));
        \\    let crest_foam = step(0.84, v_uv.x);
        \\    let col = mix(water, vec3<f32>(0.94, 0.98, 1.0), max(max(caustic * 0.60, crest_foam), shore));
        \\    return FragOut(vec4<f32>(col, 0.92), vec4<f32>(0.0));
        \\}
        \\
    );
    var stylized_water_fs_comp = try shaders.composeWithFeatures(allocator, "game://stylized_water_fs.wesl", lib.asResolver(), .{});
    defer stylized_water_fs_comp.deinit();
    const wesl_lines = std.mem.count(u8, holo_fs_comp.source, "\n") +
        std.mem.count(u8, dis_fs_comp.source, "\n") +
        std.mem.count(u8, wind_vs_comp.source, "\n") +
        std.mem.count(u8, toon_fs_comp.source, "\n");

    var app = engine.App.init(allocator, .{});
    defer app.deinit();
    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop });
    if (comptime @hasDecl(zengy.platform, "sdl3")) {
        try app.resources.insert(zengy.platform.sdl3.window.WindowConfig, .{
            .title = "zengy - WESL Shader & Material Framework Showcase",
            .width = 1280,
            .height = 720,
            .resizable = true,
        });
    }
    try app.scheduler.addSystem(.{ .name = "demo.mat_update", .stage = .update, .run = demoUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "demo.mat_render", .stage = .render_extract, .after = &.{"render3d.extract"}, .run = demoRenderSystem });
    try app.initialize();

    const mat_reg = app.resources.get(render_3d.pbr.MaterialRegistry) orelse return error.MissingMaterialRegistry;

    try mat_reg.registerType(PulseMaterial, .{
        .name = "pulse_extended_pbr",
        .shaders = .{ .vertex = .{ .id = 1 }, .fragment = .{ .id = 2 } },
        .compiled_fs_wgsl = holo_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "tint", .offset = 0, .kind = .vec4f },
            .{ .field_name = "speed", .offset = 16, .kind = .f32 },
            .{ .field_name = "time", .offset = 20, .kind = .f32 },
        } },
        .feature_flags = &.{"CUSTOM_POST_LIGHTING"},
        .pipeline = .{ .phase = .transparent, .cull = .none, .casts_shadows = false },
    });
    try mat_reg.registerType(DissolveMaterial, .{
        .name = "dissolve_extended_pbr",
        .shaders = .{ .vertex = .{ .id = 3 }, .fragment = .{ .id = 4 } },
        .compiled_fs_wgsl = dis_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "edge_color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "cutoff", .offset = 16, .kind = .f32 },
            .{ .field_name = "edge_width", .offset = 20, .kind = .f32 },
        } },
        .feature_flags = &.{"CUSTOM_ALPHA_COVERAGE"},
        .pipeline = .{ .phase = .masked, .cull = .none },
    });
    try mat_reg.registerType(WindMaterial, .{
        .name = "wind_extended_pbr",
        .shaders = .{ .vertex = .{ .id = 5 }, .fragment = .{ .id = 6 } },
        .compiled_vs_wgsl = wind_vs_comp.source,
        .compiled_fs_wgsl = wind_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "wind_dir", .offset = 0, .kind = .vec4f },
            .{ .field_name = "frequency", .offset = 16, .kind = .f32 },
            .{ .field_name = "time", .offset = 20, .kind = .f32 },
        } },
        .feature_flags = &.{"CUSTOM_VERTEX_DEFORM"},
        .pipeline = .{ .bounds_expansion = 0.5, .cull = .none },
    });
    try mat_reg.registerType(ToonMaterial, .{
        .name = "toon_custom",
        .shaders = .{ .vertex = .{ .id = 7 }, .fragment = .{ .id = 8 } },
        .compiled_fs_wgsl = toon_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "base_color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "bands", .offset = 16, .kind = .f32 },
        } },
    });
    try mat_reg.registerType(IridescentMaterial, .{
        .name = "iridescent_custom",
        .shaders = .{ .vertex = .{ .id = 9 }, .fragment = .{ .id = 10 } },
        .compiled_fs_wgsl = irid_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 16 }},
        .uniform_layout = .{ .total_size = 16, .fields = &.{
            .{ .field_name = "shift", .offset = 0, .kind = .f32 },
            .{ .field_name = "intensity", .offset = 4, .kind = .f32 },
        } },
    });
    try mat_reg.registerType(PlasmaMaterial, .{
        .name = "plasma_custom",
        .shaders = .{ .vertex = .{ .id = 11 }, .fragment = .{ .id = 12 } },
        .compiled_fs_wgsl = plasma_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 16 }},
        .uniform_layout = .{ .total_size = 16, .fields = &.{
            .{ .field_name = "time", .offset = 0, .kind = .f32 },
            .{ .field_name = "scale", .offset = 4, .kind = .f32 },
        } },
    });
    try mat_reg.registerType(WaterMaterial, .{
        .name = "water_custom",
        .shaders = .{ .vertex = .{ .id = 13 }, .fragment = .{ .id = 14 } },
        .compiled_vs_wgsl = water_vs_comp.source,
        .compiled_fs_wgsl = water_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "deep_color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "time", .offset = 16, .kind = .f32 },
            .{ .field_name = "wave_height", .offset = 20, .kind = .f32 },
        } },
        .pipeline = .{ .phase = .transparent, .cull = .none, .casts_shadows = false, .needs_scene_color = true, .needs_scene_depth = true },
    });

    try mat_reg.registerType(StylizedWaterMaterial, .{
        .name = "stylized_water_custom",
        .shaders = .{ .vertex = .{ .id = 15 }, .fragment = .{ .id = 16 } },
        .compiled_vs_wgsl = water_vs_comp.source,
        .compiled_fs_wgsl = stylized_water_fs_comp.source,
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "base_color", .offset = 0, .kind = .vec4f },
            .{ .field_name = "time", .offset = 16, .kind = .f32 },
            .{ .field_name = "wave_height", .offset = 20, .kind = .f32 },
        } },
        .pipeline = .{ .phase = .transparent, .cull = .none, .casts_shadows = false, .needs_scene_color = true, .needs_scene_depth = true },
    });

    try mat_reg.registerType(LavaMaterial, .{
        .name = "lava_showcase",
        .shaders = .{ .vertex = .{ .id = 21 }, .fragment = .{ .id = 22 } },
        .compiled_fs_wgsl = @embedFile("lava.wgsl"),
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "tint", .offset = 0, .kind = .vec4f },
            .{ .field_name = "time", .offset = 16, .kind = .f32 },
            .{ .field_name = "scale", .offset = 20, .kind = .f32 },
        } },
    });
    try mat_reg.registerType(RadarMaterial, .{
        .name = "radar_showcase",
        .shaders = .{ .vertex = .{ .id = 23 }, .fragment = .{ .id = 24 } },
        .compiled_fs_wgsl = @embedFile("radar.wgsl"),
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "tint", .offset = 0, .kind = .vec4f },
            .{ .field_name = "time", .offset = 16, .kind = .f32 },
            .{ .field_name = "scale", .offset = 20, .kind = .f32 },
        } },
    });
    try mat_reg.registerType(CeramicMaterial, .{
        .name = "ceramic_showcase",
        .shaders = .{ .vertex = .{ .id = 25 }, .fragment = .{ .id = 26 } },
        .compiled_fs_wgsl = @embedFile("ceramic.wgsl"),
        .bindings = &.{.{ .group = 0, .binding = 3, .kind = .uniform_buffer, .min_size = 32 }},
        .uniform_layout = .{ .total_size = 32, .fields = &.{
            .{ .field_name = "tint", .offset = 0, .kind = .vec4f },
            .{ .field_name = "time", .offset = 16, .kind = .f32 },
            .{ .field_name = "scale", .offset = 20, .kind = .f32 },
        } },
    });
    const lava_h = try mat_reg.addTyped(LavaMaterial, .{});
    const radar_h = try mat_reg.addTyped(RadarMaterial, .{});
    const ceramic_h = try mat_reg.addTyped(CeramicMaterial, .{});
    const pulse_h = try mat_reg.addTyped(PulseMaterial, .{});
    const dissolve_h = try mat_reg.addTyped(DissolveMaterial, .{});
    const wind_h = try mat_reg.addTyped(WindMaterial, .{});
    const toon_h = try mat_reg.addTyped(ToonMaterial, .{});
    const iridescent_h = try mat_reg.addTyped(IridescentMaterial, .{});
    const plasma_h = try mat_reg.addTyped(PlasmaMaterial, .{});
    const water_h = try mat_reg.addTyped(WaterMaterial, .{});
    const stylized_water_h = try mat_reg.addTyped(StylizedWaterMaterial, .{});
    const ground_h = try mat_reg.add(.{ .base_color = .{ 0.25, 0.28, 0.34, 1.0 }, .roughness = 0.85 });

    var ground_sm = try (shapes.Plane{}).mesh(allocator);
    defer ground_sm.deinit();
    var sphere_sm = try (shapes.Sphere{}).mesh(allocator);
    defer sphere_sm.deinit();
    var cube_sm = try (shapes.Cuboid{}).mesh(allocator);
    defer cube_sm.deinit();
    var cyl_sm = try (shapes.Cylinder{}).mesh(allocator);
    defer cyl_sm.deinit();
    var torus_sm = try (shapes.Torus{}).mesh(allocator);
    defer torus_sm.deinit();
    var water_sm = try (shapes.Plane{ .size = .{ 6.0, 6.0 }, .subdivisions = .{ 24, 24 } }).mesh(allocator);
    defer water_sm.deinit();

    const ground_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(ground_sm.vertices), ground_sm.indices);
    const sphere_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(sphere_sm.vertices), sphere_sm.indices);
    const cube_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cube_sm.vertices), cube_sm.indices);
    const cyl_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cyl_sm.vertices), cyl_sm.indices);
    const torus_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(torus_sm.vertices), torus_sm.indices);
    const water_mesh = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(water_sm.vertices), water_sm.indices);

    const g_ent = try app.world.spawn();
    try app.world.set(g_ent, scene.incremental.LocalTransform3D, .{});
    try app.world.set(g_ent, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(g_ent, render_3d.MeshRef, .{ .mesh_asset = @bitCast(ground_mesh), .material_handle = ground_h });

    // Pulse sphere (left)
    const e1 = try app.world.spawn();
    try app.world.set(e1, scene.incremental.LocalTransform3D, .{ .translation = .{ -2.4, 0.9, 0.0 } });
    try app.world.set(e1, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e1, render_3d.MeshRef, .{ .mesh_asset = @bitCast(sphere_mesh), .material_handle = pulse_h });

    // Dissolve cube (center-left)
    const e2 = try app.world.spawn();
    try app.world.set(e2, scene.incremental.LocalTransform3D, .{ .translation = .{ -0.8, 0.9, 0.0 } });
    try app.world.set(e2, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e2, render_3d.MeshRef, .{ .mesh_asset = @bitCast(cube_mesh), .material_handle = dissolve_h });

    // Wind cylinder (center-right)
    const e3 = try app.world.spawn();
    try app.world.set(e3, scene.incremental.LocalTransform3D, .{ .translation = .{ 1.8, 1.0, 0.0 } });
    try app.world.set(e3, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e3, render_3d.MeshRef, .{ .mesh_asset = @bitCast(cyl_mesh), .material_handle = wind_h });

    // Toon torus (right)
    const e4 = try app.world.spawn();
    try app.world.set(e4, scene.incremental.LocalTransform3D, .{ .translation = .{ 3.4, 0.9, 0.0 } });
    try app.world.set(e4, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e4, render_3d.MeshRef, .{ .mesh_asset = @bitCast(torus_mesh), .material_handle = toon_h });

    // Back row compares cellular emission, animated radar and tiled ceramic.
    for ([_]struct { x: f32, mesh: u64, material: render_3d.pbr.MaterialHandle }{
        .{ .x = -2.5, .mesh = @bitCast(sphere_mesh), .material = lava_h },
        .{ .x = 0.0, .mesh = @bitCast(cyl_mesh), .material = radar_h },
        .{ .x = 2.5, .mesh = @bitCast(cube_mesh), .material = ceramic_h },
    }) |sample| {
        const entity = try app.world.spawn();
        try app.world.set(entity, scene.incremental.LocalTransform3D, .{ .translation = .{ sample.x, 0.9, -3.0 } });
        try app.world.set(entity, scene.incremental.GlobalTransform3D, .{});
        try app.world.set(entity, render_3d.MeshRef, .{ .mesh_asset = sample.mesh, .material_handle = sample.material });
    }

    const light_ent = try app.world.spawn();
    try app.world.set(light_ent, render_3d.pbr.DirectionalLight, .{ .direction = .{ -0.45, -1.0, -0.35 } });

    const cam_ent = try app.world.spawn();
    try app.world.set(cam_ent, camera.Camera, .{});
    try app.world.set(cam_ent, camera.CameraPose, camera.CameraPose.lookAt(.{ 2.2, 4.6, 12.8 }, .{ 0.0, 0.9, -1.0 }, .{ 0.0, 1.0, 0.0 }));
    try app.world.set(cam_ent, camera.PerspectiveProjection, .{});

    const i_entry = try app.services.getService("engine.input", 1);
    const input_svc: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx_svc: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));
    const px = if (comptime @hasDecl(zengy.platform, "sdl3")) zengy.platform.sdl3.window.pixelSize(&app) else null;
    const rt = try gfx_svc.createSurface(1, if (px) |p| p.width else 1280, if (px) |p| p.height else 720);

    // Iridescent sphere (far left)
    const e5 = try app.world.spawn();
    try app.world.set(e5, scene.incremental.LocalTransform3D, .{ .translation = .{ -4.0, 0.9, 0.0 } });
    try app.world.set(e5, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e5, render_3d.MeshRef, .{ .mesh_asset = @bitCast(sphere_mesh), .material_handle = iridescent_h });

    // Plasma torus (far right)
    const e6 = try app.world.spawn();
    try app.world.set(e6, scene.incremental.LocalTransform3D, .{ .translation = .{ 4.0, 0.9, 0.0 } });
    try app.world.set(e6, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e6, render_3d.MeshRef, .{ .mesh_asset = @bitCast(torus_mesh), .material_handle = plasma_h });

    // Submerged pillars in the water to showcase depth-based shore foam & refraction
    const p1 = try app.world.spawn();
    try app.world.set(p1, scene.incremental.LocalTransform3D, .{ .translation = .{ -3.2, 0.25, 4.2 }, .scale = .{ 0.65, 0.9, 0.65 } });
    try app.world.set(p1, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(p1, render_3d.MeshRef, .{ .mesh_asset = @bitCast(cube_mesh), .material_handle = ground_h });

    const p2 = try app.world.spawn();
    try app.world.set(p2, scene.incremental.LocalTransform3D, .{ .translation = .{ 3.5, 0.25, 4.5 }, .scale = .{ 0.65, 0.9, 0.65 } });
    try app.world.set(p2, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(p2, render_3d.MeshRef, .{ .mesh_asset = @bitCast(cyl_mesh), .material_handle = ground_h });

    // Realistic Water plane (left)
    const e_water = try app.world.spawn();
    try app.world.set(e_water, scene.incremental.LocalTransform3D, .{ .translation = .{ -3.5, 0.08, 4.5 } });
    try app.world.set(e_water, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e_water, render_3d.MeshRef, .{ .mesh_asset = @bitCast(water_mesh), .material_handle = water_h });

    // Stylized Voronoi Water plane (right)
    const e_stylized_water = try app.world.spawn();
    try app.world.set(e_stylized_water, scene.incremental.LocalTransform3D, .{ .translation = .{ 3.5, 0.08, 4.5 } });
    try app.world.set(e_stylized_water, scene.incremental.GlobalTransform3D, .{});
    try app.world.set(e_stylized_water, render_3d.MeshRef, .{ .mesh_asset = @bitCast(water_mesh), .material_handle = stylized_water_h });

    try app.resources.insert(DemoState, .{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx_svc,
        .input = input_svc,
        .rt = rt,
        .cam_ent = cam_ent,
        .mat_reg = mat_reg,
        .lava_h = lava_h,
        .radar_h = radar_h,
        .pulse_h = pulse_h,
        .dissolve_h = dissolve_h,
        .wind_h = wind_h,
        .toon_h = toon_h,
        .iridescent_h = iridescent_h,
        .plasma_h = plasma_h,
        .water_h = water_h,
        .stylized_water_h = stylized_water_h,
        .wind_ent = e3,
        .wesl_line_count = wesl_lines,
        .lib = &lib,
    });

    if (comptime @hasDecl(zengy.platform, "sdl3")) try zengy.platform.sdl3.window.runVisualLoop(&app);
}
