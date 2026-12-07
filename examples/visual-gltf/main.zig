//! Visual glTF 2.0 / GLB Runtime Bridge Demo (`examples/visual-gltf/main.zig`).
//!
//! Loads a `.glb` from `--glb <path>` (or defaults to
//! `examples/visual-gltf/assets/model.glb` when present) via `MemoryAssetSource`,
//! or falls back to a built-in procedural GLB (`"memory://models/demo_character.glb"`),
//! uploads meshes/materials through `GltfRuntimeBridge`, spawns the scene with
//! `render_3d.spawnGltfScene`, and orbits `Camera3D` around the model.
//!
//! Run with: `zig build run-visual-gltf -Dzengy-profile=desktop`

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

fn trimCliValue(v: []const u8) []const u8 {
    return std.mem.trim(u8, v, " \t\r\n\"");
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

const DemoGltfState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    rt: graphics.RenderTargetHandle,
    bridge: *render_3d.GltfRuntimeBridge,
    cam_entity: engine.EntityHandle,
    elapsed: f32 = 0.0,
    orbit_radius: f32 = 4.0,
    hud_label: []const u8,
};

fn buildProceduralGlb(allocator: std.mem.Allocator) ![]u8 {
    // 8 vertices of a unit cube, 12 triangles (36 u16 indices).
    const positions = [_][3]f32{
        .{ -0.5, -0.5, 0.5 },  .{ 0.5, -0.5, 0.5 },  .{ 0.5, 0.5, 0.5 },  .{ -0.5, 0.5, 0.5 },
        .{ -0.5, -0.5, -0.5 }, .{ 0.5, -0.5, -0.5 }, .{ 0.5, 0.5, -0.5 }, .{ -0.5, 0.5, -0.5 },
    };
    const indices = [_]u16{
        0, 1, 2, 2, 3, 0, // front
        1, 5, 6, 6, 2, 1, // right
        5, 4, 7, 7, 6, 5, // back
        4, 0, 3, 3, 7, 4, // left
        3, 2, 6, 6, 7, 3, // top
        4, 5, 1, 1, 0, 4, // bottom
    };

    const pos_bytes = std.mem.sliceAsBytes(&positions);
    const idx_bytes = std.mem.sliceAsBytes(&indices);
    const raw_bin_len = pos_bytes.len + idx_bytes.len;
    const bin_pad = (4 - (raw_bin_len % 4)) % 4;
    const bin_len = raw_bin_len + bin_pad;

    const json_str = try std.fmt.allocPrint(
        allocator,
        \\{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"DemoCube"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}],"buffers":[{{"byteLength":{d}}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{d}}},{{"buffer":0,"byteOffset":{d},"byteLength":{d}}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":8,"type":"VEC3","min":[-0.5,-0.5,-0.5],"max":[0.5,0.5,0.5]}},{{"bufferView":1,"componentType":5123,"count":36,"type":"SCALAR"}}]}}
    ,
        .{ raw_bin_len, pos_bytes.len, pos_bytes.len, idx_bytes.len },
    );
    defer allocator.free(json_str);

    const json_pad = (4 - (json_str.len % 4)) % 4;
    const json_chunk_len = json_str.len + json_pad;
    const total_len: u32 = @intCast(12 + 8 + json_chunk_len + 8 + bin_len);

    var out = try allocator.alloc(u8, total_len);
    var off: usize = 0;

    // GLB header: magic ("glTF"), version (2), length.
    std.mem.writeInt(u32, out[off..][0..4], 0x46546C67, .little);
    off += 4;
    std.mem.writeInt(u32, out[off..][0..4], 2, .little);
    off += 4;
    std.mem.writeInt(u32, out[off..][0..4], total_len, .little);
    off += 4;

    // JSON chunk.
    std.mem.writeInt(u32, out[off..][0..4], @intCast(json_chunk_len), .little);
    off += 4;
    std.mem.writeInt(u32, out[off..][0..4], 0x4E4F534A, .little);
    off += 4;
    @memcpy(out[off..][0..json_str.len], json_str);
    off += json_str.len;
    @memset(out[off..][0..json_pad], ' ');
    off += json_pad;

    // BIN chunk.
    std.mem.writeInt(u32, out[off..][0..4], @intCast(bin_len), .little);
    off += 4;
    std.mem.writeInt(u32, out[off..][0..4], 0x004E4942, .little);
    off += 4;
    @memcpy(out[off..][0..pos_bytes.len], pos_bytes);
    off += pos_bytes.len;
    @memcpy(out[off..][0..idx_bytes.len], idx_bytes);
    off += idx_bytes.len;
    @memset(out[off..][0..bin_pad], 0);

    return out;
}

