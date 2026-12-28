//! GPU renderer for unlit 3D meshes and gizmos (`official.render.3d.gpu`).
//!
//! Draws meshes queued by the application and the lines/triangles produced by `official.gizmos`, using only the
//! neutral `graphics.gpu` contract. Register `module()` after the graphics provider (and after
//! `official.gizmos` if gizmos are used).

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const gizmos = @import("gizmos");
const render_3d = @import("render_3d");
const dev_tools = @import("dev_tools");
const prism = @import("prism");

pub const renderer = @import("renderer.zig");
pub const image_decode = graphics.image_decode;
pub const hdr_decode = @import("hdr_decode.zig");
pub const image_encode = graphics.image_encode;
pub const pbr_gpu = @import("pbr/gpu.zig");
pub const pbr_renderer = @import("pbr/renderer.zig");
/// Compute clustered light assignment. A mismatch with the CPU grid keeps the CPU path.
pub const cluster_compute = @import("pbr/cluster_compute.zig");
pub const PbrRenderer = pbr_renderer.PbrRenderer;
pub const Renderer3D = renderer.Renderer3D;
pub const MeshHandle = renderer.MeshHandle;

pub const MODULE_OWNER_ID: u64 = 2015;
pub const PROVIDER_ID = "official.render.3d.gpu";

fn graphicsService(app: *engine.App) !*graphics.GraphicsDeviceService {
    return graphics.getDeviceService(app) orelse error.MissingGraphicsDevice;
}

fn submitGizmos(
    ctx: *anyopaque,
    params: gizmos.GizmoSubmitParams,
    depth_lines: []const gizmos.GizmoVertex,
    xray_lines: []const gizmos.GizmoVertex,
    solid_tris: []const gizmos.GizmoVertex,
) anyerror!void {
    const r3d: *Renderer3D = @ptrCast(@alignCast(ctx));
    try r3d.stageGizmos(params, depth_lines, xray_lines, solid_tris);
}

