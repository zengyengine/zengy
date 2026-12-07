//! Visual Animation & Character Controller Demo (`examples/visual-animation/main.zig`).
//!
//! Loads `.tmp/ANimation/UAL/Unreal-Godot/UAL1_Standard.glb` (or `--glb <path>`),
//! spawns the skinned character with `animation.AnimationService`, and provides a
//! third-person character controller + clip switcher to test skeletal animation and GPU skinning.
//!
//! Controls:
//!   WASD / Arrows : Move character
//!   Shift         : Sprint
//!   C             : Toggle crouch
//!   Space         : Play Dance / Action clip
//!   [ / ]         : Previous / Next animation clip
//!   1..9          : Play clip 0..8
//!   P             : Pause / Resume animation
//!   Q / E         : Orbit camera yaw
//!   R             : Reset character position
//!   Esc           : Quit
//!
//! Run with: `zig build run-visual-animation -Dzengy-profile=desktop`

const std = @import("std");
const zengy = @import("zengy");
const engine = @import("engine");
const assets = @import("assets");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const gpu_3d = @import("gpu_3d");
const camera = @import("camera");
const render_3d = @import("render_3d");
const scene = @import("scene");
const animation = @import("animation");

const DEFAULT_GLB = "examples/visual-animation/assets/UAL1_Standard.glb";

const ClipEntry = std.meta.Child(@FieldType(render_3d.SceneInstance, "clips"));

const DemoAnimState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    anim_svc: *animation.AnimationService,
    rt: graphics.RenderTargetHandle,
    cam_entity: engine.EntityHandle,
    char_root: engine.EntityHandle,
    player_entity: ?engine.EntityHandle,
    clips: []const ClipEntry,
    scene_instance: *render_3d.SceneInstance,
    pos: [3]f32 = .{ 0, 0, 0 },
    yaw: f32 = 0.0,
    cam_yaw: f32 = 0.0,
    cam_dist: f32 = 4.5,
    crouching: bool = false,
    paused: bool = false,
    speed_scale: f32 = 1.0,
    active_clip_idx: usize = 0,
    manual_override: bool = false,
    prev_bracket_l: bool = false,
    prev_bracket_r: bool = false,
    prev_c: bool = false,
    prev_p: bool = false,
    prev_space: bool = false,
};

fn findClipByName(anim_svc: *animation.AnimationService, clips: []const u64, name: []const u8) ?usize {
    for (clips, 0..) |h, i| {
        if (anim_svc.getClip(h)) |clip| {
            if (clip.name) |cname| {
                if (std.ascii.eqlIgnoreCase(cname, name)) return i;
            }
        }
    }
    return null;
}

fn findFirstClip(anim_svc: *animation.AnimationService, clips: []const u64, candidates: []const []const u8) ?usize {
    for (candidates) |cand| {
        if (findClipByName(anim_svc, clips, cand)) |idx| return idx;
    }
    return null;
}

fn playClip(state: *DemoAnimState, idx: usize, repeat: bool) void {
    if (idx >= state.clips.len) return;
    const pe = state.player_entity orelse return;
    const player = state.app.world.get(pe, animation.AnimationPlayer) orelse return;
    if (state.active_clip_idx == idx and !state.manual_override) return;

    const clip_handle = state.clips[idx];
    const mode: animation.PlaybackMode = if (repeat) .looping else .once;
    if (state.app.world.get(pe, animation.AnimationTransitions)) |trans| {
        trans.play(player, clip_handle, mode, 0.18);
    } else {
        player.stopAll();
        player.play(clip_handle, mode);
    }
    state.active_clip_idx = idx;
    const clip_name = if (state.anim_svc.getClip(clip_handle)) |c| (c.name orelse "<unnamed>") else "<unknown>";
    std.debug.print("[visual-animation] playing clip [{d}/{d}]: {s}\n", .{ idx, state.clips.len, clip_name });
}