fn updateGltfSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoGltfState) orelse return;
    st.elapsed += ctx.dt;

    if (st.input.isKeyDown(26) or st.input.isKeyDown(82)) st.orbit_radius = @max(1.5, st.orbit_radius - 3.0 * ctx.dt);
    if (st.input.isKeyDown(22) or st.input.isKeyDown(81)) st.orbit_radius = @min(20.0, st.orbit_radius + 3.0 * ctx.dt);

    if (ctx.world.get(st.cam_entity, camera.CameraPose)) |pose| {
        const angle = st.elapsed * 0.6;
        const eye = [3]f32{
            @sin(angle) * st.orbit_radius,
            st.orbit_radius * 0.45,
            @cos(angle) * st.orbit_radius,
        };
        pose.* = camera.CameraPose.lookAt(eye, .{ 0.0, 0.6, 0.0 }, .{ 0.0, 1.0, 0.0 });
    }
}

fn renderGltfSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(DemoGltfState) orelse return;
    const r3d = ctx.resources.get(render_3d.Render3DService) orelse return;

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    if (ctx.resources.get(camera.CameraService)) |cam_svc| {
        cam_svc.setPrimaryTargetSize(px_w, px_h);
    }
    r3d.setViewportSize(@floatFromInt(px_w), @floatFromInt(px_h));

    var hud_buf: [256]u8 = undefined;
    const hud_text = std.fmt.bufPrint(&hud_buf, "{s} | draws={d}", .{ st.hud_label, r3d.drawCount() }) catch st.hud_label;

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, &.{
        .{ .clear = .{ .r = 0.06, .g = 0.08, .b = 0.12, .a = 1.0 } },
        .{ .text = .{
            .x = 20.0,
            .y = 20.0,
            .content = hud_text,
            .color = .{ .r = 0.92, .g = 0.95, .b = 1.0, .a = 1.0 },
        } },
    });

    _ = try st.gfx.present(st.rt);
}