/// Concrete `GpuResourceHooks` adapter wiring `GltfRuntimeBridge` to `Renderer3D` and `TextureStore`.
pub const GltfGpuAdapter = struct {
    r3d: *Renderer3D,
    graphics_svc: *graphics.GraphicsDeviceService,

    /// Returns a `GpuResourceHooks` vtable backed by this adapter.
    pub fn hooks(self: *GltfGpuAdapter) render_3d.GpuResourceHooks {
        return .{
            .context = self,
            .upload_mesh = uploadMesh,
            .upload_skinned_mesh = uploadSkinnedMesh,
            .destroy_mesh = destroyMesh,
            .upload_texture = uploadTexture,
            .destroy_texture = destroyTexture,
            .upload_morph_mesh = uploadMorphMesh,
        };
    }

    fn uploadMesh(ctx: *anyopaque, mesh: *const render_3d.gltf.MeshData) anyerror!u64 {
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return error.MissingGraphicsDevice;
        const vertex_bytes = std.mem.sliceAsBytes(mesh.vertices);
        const handle = try self.r3d.createMesh(device, vertex_bytes, mesh.indices);
        if (mesh.uv1) |uv| try self.r3d.setMeshUv1(device, handle, std.mem.sliceAsBytes(uv));
        return @as(u64, @bitCast(handle));
    }

    const SkinVertex = extern struct {
        joints: [4]u32,
        weights: [4]f32,
    };

    fn uploadSkinnedMesh(
        ctx: *anyopaque,
        mesh: *const render_3d.gltf.MeshData,
        joint_indices: []const [4]u16,
        joint_weights: []const [4]f32,
    ) anyerror!u64 {
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return error.MissingGraphicsDevice;
        const vertex_bytes = std.mem.sliceAsBytes(mesh.vertices);
        const count = @min(mesh.vertices.len, @min(joint_indices.len, joint_weights.len));
        const skin_verts = try self.graphics_svc.textures.allocator.alloc(SkinVertex, count);
        defer self.graphics_svc.textures.allocator.free(skin_verts);
        for (0..count) |i| {
            const ji = joint_indices[i];
            skin_verts[i] = .{
                .joints = .{ ji[0], ji[1], ji[2], ji[3] },
                .weights = joint_weights[i],
            };
        }
        const handle = try self.r3d.createSkinnedMesh(device, vertex_bytes, std.mem.sliceAsBytes(skin_verts), mesh.indices);
        if (mesh.uv1) |uv| try self.r3d.setMeshUv1(device, handle, std.mem.sliceAsBytes(uv));
        return @as(u64, @bitCast(handle));
    }

    /// Uploads a primitive with morph targets. A primitive without a skin gets all-zero skin weights, which the
    /// skinning shaders treat as the identity, so it can share the skinned morph pipelines.
    fn uploadMorphMesh(
        ctx: *anyopaque,
        geometry: *const render_3d.gltf.MeshData,
        asset: *const render_3d.GltfMeshAsset,
    ) anyerror!u64 {
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return error.MissingGraphicsDevice;
        const targets = &(asset.morph_targets orelse return error.MissingMorphTargets);
        const vertex_count = geometry.vertices.len;
        if (targets.vertex_count != vertex_count) return error.InvalidMorphData;
        const allocator = self.graphics_svc.textures.allocator;

        const skin_verts = try allocator.alloc(SkinVertex, vertex_count);
        defer allocator.free(skin_verts);
        @memset(skin_verts, .{ .joints = .{ 0, 0, 0, 0 }, .weights = .{ 0, 0, 0, 0 } });
        if (asset.joint_indices) |ji| if (asset.joint_weights) |jw| {
            for (0..@min(vertex_count, @min(ji.len, jw.len))) |i| {
                skin_verts[i] = .{ .joints = .{ ji[i][0], ji[i][1], ji[i][2], ji[i][3] }, .weights = jw[i] };
            }
        };

        const packed_targets = try allocator.alloc([4]f32, targets.gpuDisplacementLen());
        defer allocator.free(packed_targets);
        targets.packGpuDisplacements(packed_targets);

        const handle = try self.r3d.createMorphMesh(
            device,
            std.mem.sliceAsBytes(geometry.vertices),
            std.mem.sliceAsBytes(skin_verts),
            geometry.indices,
            std.mem.sliceAsBytes(packed_targets),
            @intCast(targets.target_count),
            targets.maxDisplacementSum(),
        );
        if (geometry.uv1) |uv| try self.r3d.setMeshUv1(device, handle, std.mem.sliceAsBytes(uv));
        return @as(u64, @bitCast(handle));
    }

    fn destroyMesh(ctx: *anyopaque, mesh_id: u64) void {
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return;
        self.r3d.destroyMesh(device, @bitCast(mesh_id));
    }

    fn uploadTexture(
        ctx: *anyopaque,
        texture: *const render_3d.gltf.GltfTexture,
        image: ?*const render_3d.gltf.GltfImage,
        color_space: render_3d.ColorSpace,
    ) anyerror!u64 {
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return error.MissingGraphicsDevice;
        const is_srgb = color_space == .srgb;

        const img = image orelse {
            std.log.warn(
                "Missing glTF image for texture (name={s}, mime=<none>, uri=<none>, color_space={s}): {s}",
                .{ texture.name orelse "<unnamed>", @tagName(color_space), @errorName(error.MissingImage) },
            );
            return 0;
        };
        const bytes = img.data orelse {
            std.log.warn(
                "Missing glTF image byte payload (name={s}, mime={s}, uri={s}, color_space={s}): {s}",
                .{
                    img.name orelse "<unnamed>",
                    img.mime_type orelse "<unknown>",
                    img.uri orelse "<embedded>",
                    @tagName(color_space),
                    @errorName(error.MissingImageData),
                },
            );
            return 0;
        };

        if (graphics.texture_data.isContainer(bytes)) {
            return self.graphics_svc.textures.createFromContainer(device, bytes, is_srgb) catch |err| {
                std.log.warn("Failed to load compressed glTF image (name={s}, uri={s}): {s}", .{ img.name orelse "<unnamed>", img.uri orelse "<embedded>", @errorName(err) });
                return 0;
            };
        }
        const decoded = hdr_decode.decodeImageForUpload(self.graphics_svc.textures.allocator, bytes) catch |err| {
            std.log.warn(
                "Failed to decode glTF image (name={s}, mime={s}, uri={s}, color_space={s}): {s}",
                .{
                    img.name orelse "<unnamed>",
                    img.mime_type orelse "<unknown>",
                    img.uri orelse "<embedded>",
                    @tagName(color_space),
                    @errorName(err),
                },
            );
            // Returning 0 leaves the slot unset so resolveMaterialTextures keeps 0 and
            // PbrRenderer.litPass selects the role-appropriate fallback (flat_normal vs white).
            return 0;
        };
        defer decoded.deinit(self.graphics_svc.textures.allocator);
        return try self.graphics_svc.textures.createRgba8(
            device,
            decoded.width,
            decoded.height,
            decoded.pixels,
            is_srgb,
        );
    }

    fn destroyTexture(ctx: *anyopaque, tex_id: u64) void {
        if (tex_id == 0) return;
        const self: *GltfGpuAdapter = @ptrCast(@alignCast(ctx));
        const device = self.graphics_svc.gpu_device orelse return;
        self.r3d.forgetTexture(device, tex_id);
        self.graphics_svc.textures.destroy(device, tex_id);
    }
};

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const service = try graphicsService(app);
    try app.resources.insert(Renderer3D, Renderer3D.init(app.allocator));
    errdefer _ = app.resources.remove(Renderer3D);
    const r3d = app.resources.get(Renderer3D).?;
    try service.registerRenderer(r3d.worldRenderer());
    errdefer _ = service.unregisterRenderer("official.render.3d.gpu.world");
    try service.registerRenderer(r3d.gizmoRenderer());

    try app.resources.insert(PbrRenderer, try PbrRenderer.init(app.allocator, r3d));
    errdefer _ = app.resources.remove(PbrRenderer);
    const pbr = app.resources.get(PbrRenderer).?;
    try service.registerRenderer(pbr.frameRenderer());

    try app.resources.insert(GltfGpuAdapter, .{ .r3d = r3d, .graphics_svc = service });
    errdefer _ = app.resources.remove(GltfGpuAdapter);
}