fn demoUpdateSystem(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(DemoAnimState) orelse return;
    const dt: f32 = @floatCast(ctx.dt);

    if (state.input.isKeyDown(41)) { // Esc
        state.app.quit();
        return;
    }

    // Camera orbit (Q / E)
    if (state.input.isKeyDown(20)) state.cam_yaw -= 1.8 * dt;
    if (state.input.isKeyDown(8)) state.cam_yaw += 1.8 * dt;

    // Reset position (R)
    if (state.input.isKeyDown(21)) {
        state.pos = .{ 0, 0, 0 };
        state.yaw = 0.0;
        state.manual_override = false;
    }

    // Toggle crouch (C)
    const c_down = state.input.isKeyDown(6);
    if (c_down and !state.prev_c) {
        state.crouching = !state.crouching;
        state.manual_override = false;
    }
    state.prev_c = c_down;

    // Toggle pause (P)
    const p_down = state.input.isKeyDown(19);
    if (p_down and !state.prev_p) {
        state.paused = !state.paused;
        if (state.player_entity) |pe| {
            if (state.app.world.get(pe, animation.AnimationPlayer)) |player| {
                for (&player.active) |*a| {
                    a.paused = state.paused;
                }
            }
        }
        std.debug.print("[visual-animation] paused={}\n", .{state.paused});
    }
    state.prev_p = p_down;

    // Cycle clips with [ and ]
    const bl_down = state.input.isKeyDown(47);
    const br_down = state.input.isKeyDown(48);
    if (bl_down and !state.prev_bracket_l and state.clips.len > 0) {
        state.manual_override = true;
        const next_idx = if (state.active_clip_idx == 0) state.clips.len - 1 else state.active_clip_idx - 1;
        playClip(state, next_idx, true);
    }
    if (br_down and !state.prev_bracket_r and state.clips.len > 0) {
        state.manual_override = true;
        const next_idx = (state.active_clip_idx + 1) % state.clips.len;
        playClip(state, next_idx, true);
    }
    state.prev_bracket_l = bl_down;
    state.prev_bracket_r = br_down;

    // Space: dance / action
    const space_down = state.input.isKeyDown(44);
    if (space_down and !state.prev_space and state.clips.len > 0) {
        if (findFirstClip(state.anim_svc, state.clips, &.{ "Dance_Loop", "Jump_Start", "Attack_01" })) |idx| {
            state.manual_override = true;
            playClip(state, idx, true);
        }
    }
    state.prev_space = space_down;

    // Movement input (WASD + Arrows)
    var move_x: f32 = 0.0;
    var move_z: f32 = 0.0;
    if (state.input.isKeyDown(26) or state.input.isKeyDown(82)) move_z -= 1.0; // W / Up
    if (state.input.isKeyDown(22) or state.input.isKeyDown(81)) move_z += 1.0; // S / Down
    if (state.input.isKeyDown(4) or state.input.isKeyDown(80)) move_x -= 1.0; // A / Left
    if (state.input.isKeyDown(7) or state.input.isKeyDown(79)) move_x += 1.0; // D / Right

    const moving = (move_x != 0.0 or move_z != 0.0);
    const sprinting = state.input.isKeyDown(225) or state.input.isKeyDown(229); // LShift / RShift

    if (moving) {
        state.manual_override = false;
        const len = @sqrt(move_x * move_x + move_z * move_z);
        const nx = move_x / len;
        const nz = move_z / len;

        // Rotate movement by camera yaw
        const sin_y = @sin(state.cam_yaw);
        const cos_y = @cos(state.cam_yaw);
        const world_dx = nx * cos_y + nz * sin_y;
        const world_dz = -nx * sin_y + nz * cos_y;

        const speed: f32 = if (state.crouching) 1.6 else if (sprinting) 5.0 else 2.6;
        state.pos[0] += world_dx * speed * dt;
        state.pos[2] += world_dz * speed * dt;
        state.yaw = std.math.atan2(world_dx, world_dz);
    }

    // Locomotion clip selection when not manually overridden
    if (!state.manual_override and state.clips.len > 0) {
        const desired_idx: ?usize = if (moving)
            (if (state.crouching)
                findFirstClip(state.anim_svc, state.clips, &.{ "Crouch_Fwd_Loop", "Walk_Loop", "Idle_Loop" })
            else if (sprinting)
                findFirstClip(state.anim_svc, state.clips, &.{ "Sprint_Loop", "Run_Loop", "Jog_Fwd_Loop", "Walk_Loop" })
            else
                findFirstClip(state.anim_svc, state.clips, &.{ "Walk_Loop", "Jog_Fwd_Loop", "Run_Loop" }))
        else if (state.crouching)
            findFirstClip(state.anim_svc, state.clips, &.{ "Crouch_Idle_Loop", "Idle_Loop" })
        else
            findFirstClip(state.anim_svc, state.clips, &.{ "Idle_Loop", "Idle" });

        if (desired_idx) |idx| {
            playClip(state, idx, true);
        }
    }

    // Apply character root transform
    if (ctx.world.get(state.char_root, scene.incremental.LocalTransform3D)) |tr| {
        tr.translation = state.pos;
        const half_yaw = state.yaw * 0.5;
        tr.rotation = .{ 0, @sin(half_yaw), 0, @cos(half_yaw) };
    }

    // Update third-person camera
    if (ctx.world.get(state.cam_entity, camera.CameraPose)) |pose| {
        const target = [3]f32{ state.pos[0], state.pos[1] + 1.1, state.pos[2] };
        const cam_x = target[0] + @sin(state.cam_yaw) * state.cam_dist;
        const cam_z = target[2] + @cos(state.cam_yaw) * state.cam_dist;
        pose.* = camera.CameraPose.lookAt(.{ cam_x, target[1] + 1.2, cam_z }, target, .{ 0.0, 1.0, 0.0 });
    }
}