pub fn main(init: std.process.Init) !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer {
        if (gpa.deinit() == .leak) std.debug.print("[visual-gltf] WARNING: memory leak detected\n", .{});
    }
    const allocator = gpa.allocator();

    var glb_path_buf: ?[]u8 = null;
    defer if (glb_path_buf) |buf| allocator.free(buf);
    var glb_path: ?[]const u8 = null;
    {
        var args_it = try init.minimal.args.iterateAllocator(allocator);
        defer args_it.deinit();
        _ = args_it.next();
        while (args_it.next()) |arg| {
            const arg_clean = trimCliValue(arg);
            if (std.mem.eql(u8, arg, "--")) continue;
            if (std.mem.eql(u8, arg_clean, "--glb")) {
                if (args_it.next()) |val| {
                    const clean = trimCliValue(val);
                    if (glb_path_buf) |old| allocator.free(old);
                    glb_path_buf = try allocator.dupe(u8, clean);
                    glb_path = glb_path_buf.?;
                }
                continue;
            }
            if (std.mem.startsWith(u8, arg_clean, "--glb=")) {
                const clean = trimCliValue(arg_clean[6..]);
                if (glb_path_buf) |old| allocator.free(old);
                glb_path_buf = try allocator.dupe(u8, clean);
                glb_path = glb_path_buf.?;
                continue;
            }
            if (glb_path == null and endsWithIgnoreCase(arg_clean, ".glb")) {
                glb_path_buf = try allocator.dupe(u8, arg_clean);
                glb_path = glb_path_buf.?;
            }
        }
    }

    var glb_source: []const u8 = "procedural";
    if (glb_path == null) {
        const bundled_default = "examples/visual-gltf/assets/model.glb";
        if (std.Io.Dir.cwd().openFile(init.io, bundled_default, .{})) |file| {
            file.close(init.io);
            glb_path_buf = try allocator.dupe(u8, bundled_default);
            glb_path = glb_path_buf.?;
            glb_source = "bundled-default";
        } else |_| {}
    } else {
        glb_source = "cli";
    }

    if (glb_path) |p| {
        std.debug.print("[visual-gltf] selected GLB path ({s}): {s}\n", .{ glb_source, p });
    } else {
        std.debug.print("[visual-gltf] selected GLB path: <procedural-fallback>\n", .{});
    }

    var app = engine.App.init(allocator, .{});
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{ .profile = .desktop });

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = "Zengy — Visual glTF 2.0 / GLB Demo",
        .width = 1280,
        .height = 720,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{ .name = "visual_gltf.update", .stage = .update, .run = updateGltfSystem });
    try app.scheduler.addSystem(.{
        .name = "visual_gltf.render",
        .stage = .render_extract,
        .after = &.{"render3d.extract"},
        .run = renderGltfSystem,
    });

    try app.initialize();

    const i_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));
    const a_entry = try app.services.getService("engine.assets", 1);
    const asset_svc: *assets.AssetService = @ptrCast(@alignCast(@constCast(a_entry.api_ptr)));

    const mat_reg = app.resources.get(render_3d.pbr.MaterialRegistry) orelse return error.MissingMaterialRegistry;
    const bridge = app.resources.get(render_3d.GltfRuntimeBridge) orelse return error.MissingGltfRuntimeBridge;

    if (app.resources.get(gpu_3d.GltfGpuAdapter)) |gpu_adapter| {
        try bridge.setGpuHooks(gpu_adapter.hooks());
    } else {
        return error.MissingGltfGpuAdapter;
    }

    if (app.resources.get(render_3d.Render3DService)) |r3d_svc| {
        r3d_svc.setGltfBridge(bridge);
    }

    var mem_src = assets.MemoryAssetSource.init(allocator);
    defer mem_src.deinit();
    try asset_svc.registerSource(mem_src.descriptor("visual-gltf.memory", "memory", 1000, 0));

    var procedural_glb: ?[]u8 = null;
    defer if (procedural_glb) |buf| allocator.free(buf);

    const uri: []const u8 = if (glb_path) |p| blk: {
        std.debug.print("[visual-gltf] loading external GLB: {s}\n", .{p});
        const glb_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, p, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(glb_bytes);
        try mem_src.put("models/custom.glb", glb_bytes);
        break :blk "memory://models/custom.glb";
    } else blk: {
        std.debug.print("[visual-gltf] loading procedural fallback GLB\n", .{});
        procedural_glb = try buildProceduralGlb(allocator);
        try mem_src.put("models/demo_character.glb", procedural_glb.?);
        break :blk "memory://models/demo_character.glb";
    };

    std.debug.print("[visual-gltf] scene uri: {s}\n", .{uri});

    const scene_handle = try asset_svc.load(render_3d.gltf.GltfScene, uri);
    try bridge.uploadScene(asset_svc, mat_reg, scene_handle.raw);
    var scene_instance = try render_3d.spawnGltfScene(allocator, &app.world, asset_svc, bridge, scene_handle.raw, .{});
    defer {
        const live_svc: ?*assets.AssetService = if (app.services.getService("engine.assets", 1)) |entry|
            @ptrCast(@alignCast(@constCast(entry.api_ptr)))
        else |_|
            null;
        scene_instance.deinit(&app.world, live_svc);
    }

    const cam_entity = try app.world.spawn();
    try app.world.set(cam_entity, camera.Camera, .{ .order = 0 });
    try app.world.set(cam_entity, camera.Projection, .{ .perspective = .{ .fov_rad = 55.0 * std.math.pi / 180.0, .far = 200.0 } });
    try app.world.set(cam_entity, camera.CameraPose, camera.CameraPose.lookAt(.{ 0.0, 1.8, 4.0 }, .{ 0.0, 0.6, 0.0 }, .{ 0.0, 1.0, 0.0 }));

    const hud_label = if (glb_path != null)
        "Zengy Visual glTF: Custom GLB (W/S zoom)"
    else
        "Zengy Visual glTF: Procedural GLB (W/S zoom, add assets/model.glb or pass --glb)";

    const px = window_sdl3.pixelSize(&app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    const rt = try gfx.createSurface(1, px_w, px_h);

    try app.resources.insert(DemoGltfState, .{
        .allocator = allocator,
        .app = &app,
        .gfx = gfx,
        .input = input,
        .rt = rt,
        .bridge = bridge,
        .cam_entity = cam_entity,
        .hud_label = hud_label,
    });

    try window_sdl3.runVisualLoop(&app);

    // `runVisualLoop` shuts the app down before returning, so renderer-owned GPU
    // resources may already be gone here. Clear bridge GPU teardown hooks/state
    // to avoid double-destroying stale mesh/texture handles during `bridge.deinit()`.
    bridge.gpu_hooks = null;
    bridge.gpu_mesh_handles.clearRetainingCapacity();
    bridge.gpu_texture_handles.clearRetainingCapacity();
}