/// Forwards GPU timings to the consumers the app has: pass totals to `FrameProfilerService`, single passes to
/// `engine.Profiler`.
const TimingBridge = struct {
    totals: ?*dev_tools.FrameProfilerService,
    spans: ?*engine.Profiler,

    fn from(ctx: *anyopaque) *TimingBridge {
        return @ptrCast(@alignCast(ctx));
    }

    fn sink(self: *TimingBridge) pbr_renderer.TimingSink {
        return .{ .ctx = self, .begin_frame = begin, .record = record, .end_frame = end, .submission = submission, .pass = pass };
    }

    fn begin(ctx: *anyopaque) void {
        if (from(ctx).totals) |prof| prof.beginFrame(0);
    }

    fn record(ctx: *anyopaque, name: []const u8, category: pbr_renderer.TimingCategory, duration_ns: u64) void {
        const prof = from(ctx).totals orelse return;
        // The categories share their names with the profiler's, so the mapping cannot drift silently.
        const mapped = std.meta.stringToEnum(dev_tools.PassCategory, @tagName(category)) orelse .other;
        prof.recordPass(name, mapped, duration_ns);
    }

    fn end(ctx: *anyopaque, frame_ns: u64) void {
        if (from(ctx).totals) |prof| prof.endFrame(frame_ns);
    }

    fn submission(ctx: *anyopaque, stats: pbr_renderer.SubmissionStats) void {
        const prof = from(ctx).totals orelse return;
        prof.submission = .{
            .visible_objects = stats.visible_objects,
            .recorded_draw_calls = stats.recorded_draw_calls,
            .submitted_triangles = stats.submitted_triangles,
            .instanced_batches = stats.instanced_batches,
            .instanced_objects = stats.instanced_objects,
            .instance_buffer_bytes = stats.instance_buffer_bytes,
            .instance_bytes_transmitted = stats.instance_bytes_transmitted,
            .culling_execution_mode = stats.culling_execution_mode,
            .culling_fallback_reason = stats.culling_fallback_reason,
            .camera_key = stats.camera_key,
        };
        prof.recordCameraSubmission(stats.camera_key, prof.submission);
    }

    fn pass(ctx: *anyopaque, label: []const u8, category: pbr_renderer.TimingCategory, offset_ns: u64, duration_ns: u64) void {
        if (from(ctx).spans) |profiler| profiler.recordGpuSpan(label, @tagName(category), offset_ns, duration_ns);
    }
};