fn demoRenderSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoAnimState) orelse return;
    const r3d = ctx.resources.get(render_3d.Render3DService) orelse return;

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    if (ctx.resources.get(camera.CameraService)) |cam_svc| {
        cam_svc.setPrimaryTargetSize(px_w, px_h);
    }
    r3d.setViewportSize(@floatFromInt(px_w), @floatFromInt(px_h));

    const clip_name = if (st.active_clip_idx < st.clips.len)
        (if (st.anim_svc.getClip(st.clips[st.active_clip_idx])) |c| (c.name orelse "unnamed") else "unknown")
    else
        "none";
    var hud_buf: [256]u8 = undefined;
    const hud_text = std.fmt.bufPrint(&hud_buf, "Clip [{d}/{d}]: {s} | WASD Move | Shift Sprint | C Crouch | Space Dance | [/] Cycle | P Pause", .{
        st.active_clip_idx,
        st.clips.len,
        clip_name,
    }) catch "visual-animation";

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.08, .g = 0.10, .b = 0.15, .a = 1.0 } },
        .{ .text = .{
            .x = 20.0,
            .y = 20.0,
            .content = hud_text,
            .color = .{ .r = 0.92, .g = 0.95, .b = 1.0, .a = 1.0 },
        } },
    });
    _ = try st.gfx.present(st.rt);
}