fn prismBeginFrame(ctx: ?*anyopaque, epoch: u64) !void {
    const pbr: *PbrRenderer = @ptrCast(@alignCast(ctx.?));
    try pbr.beginPrismGraph(epoch);
}
fn prismExecutePass(ctx: ?*anyopaque, view_id: prism.RenderViewId, pass: prism.PassDesc) !void {
    const pbr: *PbrRenderer = @ptrCast(@alignCast(ctx.?));
    try pbr.executePrismGraphPass(view_id, pass);
}
fn prismEndFrame(ctx: ?*anyopaque, epoch: u64) !void {
    const pbr: *PbrRenderer = @ptrCast(@alignCast(ctx.?));
    try pbr.endPrismGraph(epoch);
}

/// Hooks optional producers once every module is built.
fn startModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const r3d = app.resources.get(Renderer3D) orelse return;
    if (app.resources.get(gizmos.GizmoService)) |giz| {
        giz.setBackend(.{ .ctx = r3d, .submitGizmos = submitGizmos });
    }
    // The frontend extracts lights, materials and cameras; this renderer is its PBR backend.
    if (app.resources.get(render_3d.Render3DService)) |frontend| {
        if (app.resources.get(PbrRenderer)) |pbr| {
            frontend.setPbrBackend(pbr.vtable());
            if (@hasField(render_3d.Render3DService, "shader_buffers")) {
                pbr.setShaderBufferRegistry(&frontend.shader_buffers);
            }
        }
    }
    if (app.resources.get(PbrRenderer)) |pbr| {
        pbr.setMaterialRegistry(app.resources.get(render_3d.pbr.MaterialRegistry));
        const bridge: TimingBridge = .{
            .totals = app.resources.get(dev_tools.FrameProfilerService),
            .spans = app.resources.get(engine.Profiler),
        };
        if (bridge.totals != null or bridge.spans != null) {
            try app.resources.insert(TimingBridge, bridge);
            pbr.setTimingSink(app.resources.get(TimingBridge).?.sink());
        }
    }
    // The PBR renderer consumes Prism's compiled schedule at each live recording group. Capabilities describe what
    // the renderer really does: hybrid lighting runs through GPU GI, compute is always available on wgpu, and TAA
    // runs without hardware ray tracing.
    if (app.resources.get(prism.PrismService)) |psvc| {
        if (app.resources.get(PbrRenderer)) |pbr| {
            pbr.setPrismService(psvc);
            psvc.setBackend(.{
                .id = PROVIDER_ID,
                .capabilities = .{
                    .supports_hybrid_lighting = true,
                    .supports_ray_tracing = false,
                    .supports_taa = true,
                    .supports_compute = true,
                    .max_resolution_scale = 2.0,
                },
                .ctx = pbr,
                .begin_frame = prismBeginFrame,
                .execute_pass = prismExecutePass,
                .end_frame = prismEndFrame,
            });
        }
    }
    if (app.resources.get(render_3d.GltfRuntimeBridge)) |bridge| {
        if (app.resources.get(GltfGpuAdapter)) |adapter| {
            try bridge.setGpuHooks(adapter.hooks());
        }
    }
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(gizmos.GizmoService)) |giz| giz.setBackend(null);
    if (app.resources.get(render_3d.Render3DService)) |frontend| frontend.setPbrBackend(null);
    if (app.resources.get(PbrRenderer)) |pbr| {
        pbr.setTimingSink(null);
        _ = app.resources.remove(TimingBridge);
        pbr.setShaderBufferRegistry(null);
        pbr.setMaterialRegistry(null);
    }
    if (app.resources.get(prism.PrismService)) |psvc| {
        if (app.resources.get(PbrRenderer)) |pbr| pbr.clearPrismService(psvc);
        psvc.setBackend(null);
    }
    if (graphicsService(app)) |service| {
        _ = service.unregisterRenderer("official.render.3d.gpu.pbr");
        _ = service.unregisterRenderer("official.render.3d.gpu.world");
        _ = service.unregisterRenderer("official.render.3d.gpu.gizmos");
    } else |_| {}
    if (app.resources.get(render_3d.GltfRuntimeBridge)) |bridge| {
        bridge.releaseAllGpuResources();
        bridge.setGpuHooks(null) catch {};
    }
    _ = app.resources.remove(GltfGpuAdapter);
    _ = app.resources.remove(PbrRenderer);
    _ = app.resources.remove(Renderer3D);
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = PROVIDER_ID,
            .version = "0.1.0",
            .required_capabilities = &.{"engine.graphics.device/1"},
        },
        .build = buildModule,
        .start = startModule,
        .stop = stopModule,
    };
}

pub fn rendererOf(app: *engine.App) ?*Renderer3D {
    return app.resources.get(Renderer3D);
}

/// Uploads a mesh: 32-byte vertices (position, normal, uv) and u32 indices.
pub fn createMesh3D(app: *engine.App, vertex_bytes: []const u8, indices: []const u32) !MeshHandle {
    const r3d = rendererOf(app) orelse return error.Render3DNotRegistered;
    return r3d.createMesh(try (try graphicsService(app)).gpuDevice(), vertex_bytes, indices);
}

pub fn destroyMesh3D(app: *engine.App, handle: MeshHandle) void {
    const r3d = rendererOf(app) orelse return;
    const service = graphicsService(app) catch return;
    r3d.destroyMesh(service.gpuDevice() catch return, handle);
}

/// Queues a mesh for the next presented frame, drawn with depth testing. `texture == null` uses white.
pub fn queueMeshDraw(app: *engine.App, mesh: MeshHandle, mvp: [16]f32, color: [4]f32, texture: ?graphics.TextureId) !void {
    const r3d = rendererOf(app) orelse return error.Render3DNotRegistered;
    try r3d.queueMesh(.{ .mesh = mesh, .mvp = mvp, .color = color, .texture = texture orelse 0 });
}

test "public API compiles" {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(image_decode);
    std.testing.refAllDecls(hdr_decode);
    std.testing.refAllDecls(image_encode);
    std.testing.refAllDecls(renderer);
    // Force analysis of the PBR GPU graph so type errors surface even before the renderer uses it.
    std.testing.refAllDecls(pbr_gpu);
    _ = &pbr_gpu.Gpu.init;
    _ = &pbr_gpu.Gpu.deinit;
    _ = &pbr_gpu.Gpu.postfxFor;
    std.testing.refAllDecls(PbrRenderer);
    _ = &PbrRenderer.render;
    _ = &PbrRenderer.vtable;
    _ = &PbrRenderer.init;
    _ = &PbrRenderer.deinit;
    std.testing.refAllDecls(@import("pbr/layout.zig"));
    std.testing.refAllDecls(@import("pbr/util.zig"));
}

test "gpu_3d registered before render_3d binds GltfGpuAdapter on start and shuts down cleanly" {
    const MockGraphics = struct {
        fn build(raw_app: *anyopaque) !void {
            const app: *engine.App = @ptrCast(@alignCast(raw_app));
            try app.resources.insert(
                graphics.GraphicsDeviceService,
                graphics.GraphicsDeviceService.init(app.allocator),
            );
        }
        fn stop(raw_app: *anyopaque) void {
            const app: *engine.App = @ptrCast(@alignCast(raw_app));
            _ = app.resources.remove(graphics.GraphicsDeviceService);
        }
        fn mod() engine.Module {
            return .{
                .descriptor = .{
                    .id = "test.graphics.mock",
                    .version = "0.1.0",
                    .provides_capabilities = &.{ "engine.graphics.device/1", "engine.camera/1" },
                },
                .build = build,
                .stop = stop,
            };
        }
    };

    var app = engine.App.init(std.testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();

    try app.registerModule(MockGraphics.mod());
    // Register gpu_3d BEFORE render_3d: startModule must still bind GltfGpuAdapter.
    try app.registerModule(module());
    try app.registerModule(render_3d.module());

    try app.run();

    try std.testing.expect(app.resources.get(render_3d.GltfRuntimeBridge) == null);
}