fn demoShutdownSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoAnimState) orelse return;
    st.scene_instance.deinit(&st.app.world, null);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const glb_path: []const u8 = DEFAULT_GLB;

    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop });
    try app.modules.register(animation.module());

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "zengy - Visual Animation & Character Controller",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{
        .name = "demo.animation_controller",
        .stage = .update,
        .run = demoUpdateSystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.animation_render",
        .stage = .render_extract,
        .after = &.{"render3d.extract"},
        .run = demoRenderSystem,
    });
    try app.scheduler.addSystem(.{
        .name = "demo.animation_shutdown",
        .stage = .shutdown,
        .run = demoShutdownSystem,
    });

    try app.initialize();

    const i_entry = try app.services.getService("engine.input", 1);
    const input_svc: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx_svc: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));
    const a_entry = try app.services.getService("engine.assets", 1);
    const asset_svc: *assets.AssetService = @ptrCast(@alignCast(@constCast(a_entry.api_ptr)));
    const anim_entry = try app.services.getService("engine.animation", 1);
    const anim_svc: *animation.AnimationService = @ptrCast(@alignCast(@constCast(anim_entry.api_ptr)));

    const r3d_svc = app.resources.get(render_3d.Render3DService) orelse return error.MissingRender3DService;
    var bridge = render_3d.GltfRuntimeBridge.init(allocator);
    defer bridge.deinit();
    if (app.resources.get(gpu_3d.GltfGpuAdapter)) |gpu_adapter| {
        try bridge.setGpuHooks(gpu_adapter.hooks());
    } else {
        return error.MissingGltfGpuAdapter;
    }
    r3d_svc.setGltfBridge(&bridge);

    // Sun light
    const sun = try app.world.spawn();
    try app.world.set(sun, render_3d.Transform3D, .{});
    try app.world.set(sun, render_3d.pbr.DirectionalLight, .{
        .direction = .{ -0.4, -0.8, -0.4 },
        .color = .{ 1.0, 0.96, 0.9 },
    });

    // Camera
    const cam_entity = try app.world.spawn();
    try app.world.set(cam_entity, camera.Camera, .{});
    try app.world.set(cam_entity, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 2.2, 4.5 }, .{ 0, 1.1, 0 }, .{ 0, 1, 0 }));
    try app.world.set(cam_entity, camera.PerspectiveProjection, .{});

    // Load GLB
    const glb_bytes = std.Io.Dir.cwd().readFileAlloc(init.io, glb_path, allocator, .limited(64 * 1024 * 1024)) catch |err| {
        std.debug.print("[visual-animation] could not read '{s}': {s}\n", .{ glb_path, @errorName(err) });
        return err;
    };
    defer allocator.free(glb_bytes);

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();
    try asset_svc.registerSource(mem_src.descriptor("visual-animation.memory", "memory", 1000, 0));
    try mem_src.put("models/character.glb", glb_bytes);

    const scene_handle = try asset_svc.load(render_3d.gltf.GltfScene, "memory://models/character.glb");
    var scene_instance = try render_3d.spawnGltfScene(allocator, &app.world, asset_svc, &bridge, scene_handle.raw, .{
        .animations = true,
        .animation_service = anim_svc,
    });

    std.debug.print("[visual-animation] loaded '{s}' with {d} animation clips\n", .{ glb_path, scene_instance.clips.len });

    if (scene_instance.player_entity) |pe| {
        try app.world.set(pe, animation.AnimationTransitions, .{});
    }

    const px = window_sdl3.pixelSize(&app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    const rt = try gfx_svc.createSurface(1, px_w, px_h);

    const state = DemoAnimState{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx_svc,
        .input = input_svc,
        .anim_svc = anim_svc,
        .rt = rt,
        .cam_entity = cam_entity,
        .char_root = scene_instance.root_entity.?,
        .player_entity = scene_instance.player_entity,
        .clips = scene_instance.clips,
        .scene_instance = &scene_instance,
    };
    try app.resources.insert(DemoAnimState, state);
    if (app.resources.get(DemoAnimState)) |st| {
        if (findFirstClip(st.anim_svc, st.clips, &.{ "Idle_Loop", "Idle" })) |idx| {
            playClip(st, idx, true);
        } else if (st.clips.len > 0) {
            playClip(st, 0, true);
        }
    }

    try window_sdl3.runVisualLoop(&app);

    bridge.gpu_hooks = null;
    bridge.gpu_mesh_handles.clearRetainingCapacity();
    bridge.gpu_texture_handles.clearRetainingCapacity();
}
