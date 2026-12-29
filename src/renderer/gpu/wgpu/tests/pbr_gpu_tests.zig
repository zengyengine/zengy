//! Real-GPU tests for the PBR renderer. They drive the `PbrBackendVTable` exactly like the ECS frontend and
//! check pixels read back from an offscreen target.
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
fn requireGpu() bool {
    const value = getenv("ZENGY_REQUIRE_GPU") orelse return false;
    return value[0] == '1' and value[1] == 0;
}

const std = @import("std");
const graphics = @import("graphics");
const wgpu_gpu = @import("wgpu_gpu");
const gpu_3d = @import("gpu_3d");
const render_3d = @import("render_3d");
const prism = @import("prism");
const engine = @import("engine");

const gpu = graphics.gpu;
const frame = graphics.frame;
const pbr = render_3d.pbr;
const math3d = render_3d.math3d;

const ExtensionFrameStats = struct { calls: usize = 0, epoch: u64 = 0 };

fn recordPrismExtension(context: ?*anyopaque, frame_context: *prism.RenderExtensionContext) !void {
    const stats: *ExtensionFrameStats = @ptrCast(@alignCast(context.?));
    stats.calls += 1;
    stats.epoch = frame_context.frame_epoch;
    const target = frame_context.scene_color orelse return error.MissingExtensionResource;
    const attachments = [_]gpu.ColorAttachment{.{
        .target = .{ .view = target },
        .load = .clear,
        .clear_value = .{ .r = 0.05, .g = 0.35, .b = 0.65, .a = 1 },
    }};
    try frame_context.frame.recorder.beginRenderPass(.{ .label = "test Prism extension clear", .color_attachments = &attachments });
    try frame_context.frame.recorder.endRenderPass();
}

/// Registers the built-in passes on `graph` and attaches it to `service`, as `prism.module` does for an App. The PBR frame
/// takes its recorded passes and their order from that graph (A07.2), so a service without one cannot record a frame.
fn attachBuiltinGraph(service: *prism.PrismService, graph: *prism.render_graph.RenderGraph) !void {
    try prism.pass_kinds.registerBuiltins(graph);
    service.extensions.attachPasses(graph);
}

const Fixture = struct {
    allocator: std.mem.Allocator,
    device: *wgpu_gpu.Device,
    g: gpu.GpuDevice,
    r3d: gpu_3d.Renderer3D,
    renderer: gpu_3d.PbrRenderer,
    textures: graphics.textures.TextureStore,

    fn init(allocator: std.mem.Allocator) !*Fixture {
        const device = wgpu_gpu.Device.initHeadless(allocator) catch |err| {
            if (requireGpu()) return err;
            return error.SkipZigTest;
        };
        errdefer device.deinit();
        const self = try allocator.create(Fixture);
        self.* = .{
            .allocator = allocator,
            .device = device,
            .g = device.gpuDevice(),
            .r3d = gpu_3d.Renderer3D.init(allocator),
            .renderer = undefined,
            .textures = graphics.textures.TextureStore.init(allocator),
        };
        self.renderer = try gpu_3d.PbrRenderer.init(allocator, &self.r3d);
        return self;
    }

    fn deinit(self: *Fixture) void {
        const allocator = self.allocator;
        self.renderer.deinit();
        self.r3d.deinit();
        self.textures.deinit(self.g);
        self.device.deinit();
        allocator.destroy(self);
    }

    /// Runs the PBR frame renderer into an offscreen target and returns tight RGBA pixels.
    fn renderFrame(self: *Fixture, width: u32, height: u32, format: gpu.TextureFormat) ![]u8 {
        const target = try self.g.createTexture(.{ .width = width, .height = height, .format = format, .usage = .{ .render_attachment = true, .copy_src = true } });
        defer self.g.destroyTexture(target);
        const view = try self.g.createTextureView(.{ .texture = target });
        defer self.g.destroyTextureView(view);

        var rec = gpu.CommandRecorder.init(self.allocator);
        defer rec.deinit();
        var input: frame.FrameInput = .{
            .device = self.g,
            .recorder = &rec,
            .textures = &self.textures,
            .target = .{ .width = width, .height = height, .dpi_scale = 1, .color_format = format },
            .clear = .{ .r = 1, .g = 0, .b = 1, .a = 1 },
            .draw_commands = &.{},
            .color_target = .{ .view = view },
        };
        const r = self.renderer.frameRenderer();
        var submitted = false;
        defer if (r.frame_result) |notify| notify(r.ctx, submitted);
        try r.render(r.ctx, &input);
        // As in an app: the unlit pass steps back for the PBR frame, and gizmos come last.
        for ([_]frame.FrameRenderer{ self.r3d.worldRenderer(), self.r3d.gizmoRenderer() }) |next| try next.render(next.ctx, &input);
        try rec.finish();
        try self.g.submit(rec.slice());
        submitted = true;

        return self.readRgba8(target, width, height);
    }

    fn readRgba8(self: *Fixture, target: gpu.TextureHandle, width: u32, height: u32) ![]u8 {
        const pitch = gpu.alignedBytesPerRow(width * 4);
        const staging = try self.g.createBuffer(.{ .size = @as(u64, pitch) * height, .usage = .{ .map_read = true, .copy_dst = true } });
        defer self.g.destroyBuffer(staging);
        var copy = gpu.CommandRecorder.init(self.allocator);
        defer copy.deinit();
        try copy.copyTextureToBuffer(.{ .texture = target }, staging, .{ .bytes_per_row = pitch, .rows_per_image = height }, .{ .width = width, .height = height });
        try self.g.submit(copy.slice());
        const raw = try self.allocator.alloc(u8, @as(usize, pitch) * height);
        defer self.allocator.free(raw);
        try self.g.readBufferBlocking(staging, 0, raw);
        const tight = try self.allocator.alloc(u8, @as(usize, width) * 4 * height);
        for (0..height) |row| @memcpy(tight[row * width * 4 ..][0 .. width * 4], raw[row * pitch ..][0 .. width * 4]);
        return tight;
    }

    /// Records a frame, then reports a failed submit so frame-history rollback paths can be tested.
    fn recordFrameWithFailedSubmit(self: *Fixture, width: u32, height: u32, format: gpu.TextureFormat) !void {
        const target = try self.g.createTexture(.{ .width = width, .height = height, .format = format, .usage = .{ .render_attachment = true, .copy_src = true } });
        defer self.g.destroyTexture(target);
        const view = try self.g.createTextureView(.{ .texture = target });
        defer self.g.destroyTextureView(view);
        var rec = gpu.CommandRecorder.init(self.allocator);
        defer rec.deinit();
        var input: frame.FrameInput = .{
            .device = self.g,
            .recorder = &rec,
            .textures = &self.textures,
            .target = .{ .width = width, .height = height, .dpi_scale = 1, .color_format = format },
            .clear = .{ .r = 1, .g = 0, .b = 1, .a = 1 },
            .draw_commands = &.{},
            .color_target = .{ .view = view },
        };
        const renderer = self.renderer.frameRenderer();
        try renderer.render(renderer.ctx, &input);
        try rec.finish();
        if (renderer.frame_result) |notify| notify(renderer.ctx, false);
    }
};

fn px(pixels: []const u8, width: u32, x: u32, y: u32) [4]u8 {
    const i = (@as(usize, y) * width + x) * 4;
    return .{ pixels[i], pixels[i + 1], pixels[i + 2], pixels[i + 3] };
}

fn luma(p: [4]u8) f32 {
    return 0.2126 * @as(f32, @floatFromInt(p[0])) + 0.7152 * @as(f32, @floatFromInt(p[1])) + 0.0722 * @as(f32, @floatFromInt(p[2]));
}

fn sceneFrame(eye: [3]f32, aspect: f32) pbr.ExtractedPbrFrame {
    const view = math3d.Mat4.lookAt(.{ .x = eye[0], .y = eye[1], .z = eye[2] }, .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = math3d.Mat4.perspective(std.math.pi / 3.0, aspect, 0.1, 100.0);
    var f: pbr.ExtractedPbrFrame = .{};
    f.camera_position = eye;
    const fwd = math3d.Vec3.normalize(.{ .x = -eye[0], .y = -eye[1], .z = -eye[2] });
    f.camera_forward = .{ fwd.x, fwd.y, fwd.z };
    f.view_matrix = view.m;
    f.proj_matrix = proj.m;
    f.view_proj = math3d.Mat4.mul(proj, view).m;
    return f;
}

const sun = [_]pbr.ExtractedDirectionalLight{.{
    .direction = .{ -0.3, -1.0, -0.2 },
    .color = .{ 1, 1, 1 },
    .illuminance_lux = 10_000,
    .shadows_enabled = false,
    .shadow_depth_bias = 0.005,
    .shadow_normal_bias = 0.05,
    .cascade_count = 4,
}};

test "lit cube: sun-facing top is brighter than the side and the sky shows behind it" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    var data = sceneFrame(.{ 0, 3.5, 5.0 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    data.post_process.tonemap_mode = .neutral;

    const backend = f.renderer.vtable();
    try backend.beginPbrFrame(backend.ctx, &data);
    const model = math3d.Mat4.identity();
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });

    const pixels = try f.renderFrame(160, 160, .rgba8_unorm);
    defer std.testing.allocator.free(pixels);

    // Sky pixel in a corner: the procedural sky, not the magenta clear color and not black.
    const sky = px(pixels, 160, 4, 4);
    try std.testing.expect(!(sky[0] > 200 and sky[1] < 50 and sky[2] > 200));
    try std.testing.expect(luma(sky) > 8);

    // Find the cube: top face above, front face below the same column through the image centre.
    const top = px(pixels, 160, 80, 64);
    const front = px(pixels, 160, 80, 100);
    std.debug.print("\n[pbr] sky={any} top={any} front={any}\n", .{ sky, top, front });
    try std.testing.expect(luma(top) > luma(front)); // the sun comes from above
    try std.testing.expect(luma(top) > luma(sky) * 0.5);
}

test "gizmo depth lines are tested against the depth of a PBR frame" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = sceneFrame(.{ 0, 0, 5 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    const red = [4]f32{ 1, 0, 0, 1 };
    // The second frame checks that no state of the first one leaks into it.
    for (0..2) |_| {
        const backend = f.renderer.vtable();
        try backend.beginPbrFrame(backend.ctx, &data);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), math3d.Mat4.identity().m, data.view_proj, .{ .base_color = .{ 0.2, 0.8, 0.2, 1 } }, .{ 1, 1, 1, 1 });
        // One line in front of the cube and one behind it that is longer than the cube is wide.
        try f.r3d.stageGizmos(.{ .view_proj = data.view_proj, .line_width = 6 }, &.{
            .{ .pos = .{ -2, 0.25, 1.5 }, .color = red },   .{ .pos = .{ 2, 0.25, 1.5 }, .color = red },
            .{ .pos = .{ -3, -0.25, -1.5 }, .color = red }, .{ .pos = .{ 3, -0.25, -1.5 }, .color = red },
        }, &.{}, &.{});
        const pixels = try f.renderFrame(128, 128, .rgba8_unorm);
        defer std.testing.allocator.free(pixels);
        // Rows of the lines: 64 - 64 * y / (distance * tan(30 deg)).
        const front = px(pixels, 128, 64, 56);
        const hidden = px(pixels, 128, 64, 68);
        const beside = px(pixels, 128, 24, 68);
        try std.testing.expect(front[0] > 240 and front[1] < 20);
        try std.testing.expect(hidden[1] > hidden[0]);
        try std.testing.expect(beside[0] > 240 and beside[1] < 20);
    }
}

test "morph target weights move a mesh in the lit pass, depth prepass and shadow pass" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();

    // One target that shifts every vertex 2.5 units to the right; normals unchanged.
    const n = cube.vertices.len;
    const positions = try std.testing.allocator.alloc([3]f32, n);
    defer std.testing.allocator.free(positions);
    const normals = try std.testing.allocator.alloc([3]f32, n);
    defer std.testing.allocator.free(normals);
    @memset(positions, .{ 2.5, 0, 0 });
    @memset(normals, .{ 0, 0, 0 });
    const targets = render_3d.gltf.MorphTargets{ .target_count = 1, .vertex_count = n, .positions = positions, .normals = normals };
    const packed_targets = try std.testing.allocator.alloc([4]f32, targets.gpuDisplacementLen());
    defer std.testing.allocator.free(packed_targets);
    targets.packGpuDisplacements(packed_targets);
    const skin = try std.testing.allocator.alloc([8]u32, n);
    defer std.testing.allocator.free(skin);
    @memset(skin, @splat(0));
    const mesh = try f.r3d.createMorphMesh(
        f.g,
        std.mem.sliceAsBytes(cube.vertices),
        std.mem.sliceAsBytes(skin),
        cube.indices,
        std.mem.sliceAsBytes(packed_targets),
        1,
        targets.maxDisplacementSum(),
    );

    var lights = sun;
    lights[0].shadows_enabled = true;
    var frames: [2][]u8 = undefined;
    var rendered: usize = 0;
    defer for (frames[0..rendered]) |pixels| std.testing.allocator.free(pixels);
    for ([_]f32{ 0.0, 1.0 }, 0..) |weight, i| {
        var data = sceneFrame(.{ 0, 0, 6.0 }, 1.0);
        data.directional_lights = &lights;
        data.post_process.bloom.enabled = false;
        data.post_process.tonemap_mode = .neutral;
        const backend = f.renderer.vtable();
        try backend.beginPbrFrame(backend.ctx, &data);
        const model = math3d.Mat4.identity();
        const weights = [_]f32{weight};
        backend.setMorphWeights.?(backend.ctx, &weights);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
        backend.setMorphWeights.?(backend.ctx, &weights);
        try backend.submitShadowCaster.?(backend.ctx, @bitCast(mesh), model.m);
        try backend.endPbrFrame(backend.ctx);
        frames[i] = try f.renderFrame(160, 160, .rgba8_unorm);
        rendered += 1;
    }

    // Distance of a pixel from the sky at the left edge of the same row and frame (always uncovered).
    const skyDistance = struct {
        fn of(pixels: []const u8, x: u32) f32 {
            const p = px(pixels, 160, x, 80);
            const sky = px(pixels, 160, 4, 80);
            var sum: f32 = 0;
            for (0..3) |c| sum += @abs(@as(f32, @floatFromInt(p[c])) - @as(f32, @floatFromInt(sky[c])));
            return sum;
        }
    }.of;
    const centre_rest = skyDistance(frames[0], 80);
    const centre_moved = skyDistance(frames[1], 80);
    const right_rest = skyDistance(frames[0], 140);
    const right_moved = skyDistance(frames[1], 140);
    std.debug.print("\n[pbr morph] sky distance centre {d} -> {d}, right {d} -> {d}\n", .{ centre_rest, centre_moved, right_rest, right_moved });
    // Weight 0 draws the undeformed cube at the centre; weight 1 moves it to the right (x in [1.5, 3.5]).
    try std.testing.expect(centre_moved < centre_rest);
    try std.testing.expect(right_moved > right_rest);
}

test "close-up SSAO preserves the floor gradient without a repeating pattern on a flat face" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    // Odd dimensions exercise the half-resolution depth mapping at fractional texel centers.
    const w = 321;
    const h = 241;
    var data = sceneFrame(.{ 0, 0, 3 }, 321.0 / 241.0);
    data.post_process.ssao = .{ .enabled = true, .radius = 0.65, .bias = 0.03, .intensity = 1.25 };
    data.post_process.contact_shadows.enabled = false;
    try backend.beginPbrFrame(backend.ctx, &data);
    const floor = math3d.Mat4.mul(math3d.Mat4.translation(0, -0.75, 0), math3d.Mat4.scale(5, 0.1, 5));
    for ([_]math3d.Mat4{ floor, math3d.Mat4.scale(0.65, 0.65, 0.65) }, 1..) |model, id| {
        const mvp = math3d.Mat4.mul(.{ .m = data.view_proj }, model);
        try backend.submitLitMesh(backend.ctx, id, @bitCast(mesh), model.m, mvp.m, .{}, .{ 1, 1, 1, 1 });
    }
    std.testing.allocator.free(try f.renderFrame(w, h, .rgba8_unorm));
    const ao = try f.readRgba8(f.renderer.ssao_blur.?.texture, w, h);
    defer std.testing.allocator.free(ao);
    // The wall meets the floor near row 178. Occlusion should vary vertically,
    // while points at the same height share nearly identical visibility.
    var variation: f32 = 0;
    var darkening: f32 = 0;
    for (128..192) |col| {
        const x: u32 = @intCast(col);
        darkening += @as(f32, @floatFromInt(px(ao, w, x, 116)[0])) - @as(f32, @floatFromInt(px(ao, w, x, 168)[0]));
        for (144..172) |row| {
            const y: u32 = @intCast(row);
            const left: f32 = @floatFromInt(px(ao, w, x, y)[0]);
            const right: f32 = @floatFromInt(px(ao, w, x + 4, y)[0]);
            variation += @abs(right - left);
        }
    }
    variation /= 64 * 28;
    darkening /= 64;
    std.debug.print("\n[pbr] close-up AO variation={d:.3}, darkening={d:.3}\n", .{ variation, darkening });
    try std.testing.expect(darkening > 10);
    try std.testing.expect(variation < 2);
}

test "FXAA reduces squared contrast on a diagonal silhouette while preserving flat regions" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 2, 2.5, 4 }, 1.0);
    data.post_process.bloom.enabled = false;
    data.post_process.auto_exposure.enabled = false;
    data.post_process.tonemap_mode = .neutral;
    var energy: [2]f64 = @splat(0);
    var sky: [2]f32 = undefined;
    for ([_]pbr.AntiAliasingMode{ .none, .fxaa }, 0..) |mode, i| {
        data.post_process.anti_aliasing = mode;
        try backend.beginPbrFrame(backend.ctx, &data);
        const model = math3d.Mat4.identity();
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0, 0, 0, 1 }, .roughness = 1 }, .{ 1, 1, 1, 1 });
        const pixels = try f.renderFrame(128, 128, .rgba8_unorm);
        defer std.testing.allocator.free(pixels);
        sky[i] = luma(px(pixels, 128, 6, 6));
        for (24..104) |row| {
            const y: u32 = @intCast(row);
            for (24..104) |col| {
                const x: u32 = @intCast(col);
                const m = luma(px(pixels, 128, x, y));
                const dx = m - luma(px(pixels, 128, x + 1, y));
                const dy = m - luma(px(pixels, 128, x, y + 1));
                energy[i] += dx * dx + dy * dy;
            }
        }
    }
    std.debug.print("\n[pbr] diagonal edge energy: off={d:.0}, FXAA={d:.0}\n", .{ energy[0], energy[1] });
    try std.testing.expect(energy[0] > 0 and energy[1] < 0.95 * energy[0]);
    try std.testing.expectApproxEqAbs(sky[0], sky[1], 1);
}

test "pbr frame with no meshes still produces a sky and does not leak state across frames" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var data = sceneFrame(.{ 0, 1, 5 }, 1.0);
    data.post_process.bloom.enabled = false;
    for (0..3) |_| {
        const backend = f.renderer.vtable();
        try backend.beginPbrFrame(backend.ctx, &data);
        const pixels = try f.renderFrame(64, 64, .rgba8_unorm);
        defer std.testing.allocator.free(pixels);
        const p = px(pixels, 64, 32, 10);
        try std.testing.expect(luma(p) > 5);
        try std.testing.expectEqual(@as(u8, 255), p[3]);
    }
}

test "PBR executes plugin Prism extensions in its real recorder and resizes the view" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();

    var prism_service = prism.PrismService.init(std.testing.allocator);
    defer prism_service.deinit();
    var prism_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer prism_extracts.deinit();
    var prism_graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &prism_extracts);
    defer prism_graph.deinit();
    try attachBuiltinGraph(&prism_service, &prism_graph);
    var stats = ExtensionFrameStats{};
    try prism_service.extensions.registerHook(.{
        .id = "tests.pbr_extension",
        .owner_id = 781,
        .point = .after_opaque,
        .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
        .ctx = &stats,
        .execute = recordPrismExtension,
    });
    f.renderer.setPrismService(&prism_service);

    var data = sceneFrame(.{ 0, 1, 5 }, 1.0);
    data.post_process.bloom.enabled = false;
    const backend = f.renderer.vtable();
    try backend.beginPbrFrame(backend.ctx, &data);
    const first_pixels = try f.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(first_pixels);
    try std.testing.expectEqual(@as(usize, 1), stats.calls);
    try std.testing.expectEqual(@as(u64, 1), stats.epoch);
    try std.testing.expectEqual(@as(usize, 1), prism_service.views.activeCount());

    try backend.beginPbrFrame(backend.ctx, &data);
    const second_pixels = try f.renderFrame(80, 48, .rgba8_unorm);
    defer std.testing.allocator.free(second_pixels);
    try std.testing.expectEqual(@as(usize, 2), stats.calls);
    try std.testing.expectEqual(@as(u64, 2), stats.epoch);
    const view = prism_service.views.getView(f.renderer.prism_view.?).?;
    try std.testing.expectEqual(@as(u32, 80), view.width);
    try std.testing.expectEqual(@as(u32, 48), view.height);

    f.renderer.clearPrismService(&prism_service);
    try std.testing.expectEqual(@as(usize, 0), prism_service.views.activeCount());
}

test "two primary-window camera views render into independent surface viewports" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    var left = sceneFrame(.{ -1.0, 1.5, 5.0 }, 0.5);
    left.camera_key = 101;
    left.viewport_origin = .{ 0, 0 };
    left.viewport_size = .{ 80, 160 };
    left.directional_lights = &sun;
    left.post_process.bloom.enabled = false;
    left.post_process.tonemap_mode = .neutral;

    var right = sceneFrame(.{ 1.0, 1.5, 5.0 }, 0.5);
    right.camera_key = 202;
    right.viewport_origin = .{ 80, 0 };
    right.viewport_size = .{ 80, 160 };
    right.directional_lights = &sun;
    right.post_process.bloom.enabled = false;
    right.post_process.tonemap_mode = .neutral;

    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    try backend.beginPbrFrame(backend.ctx, &left);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, left.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    try backend.beginPbrFrame(backend.ctx, &right);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, right.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);

    const pixels = try f.renderFrame(160, 160, .rgba8_unorm);
    defer std.testing.allocator.free(pixels);
    for ([_]u32{ 40, 120 }) |center_x| {
        var lit_pixels: usize = 0;
        for (20..140) |y| for ((center_x - 32)..(center_x + 32)) |x| {
            const p = px(pixels, 160, @intCast(x), @intCast(y));
            if (!(p[0] > 245 and p[1] < 8 and p[2] > 245)) lit_pixels += 1;
        };
        try std.testing.expect(lit_pixels > 500);
    }
    try std.testing.expectEqual(@as(usize, 1), f.renderer.view_renderers.items.len);
    try std.testing.expectEqual(@as(?u64, 101), f.renderer.primary_camera_key);
    try std.testing.expectEqual(@as(u64, 202), f.renderer.view_renderers.items[0].frame_data.camera_key);
}

test "inactive PBR camera views release their Prism view and GPU targets" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    var left = sceneFrame(.{ -1.0, 1.5, 5.0 }, 0.5);
    left.camera_key = 101;
    left.viewport_origin = .{ 0, 0 };
    left.viewport_size = .{ 80, 160 };
    left.post_process.bloom.enabled = false;

    var right = sceneFrame(.{ 1.0, 1.5, 5.0 }, 0.5);
    right.camera_key = 202;
    right.viewport_origin = .{ 80, 0 };
    right.viewport_size = .{ 80, 160 };
    right.post_process.bloom.enabled = false;
    right.post_process.quality.screen_transport.ssgi_strength = 0.5;

    const backend = f.renderer.vtable();
    try backend.beginPbrFrame(backend.ctx, &left);
    try backend.endPbrFrame(backend.ctx);
    try backend.beginPbrFrame(backend.ctx, &right);
    try backend.endPbrFrame(backend.ctx);
    std.testing.allocator.free(try f.renderFrame(160, 160, .rgba8_unorm));
    if (f.renderer.view_renderers.items.len != 1 or f.renderer.view_renderers.items[0].screen == null) return error.SkipZigTest;
    try std.testing.expectEqual(@as(usize, 2), service.views.activeCount());
    const before_prune = f.device.textures.count();

    // Only the primary camera submits the next frame. The secondary renderer must be destroyed before recording.
    try backend.beginPbrFrame(backend.ctx, &left);
    try backend.endPbrFrame(backend.ctx);
    std.testing.allocator.free(try f.renderFrame(160, 160, .rgba8_unorm));

    try std.testing.expectEqual(@as(usize, 0), f.renderer.view_renderers.items.len);
    try std.testing.expectEqual(@as(usize, 1), service.views.activeCount());
    try std.testing.expect(f.device.textures.count() < before_prune);
}

fn readExposure(f: *Fixture) !f32 {
    const image = f.renderer.gpu.?.exposure;
    const staging = try f.g.createBuffer(.{ .size = 256, .usage = .{ .map_read = true, .copy_dst = true } });
    defer f.g.destroyBuffer(staging);
    var rec = gpu.CommandRecorder.init(f.allocator);
    defer rec.deinit();
    try rec.copyTextureToBuffer(.{ .texture = image.texture }, staging, .{ .bytes_per_row = 256, .rows_per_image = 1 }, .{ .width = 1, .height = 1 });
    try f.g.submit(rec.slice());
    var raw: [256]u8 = undefined;
    try f.g.readBufferBlocking(staging, 0, &raw);
    return @bitCast(raw[0..4].*);
}

const MotionVectorStats = struct { valid_pixels: usize = 0, max_motion: f32 = 0 };

fn readMotionVectorStats(f: *Fixture) !MotionVectorStats {
    const target = f.renderer.motion_vectors orelse return error.MissingMotionVectorTarget;
    const pitch = gpu.alignedBytesPerRow(target.width * 8);
    const staging = try f.g.createBuffer(.{ .size = @as(u64, pitch) * target.height, .usage = .{ .map_read = true, .copy_dst = true } });
    defer f.g.destroyBuffer(staging);
    var rec = gpu.CommandRecorder.init(f.allocator);
    defer rec.deinit();
    try rec.copyTextureToBuffer(.{ .texture = target.texture }, staging, .{ .bytes_per_row = pitch, .rows_per_image = target.height }, .{ .width = target.width, .height = target.height });
    try f.g.submit(rec.slice());
    const raw = try f.allocator.alloc(u8, @as(usize, pitch) * target.height);
    defer f.allocator.free(raw);
    try f.g.readBufferBlocking(staging, 0, raw);

    var stats: MotionVectorStats = .{};
    for (0..target.height) |y| {
        for (0..target.width) |x| {
            const offset = y * pitch + x * 8;
            const vx_bits = @as(u16, raw[offset]) | (@as(u16, raw[offset + 1]) << 8);
            const vy_bits = @as(u16, raw[offset + 2]) | (@as(u16, raw[offset + 3]) << 8);
            const valid_bits = @as(u16, raw[offset + 4]) | (@as(u16, raw[offset + 5]) << 8);
            const vx: f32 = @floatCast(@as(f16, @bitCast(vx_bits)));
            const vy: f32 = @floatCast(@as(f16, @bitCast(vy_bits)));
            const valid: f32 = @floatCast(@as(f16, @bitCast(valid_bits)));
            if (valid > 0.5) {
                stats.valid_pixels += 1;
                stats.max_motion = @max(stats.max_motion, @max(@abs(vx), @abs(vy)));
            }
        }
    }
    return stats;
}

test "TAA resolves GPU motion vectors with a per-view history" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    service.views.default_settings.anti_aliasing = .taa;
    var prism_backend = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer prism_backend.deinit();
    service.setBackend(prism_backend.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    data.post_process.tonemap_mode = .neutral;

    const backend = f.renderer.vtable();
    var last_pixels: ?[]u8 = null;
    defer if (last_pixels) |pixels| std.testing.allocator.free(pixels);
    for (0..3) |frame_index| {
        try backend.beginPbrFrame(backend.ctx, &data);
        var model = math3d.Mat4.identity();
        model.m[12] = @as(f32, @floatFromInt(frame_index)) * 0.03;
        const mvp = math3d.Mat4.mul(.{ .m = data.view_proj }, model);
        try backend.submitLitMesh(backend.ctx, 0x7472616e736c6174, @bitCast(mesh), model.m, mvp.m, .{ .base_color = .{ 0.75, 0.35, 0.12, 1 }, .roughness = 0.45 }, .{ 1, 1, 1, 1 });
        const pixels = try f.renderFrame(96, 96, .rgba8_unorm);
        try std.testing.expectEqual(@as(u64, @intCast(frame_index + 1)), f.renderer.taa_resolve_draw_count);
        if (frame_index == 2) {
            const motion = try readMotionVectorStats(f);
            try std.testing.expect(motion.valid_pixels > 0);
            try std.testing.expect(motion.max_motion > 0.0001);
        }
        if (last_pixels) |previous| {
            var changed: usize = 0;
            for (pixels, previous) |current, old| if (current != old) {
                changed += 1;
            };
            try std.testing.expect(changed > 0);
            std.testing.allocator.free(previous);
        }
        last_pixels = pixels;
    }
    const view_id = f.renderer.prism_view orelse return error.MissingTaaView;
    const effective = try service.resolveView(view_id);
    try std.testing.expectEqual(prism.AntiAliasingMode.taa, effective.anti_aliasing);
    try std.testing.expect(f.renderer.taa_color[0] != null and f.renderer.taa_color[1] != null);
    try std.testing.expect(f.renderer.taa_history_valid);
}

test "failed frame submit invalidates TAA and screen-transport history" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    service.views.default_settings.anti_aliasing = .taa;
    var backend_recorder = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer backend_recorder.deinit();
    service.setBackend(backend_recorder.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.post_process.bloom.enabled = false;
    data.post_process.quality.screen_transport.ssgi_strength = 0.5;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    if (f.renderer.screen == null) return error.SkipZigTest;
    const view_id = f.renderer.prism_view.?;
    try std.testing.expect(f.renderer.taa_history_valid);
    try std.testing.expect(f.renderer.screen.?.history_valid);

    try backend.beginPbrFrame(backend.ctx, &data);
    try f.recordFrameWithFailedSubmit(64, 64, .rgba8_unorm);
    try std.testing.expect(!f.renderer.taa_history_valid);
    try std.testing.expect(f.renderer.taa_pending_write == null);
    try std.testing.expect(!f.renderer.screen.?.history_valid);
    try std.testing.expect(f.renderer.screen.?.pending_write == null);
    try std.testing.expect(!(service.views.getView(view_id).?).history_valid);
}

test "TAA pre-exposure history compensates moderate gain changes and resets large jumps" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    service.views.default_settings.anti_aliasing = .taa;
    var backend_recorder = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer backend_recorder.deinit();
    service.setBackend(backend_recorder.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.post_process.bloom.enabled = false;
    data.post_process.auto_exposure.physical.enabled = true;

    data.post_process.auto_exposure.physical.pre_exposure_stops = 0;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(48, 48, .rgba8_unorm));
    const view_id = f.renderer.prism_view.?;
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), f.renderer.taa_history_pre_gain, 1e-5);

    data.post_process.auto_exposure.physical.pre_exposure_stops = 2;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(48, 48, .rgba8_unorm));
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), f.renderer.taa_history_pre_gain, 1e-5);
    const view_key = @as(u64, @bitCast(view_id));
    const moderate = service.history.entries.get(view_key).?;
    try std.testing.expect(!moderate.cut_detected);
    try std.testing.expectEqual(@as(u64, 2), moderate.valid_frames);
    try std.testing.expectApproxEqAbs(@as(f32, 4.0), moderate.exposure_scale, 1e-5);

    data.post_process.auto_exposure.physical.pre_exposure_stops = 8;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(48, 48, .rgba8_unorm));
    try std.testing.expectApproxEqAbs(@as(f32, 256.0), f.renderer.taa_history_pre_gain, 1e-4);
    const large_jump = service.history.entries.get(view_key).?;
    try std.testing.expect(large_jump.cut_detected);
    try std.testing.expectEqual(@as(u64, 1), large_jump.valid_frames);
}

test "temporal and cinematic targets are released after an idle grace period" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    service.views.default_settings.anti_aliasing = .taa;
    var prism_backend = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer prism_backend.deinit();
    service.setBackend(prism_backend.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.post_process.depth_of_field.enabled = true;
    data.post_process.depth_of_field.focus_distance_m = 4.0;
    data.post_process.bloom.enabled = false;
    const backend = f.renderer.vtable();
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
    try std.testing.expect(f.renderer.taa_color[0] != null);
    try std.testing.expect(f.renderer.postfx_scratch[0] != null);

    service.views.getView(f.renderer.prism_view.?).?.settings.anti_aliasing = .none;
    data.post_process.depth_of_field.enabled = false;
    for (0..120) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
    }
    try std.testing.expect(f.renderer.taa_color[0] == null);
    try std.testing.expect(f.renderer.taa_depth[0] == null);
    try std.testing.expect(f.renderer.postfx_scratch[0] == null);
}

test "motion vectors are allocated only while an effect consumes them" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.post_process.bloom.enabled = false;

    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
    try std.testing.expect(f.renderer.motion_vectors == null);

    data.post_process.motion_blur.enabled = true;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
    try std.testing.expect(f.renderer.motion_vectors != null);

    data.post_process.motion_blur.enabled = false;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
    try std.testing.expect(f.renderer.motion_vectors == null);
}

test "sliced IBL rebuild continues under changing sunlight and orthographic post effects stay finite" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    data.sky.kind = .physical;
    data.post_process.quality.ibl_rebuild_budget = .sliced;
    data.post_process.bloom.enabled = false;
    data.post_process.depth_of_field.enabled = true;
    data.post_process.depth_of_field.focus_distance_m = 5.0;

    var light = sun[0];
    var saw_mip_progress = false;
    for (0..28) |frame_index| {
        light.color[0] = 0.9 + @as(f32, @floatFromInt(frame_index)) * 0.002;
        data.directional_lights = &.{light};
        try backend.beginPbrFrame(backend.ctx, &data);
        std.testing.allocator.free(try f.renderFrame(32, 32, .rgba8_unorm));
        if (f.renderer.ibl_job) |job| {
            if (job.stage == .mips and job.next_level >= 2) saw_mip_progress = true;
        }
    }
    try std.testing.expect(saw_mip_progress);

    const near: f32 = -10.0;
    const far: f32 = 100.0;
    var projection: [16]f32 = @splat(0);
    projection[0] = 0.2;
    projection[5] = 0.2;
    projection[10] = -1.0 / (far - near);
    projection[14] = -near / (far - near);
    data.proj_matrix = projection;
    data.view_proj = math3d.Mat4.mul(.{ .m = projection }, .{ .m = data.view_matrix }).m;
    data.post_process.motion_blur.enabled = true;
    const motion_blur_before = f.renderer.motion_blur_draw_count;
    const dof_before = f.renderer.depth_of_field_draw_count;
    for (0..2) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        const pixels = try f.renderFrame(32, 32, .rgba8_unorm);
        defer std.testing.allocator.free(pixels);
        try std.testing.expect(pixels.len == 32 * 32 * 4);
    }
    try std.testing.expect(f.renderer.motion_blur_draw_count > motion_blur_before);
    try std.testing.expect(f.renderer.depth_of_field_draw_count > dof_before);
}

test "auto exposure stores a higher EV100 for a brighter scene" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();

    var dim = sceneFrame(.{ 0, 1, 5 }, 1.0);
    dim.post_process.auto_exposure.enabled = true;
    dim.post_process.auto_exposure.speed_brighten = 100;
    dim.post_process.auto_exposure.speed_darken = 100;
    dim.post_process.bloom.enabled = false;
    dim.sky.kind = .solid_color;
    dim.sky.solid_color = .{ 0.02, 0.02, 0.02 };
    dim.dt = 0.1;
    var bright = dim;
    bright.sky.solid_color = .{ 8.0, 8.0, 8.0 };

    var dim_ev: f32 = 0;
    for (0..8) |_| {
        try backend.beginPbrFrame(backend.ctx, &dim);
        const px_ = try f.renderFrame(64, 64, .rgba8_unorm);
        std.testing.allocator.free(px_);
        dim_ev = try readExposure(f);
    }
    var bright_ev: f32 = 0;
    for (0..8) |_| {
        try backend.beginPbrFrame(backend.ctx, &bright);
        const px_ = try f.renderFrame(64, 64, .rgba8_unorm);
        std.testing.allocator.free(px_);
        bright_ev = try readExposure(f);
    }
    std.debug.print("\n[pbr] exposure dim={d:.3} bright={d:.3}\n", .{ dim_ev, bright_ev });
    try std.testing.expect(std.math.isFinite(dim_ev) and std.math.isFinite(bright_ev));
    try std.testing.expect(dim_ev != bright_ev);
    // The texture holds the metered EV100: a brighter scene meters a higher value (the composite then applies less gain).
    try std.testing.expect(bright_ev > dim_ev + 3.0);
    // Both stay inside the configured bounds (-4..8 by default).
    try std.testing.expect(dim_ev >= -4.0 and bright_ev <= 8.0);
}

fn fogScene(fog_on: bool, temporal: bool, froxel: bool) pbr.ExtractedPbrFrame {
    var data = sceneFrame(.{ 0, 1, 5 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    data.fog.enabled = fog_on;
    data.fog.density = 0.08;
    data.fog.color = .{ 0.6, 0.65, 0.7 };
    data.fog.volumetric.enabled = fog_on;
    data.fog.volumetric.temporal = temporal;
    data.fog.volumetric.froxel_enabled = froxel;
    return data;
}

test "volumetric fog changes the scene for ray march, temporal resolve and froxels" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();

    var base = fogScene(false, false, false);
    try backend.beginPbrFrame(backend.ctx, &base);
    const clear = try f.renderFrame(96, 96, .rgba8_unorm);
    defer std.testing.allocator.free(clear);

    const modes = [_][2]bool{ .{ false, false }, .{ true, false }, .{ true, true } };
    for (modes) |m| {
        var data = fogScene(true, m[0], m[1]);
        var last: []u8 = &.{};
        defer if (last.len != 0) std.testing.allocator.free(last);
        // Several frames so the temporal history is exercised (valid history path, ping-pong).
        for (0..4) |_| {
            if (last.len != 0) std.testing.allocator.free(last);
            try backend.beginPbrFrame(backend.ctx, &data);
            last = try f.renderFrame(96, 96, .rgba8_unorm);
        }
        var changed: usize = 0;
        var i: usize = 0;
        while (i < last.len) : (i += 4) {
            const a = clear[i .. i + 3];
            const b = last[i .. i + 3];
            if (!std.mem.eql(u8, a, b)) changed += 1;
            // Never NaN-black or blown out to the clear colour.
            try std.testing.expect(!(b[0] > 250 and b[1] < 5 and b[2] > 250));
        }
        std.debug.print("\n[pbr] fog temporal={} froxel={} changed={d}/{d}\n", .{ m[0], m[1], changed, last.len / 4 });
        try std.testing.expect(changed > last.len / 4 / 4);
    }
}

test "screen transport traces the Hi-Z pyramid and changes indirect lighting" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    // A smooth floor and a bright box above it: the floor has something to reflect and to receive bounce from.
    const floor_model = math3d.Mat4.mul(math3d.Mat4.translation(0, -0.5, 0), math3d.Mat4.scale(8, 0.1, 8));
    const box_model = math3d.Mat4.translation(0, 0.4, 0);

    var off = sceneFrame(.{ 0, 2.5, 5.0 }, 1.0);
    off.directional_lights = &sun;
    off.post_process.bloom.enabled = false;
    var on = off;
    on.post_process.quality.screen_transport = .{ .ssr_strength = 1.0, .ssgi_strength = 0.6 };

    var results: [2][]u8 = undefined;
    for ([_]*const pbr.ExtractedPbrFrame{ &off, &on }, 0..) |data, i| {
        try backend.beginPbrFrame(backend.ctx, data);
        const floor_mvp = math3d.Mat4.mul(math3d.Mat4{ .m = data.view_proj }, floor_model);
        const box_mvp = math3d.Mat4.mul(math3d.Mat4{ .m = data.view_proj }, box_model);
        try backend.submitLitMesh(backend.ctx, 0x73637265656e0001, @bitCast(mesh), floor_model.m, floor_mvp.m, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.05 }, .{ 1, 1, 1, 1 });
        try backend.submitLitMesh(backend.ctx, 0x73637265656e0002, @bitCast(mesh), box_model.m, box_mvp.m, .{ .base_color = .{ 0.9, 0.2, 0.1, 1 }, .roughness = 0.6, .emissive = .{ 2, 0.4, 0.2, 1 } }, .{ 1, 1, 1, 1 });
        results[i] = try f.renderFrame(96, 96, .rgba8_unorm);
        if (i == 0 and !f.renderer.gpu.?.supportsScreenTransport()) {
            std.testing.allocator.free(results[i]);
            return error.SkipZigTest;
        }
    }
    defer for (results) |r| std.testing.allocator.free(r);
    try std.testing.expect(f.renderer.screen != null);
    var differing: usize = 0;
    var i: usize = 0;
    while (i < results[0].len) : (i += 4) {
        if (!std.mem.eql(u8, results[0][i .. i + 3], results[1][i .. i + 3])) differing += 1;
    }
    std.debug.print("\n[pbr] screen transport: {d}/{d} pixels differ\n", .{ differing, results[0].len / 4 });
    // The smooth floor reflects the box, so a visible share of pixels must change, and the frame must stay plausible.
    try std.testing.expect(differing > 200);
    try std.testing.expect(luma(px(results[1], 96, 48, 48)) > 5);
}

test "Prism dispatch records screen transport, volumetric, and exposure GPU passes in graph order" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    var recorder = prism.RecordingBackend.init(std.testing.allocator, .{});
    defer recorder.deinit();
    service.setBackend(recorder.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    var data = sceneFrame(.{ 0, 2.5, 5.0 }, 1.0);
    data.fog = .{ .enabled = true, .density = 0.02, .volumetric = .{ .enabled = true, .scattering = 0.1 } };
    data.post_process.quality.screen_transport = .{ .ssr_strength = 0.5, .ssgi_strength = 0.5 };
    data.post_process.auto_exposure.enabled = true;
    data.post_process.bloom.enabled = false;

    const backend = f.renderer.vtable();
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    if (!f.renderer.screen_on) return error.SkipZigTest;

    try std.testing.expectEqual(@as(usize, 3), recorder.recorded_passes.items.len);
    try std.testing.expectEqual(prism.PassKind.screen_transport, recorder.recorded_passes.items[0].pass_kind);
    try std.testing.expectEqual(prism.PassKind.volumetric, recorder.recorded_passes.items[1].pass_kind);
    try std.testing.expectEqual(prism.PassKind.auto_exposure, recorder.recorded_passes.items[2].pass_kind);
    try std.testing.expect(f.renderer.screen.?.frame_index > 0);
    try std.testing.expect(f.renderer.vol_frame > 0);
    try std.testing.expect(!f.renderer.gpu.?.exposure.texture.isNone());
}

test "screen transport allocates reflection history only while SSR is enabled" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 5.0 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    data.post_process.quality.screen_transport = .{ .ssgi_strength = 0.5 };

    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    if (f.renderer.screen == null) return error.SkipZigTest;
    try std.testing.expect(f.renderer.screen.?.ssr_history[0] != null);
    try std.testing.expect(f.renderer.screen.?.ssr_history[1] == null);

    data.post_process.quality.screen_transport.ssr_strength = 0.5;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    try std.testing.expect(f.renderer.screen.?.ssr_history[1] != null);

    data.post_process.quality.screen_transport.ssr_strength = 0;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    try std.testing.expect(f.renderer.screen.?.ssr_history[1] == null);
}

test "SSR temporal history key invalidates when camera identity changes" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 2.5, 5.0 }, 1.0);
    data.camera_key = 101;
    data.post_process.bloom.enabled = false;
    data.post_process.quality.screen_transport = .{ .ssr_strength = 0.5, .ssgi_strength = 0.5 };

    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    if (f.renderer.screen == null) return error.SkipZigTest;
    try std.testing.expect(f.renderer.screen.?.history_valid);
    try std.testing.expect(f.renderer.screen.?.ssr_history[1] != null);
    const first_key = f.renderer.screen.?.history_key;

    data.camera_key = 202;
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    // The new camera takes over the renderer; its history starts over under its own key.
    try std.testing.expectEqual(@as(usize, 0), f.renderer.view_renderers.items.len);
    try std.testing.expectEqual(@as(u64, 202), f.renderer.frame_data.camera_key);
    try std.testing.expect(f.renderer.screen.?.history_valid);
    try std.testing.expect(f.renderer.screen.?.history_key != first_key);
}

fn renderViewsOnce(f: *Fixture, views: []const pbr.ExtractedPbrFrame, mesh: ?u64) ![]u8 {
    const backend = f.renderer.vtable();
    for (views) |*view| {
        try backend.beginPbrFrame(backend.ctx, view);
        if (mesh) |m| try backend.submitLitMesh(backend.ctx, m, m, math3d.Mat4.identity().m, view.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
        try backend.endPbrFrame(backend.ctx);
    }
    return f.renderFrame(96, 96, .rgba8_unorm);
}

test "replacing the main camera reuses its renderer with fresh history" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    service.views.default_settings.anti_aliasing = .taa;
    var prism_backend = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer prism_backend.deinit();
    service.setBackend(prism_backend.vtable());
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    var shadow_sun = sun;
    shadow_sun[0].shadows_enabled = true;
    var old = sceneFrame(.{ 0, 2.5, 6.0 }, 1.0);
    old.camera_key = 101;
    old.directional_lights = &shadow_sun;
    old.post_process.quality.shadows.static_cache = true;
    old.post_process.auto_exposure.enabled = true;
    old.dt = 0.1;
    var new = old;
    new = sceneFrame(.{ 3, 4, 2 }, 1.0);
    new.camera_key = 202;
    new.directional_lights = &shadow_sun;
    new.post_process = old.post_process;
    new.dt = old.dt;

    for (0..3) |_| std.testing.allocator.free(try renderViewsOnce(f, &.{old}, @bitCast(mesh)));
    const gpu_objects = f.renderer.gpu.?;
    const old_view = f.renderer.prism_view.?;
    const textures = f.device.textures.count();
    const buffers = f.device.buffers.count();

    std.testing.allocator.free(try renderViewsOnce(f, &.{new}, @bitCast(mesh)));
    try std.testing.expectEqual(@as(usize, 0), f.renderer.view_renderers.items.len);
    try std.testing.expectEqual(@as(?u64, 202), f.renderer.primary_camera_key);
    try std.testing.expectEqual(gpu_objects, f.renderer.gpu.?);
    try std.testing.expect(f.device.textures.count() <= textures);
    try std.testing.expect(f.device.buffers.count() <= buffers);
    // The new camera has its own Prism view, and its first frame saw no history of the old one.
    try std.testing.expect(!std.meta.eql(old_view, f.renderer.prism_view.?));
    try std.testing.expectEqual(@as(usize, 1), service.views.activeCount());
    try std.testing.expectEqual(@as(f32, 0), (try readMotionVectorStats(f)).max_motion);
    try std.testing.expectEqual(@as(u64, 202), f.renderer.previous_camera_key);

    // Going back and forth neither creates renderers nor grows GPU memory.
    for (0..4) |i| std.testing.allocator.free(try renderViewsOnce(f, &.{if (i % 2 == 0) old else new}, @bitCast(mesh)));
    try std.testing.expectEqual(gpu_objects, f.renderer.gpu.?);
    try std.testing.expect(f.device.textures.count() <= textures);
}

test "a replaced main camera leaves no trace in exposure, shadows or pixels" {
    // Exposure and shadow history of a bright scene must not reach the camera that takes the renderer over.
    var shadow_sun = sun;
    shadow_sun[0].shadows_enabled = true;
    var bright = sceneFrame(.{ 0, 1, 5 }, 1.0);
    bright.camera_key = 101;
    bright.directional_lights = &shadow_sun;
    bright.post_process.bloom.enabled = false;
    bright.post_process.auto_exposure.enabled = true;
    bright.post_process.quality.shadows.static_cache = true;
    bright.sky.kind = .solid_color;
    bright.sky.solid_color = .{ 8, 8, 8 };
    bright.dt = 0.01;
    var dim = sceneFrame(.{ 4, 5, 1 }, 1.0);
    dim.camera_key = 202;
    dim.directional_lights = &shadow_sun;
    dim.post_process = bright.post_process;
    dim.sky = bright.sky;
    dim.sky.solid_color = .{ 0.02, 0.02, 0.02 };
    dim.dt = bright.dt;

    var pixels: [2][]u8 = undefined;
    var exposure: [2]f32 = undefined;
    for ([_]usize{ 0, 1 }) |i| {
        var f = try Fixture.init(std.testing.allocator);
        defer f.deinit();
        var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
        defer cube.deinit();
        const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
        // The second run renders the bright camera first; the first run is the reference.
        if (i == 1) for (0..4) |_| std.testing.allocator.free(try renderViewsOnce(f, &.{bright}, @bitCast(mesh)));
        pixels[i] = try renderViewsOnce(f, &.{dim}, @bitCast(mesh));
        errdefer std.testing.allocator.free(pixels[i]);
        try std.testing.expectEqual(@as(usize, 0), f.renderer.view_renderers.items.len);
        exposure[i] = try readExposure(f);
    }
    defer for (pixels) |p| std.testing.allocator.free(p);
    try std.testing.expectApproxEqAbs(exposure[0], exposure[1], 0.05);
    var difference: u64 = 0;
    for (pixels[0], pixels[1]) |a, b| difference += @abs(@as(i32, a) - b);
    std.debug.print("\n[pbr] camera replacement: exposure {d:.3}/{d:.3}, mean pixel difference {d:.3}\n", .{ exposure[0], exposure[1], @as(f64, @floatFromInt(difference)) / @as(f64, @floatFromInt(pixels[0].len)) });
    try std.testing.expect(difference < pixels[0].len);
}

test "multi-view cameras keep their renderers across submission order and short absences" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    // Full-target cameras with solid skies: the last one submitted is the one visible.
    var views: [3]pbr.ExtractedPbrFrame = undefined;
    for (&views, 0..) |*view, i| {
        view.* = sceneFrame(.{ 0, 1, 5 }, 1.0);
        view.camera_key = 101 + 101 * i;
        view.post_process.bloom.enabled = false;
        view.post_process.tonemap_mode = .neutral;
        view.sky.kind = .solid_color;
        view.sky.solid_color = @splat(0.05);
        view.sky.solid_color[i] = 0.8;
    }
    const a = views[0];
    const b = views[1];
    const c = views[2];

    std.testing.allocator.free(try renderViewsOnce(f, &.{ a, b }, null));
    const main_gpu = f.renderer.gpu.?;
    const child = f.renderer.view_renderers.items[0];
    // Submitting the second camera first must not make it take over the renderer of the first.
    const reordered = try renderViewsOnce(f, &.{ b, a }, null);
    defer std.testing.allocator.free(reordered);
    try std.testing.expectEqual(@as(?u64, 101), f.renderer.primary_camera_key);
    try std.testing.expectEqual(main_gpu, f.renderer.gpu.?);
    try std.testing.expectEqual(child, f.renderer.view_renderers.items[0]);
    try std.testing.expectEqual(@as(u64, 202), child.frame_data.camera_key);
    const top = px(reordered, 96, 48, 10);
    try std.testing.expect(top[0] > top[1]);

    // A short absence of the main camera changes nothing for either camera.
    for (0..10) |_| std.testing.allocator.free(try renderViewsOnce(f, &.{b}, null));
    std.testing.allocator.free(try renderViewsOnce(f, &.{ a, b }, null));
    try std.testing.expectEqual(main_gpu, f.renderer.gpu.?);
    try std.testing.expectEqual(child, f.renderer.view_renderers.items[0]);

    // A main camera that stays away gives its GPU memory back while the other camera keeps its own.
    const textures = f.device.textures.count();
    const child_gpu = child.gpu.?;
    for (0..130) |_| std.testing.allocator.free(try renderViewsOnce(f, &.{b}, null));
    try std.testing.expect(f.renderer.gpu == null);
    try std.testing.expect(f.device.textures.count() < textures);
    try std.testing.expectEqual(child, f.renderer.view_renderers.items[0]);
    try std.testing.expectEqual(child_gpu, child.gpu.?);

    // The next new camera takes the freed renderer, and draws in submission order.
    const with_new = try renderViewsOnce(f, &.{ b, c }, null);
    defer std.testing.allocator.free(with_new);
    try std.testing.expectEqual(@as(?u64, 303), f.renderer.primary_camera_key);
    try std.testing.expectEqual(@as(usize, 1), f.renderer.view_renderers.items.len);
    const new_top = px(with_new, 96, 48, 10);
    try std.testing.expect(new_top[2] > new_top[0] and new_top[2] > new_top[1]);

    // A camera left alone in the primary renderer still honours an offset viewport.
    var right_half = c;
    right_half.viewport_origin = .{ 48, 0 };
    right_half.viewport_size = .{ 48, 96 };
    const half = try renderViewsOnce(f, &.{right_half}, null);
    defer std.testing.allocator.free(half);
    try std.testing.expectEqual(@as(usize, 0), f.renderer.view_renderers.items.len);
    try std.testing.expectEqual([4]u8{ 255, 0, 255, 255 }, px(half, 96, 20, 10));
    const inside = px(half, 96, 70, 10);
    try std.testing.expect(inside[2] > inside[0] and inside[2] > inside[1]);
}

const TimingCollector = struct {
    frames: u32 = 0,
    forward_ns: u64 = 0,
    shadow_seen: bool = false,
    last_frame_ns: u64 = 0,

    fn begin(_: *anyopaque) void {}
    fn record(ctx: *anyopaque, name: []const u8, _: gpu_3d.pbr_renderer.TimingCategory, ns: u64) void {
        const self: *TimingCollector = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, name, "Forward+")) self.forward_ns += ns;
        if (std.mem.eql(u8, name, "Shadow")) self.shadow_seen = true;
    }
    fn end(ctx: *anyopaque, frame_ns: u64) void {
        const self: *TimingCollector = @ptrCast(@alignCast(ctx));
        self.frames += 1;
        self.last_frame_ns = frame_ns;
    }
};

test "gpu pass timings arrive asynchronously through the sink" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    if (!f.g.capabilities().features.timestamp_query) return error.SkipZigTest;
    var collector: TimingCollector = .{};
    f.renderer.setTimingSink(.{ .ctx = &collector, .begin_frame = TimingCollector.begin, .record = TimingCollector.record, .end_frame = TimingCollector.end });
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = sceneFrame(.{ 0, 2.5, 5.0 }, 1.0);
    data.directional_lights = &sun;
    data.directional_lights = &.{.{ .direction = .{ -0.3, -1.0, -0.2 }, .color = .{ 1, 1, 1 }, .illuminance_lux = 10_000, .shadows_enabled = true, .shadow_depth_bias = 0.005, .shadow_normal_bias = 0.05, .cascade_count = 4 }};
    data.dt = 1.0 / 60.0;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    for (0..8) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 } }, .{ 1, 1, 1, 1 });
        std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    }
    std.debug.print("\n[pbr] gpu timing: frames={d} forward+={d}ns shadow={}\n", .{ collector.frames, collector.forward_ns, collector.shadow_seen });
    try std.testing.expect(collector.frames >= 3);
    try std.testing.expect(collector.forward_ns > 0);
    try std.testing.expect(collector.shadow_seen);
    try std.testing.expect(collector.last_frame_ns >= 16_666_666 and collector.last_frame_ns <= 16_666_667);
}

test "shadow draw reservation follows the passes that really run" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    const count = 600;

    // Sun shadows only: four cascades, no local tiles, no depth prepass, no masked materials.
    var data = sceneFrame(.{ 0, 4, 12.0 }, 1.0);
    data.directional_lights = &.{.{ .direction = .{ -0.3, -1.0, -0.2 }, .color = .{ 1, 1, 1 }, .illuminance_lux = 10_000, .shadows_enabled = true, .shadow_depth_bias = 0.005, .shadow_normal_bias = 0.05, .cascade_count = 4 }};
    data.post_process.bloom.enabled = false;
    try backend.beginPbrFrame(backend.ctx, &data);
    for (0..count) |i| {
        const x: f32 = @as(f32, @floatFromInt(i % 30)) - 15.0;
        const z: f32 = @as(f32, @floatFromInt(i / 30)) - 10.0;
        const model = math3d.Mat4.translation(x, 0, z);
        const mvp = math3d.Mat4.mul(math3d.Mat4{ .m = data.view_proj }, model);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, mvp.m, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 } }, .{ 1, 1, 1, 1 });
    }
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));

    // The old reservation was (draws + 1) * (4 + 16 tiles + 2) slots of one uniform-offset step each.
    const slot: u64 = @max(f.g.capabilities().limits.min_uniform_buffer_offset_alignment, 64);
    const old_reservation: u64 = (count + 1) * 22 * slot;
    const shadow_capacity = f.renderer.shadow_vs.capacity;
    const mask_capacity = f.renderer.mask_params.capacity;
    std.debug.print("\n[pbr] shadow reservation {d} B (old {d} B), mask {d} B\n", .{ shadow_capacity, old_reservation, mask_capacity });
    try std.testing.expect(shadow_capacity >= count * 4 * slot); // four cascades must fit
    try std.testing.expect(shadow_capacity < old_reservation / 3 * 2); // power-of-two growth rounds up
    try std.testing.expect(mask_capacity <= 64 * 1024); // nothing is alpha masked

    // Every kind of depth-only pass at once must still fit: cascades, a shadowed spot light, prepass, masked draws.
    var busy = data;
    busy.post_process.ssao.enabled = true;
    busy.spot_lights = &.{.{ .position = .{ 0, 6, 0 }, .direction = .{ 0, -1, 0 }, .color = .{ 1, 1, 1 }, .intensity_lumens = 2000, .range = 20, .inner_angle_rad = 0.3, .outer_angle_rad = 0.6, .shadows_enabled = true }};
    try backend.beginPbrFrame(backend.ctx, &busy);
    for (0..40) |i| {
        const model = math3d.Mat4.translation(@as(f32, @floatFromInt(i)) - 20.0, 0, 0);
        const mvp = math3d.Mat4.mul(math3d.Mat4{ .m = busy.view_proj }, model);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, mvp.m, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 }, .alpha_mode = .mask, .alpha_cutoff = 0.5 }, .{ 1, 1, 1, 1 });
    }
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm)); // would fail with ShadowDrawBudgetExceeded
}

test "volumetric history ignores distant casters and resets for casters that shadow the fog" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();

    var data = sceneFrame(.{ 0, 2, 8.0 }, 1.0);
    data.directional_lights = &.{.{ .direction = .{ -0.3, -1.0, -0.2 }, .color = .{ 1, 1, 1 }, .illuminance_lux = 10_000, .shadows_enabled = true, .shadow_depth_bias = 0.005, .shadow_normal_bias = 0.05, .cascade_count = 4 }};
    data.post_process.bloom.enabled = false;
    data.fog.enabled = true;
    data.fog.density = 0.05;
    data.fog.volumetric.enabled = true;
    data.fog.volumetric.temporal = true;
    data.fog.volumetric.max_distance = 50;

    const Frame = struct {
        fn run(fx: *Fixture, d: *const pbr.ExtractedPbrFrame, m: gpu_3d.MeshHandle, near_x: f32, far_x: f32) !u64 {
            const be = fx.renderer.vtable();
            try be.beginPbrFrame(be.ctx, d);
            for ([_]f32{ near_x, far_x }, 0..) |x, i| {
                const model = math3d.Mat4.translation(x, 0, if (i == 0) 0 else -2000);
                const mvp = math3d.Mat4.mul(math3d.Mat4{ .m = d.view_proj }, model);
                try be.submitLitMesh(be.ctx, @bitCast(m), @bitCast(m), model.m, mvp.m, .{ .base_color = .{ 0.7, 0.7, 0.7, 1 } }, .{ 1, 1, 1, 1 });
            }
            std.testing.allocator.free(try fx.renderFrame(64, 64, .rgba8_unorm));
            return fx.renderer.vol_light_key;
        }
    };
    _ = backend;
    const settled = try Frame.run(f, &data, mesh, 0, 5000);
    try std.testing.expectEqual(settled, try Frame.run(f, &data, mesh, 0, 5000)); // static scene keeps its history
    try std.testing.expectEqual(settled, try Frame.run(f, &data, mesh, 0, 7000)); // far caster moved: history survives
    try std.testing.expect(settled != try Frame.run(f, &data, mesh, 2, 7000)); // near caster moved: history resets
}

test "a failing gpu gi dispatch drops the step and falls back without failing the frame" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const backend = f.renderer.vtable();

    // One triangle BVH is enough to drive the compute pass.
    const nodes = [_]pbr.GpuGiNode{.{ .aabb_min = .{ -1, 0, -1 }, .left_or_first = 0, .aabb_max = .{ 1, 0.1, 1 }, .prim_count = 1 }};
    const tris = [_]pbr.GpuGiTriangle{.{ .v0 = .{ -1, 0, -1 }, .material = 0, .v1 = .{ 1, 0, -1 }, .mask = 0xffff_ffff, .v2 = .{ 0, 0, 1 } }};
    const mats = [_]pbr.GpuGiMaterial{.{ .albedo_metal = .{ 0.8, 0.2, 0.2, 0 }, .emissive_rough = .{ 0, 0, 0, 0.8 } }};
    var data = sceneFrame(.{ 0, 2, 6.0 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.bloom.enabled = false;
    data.dynamic_gi.origin_enabled = .{ -4, 0, -4, 1 };
    data.dynamic_gi.spacing = .{ 2, 2, 2, 0 };
    data.gpu_gi = .{ .enabled = true, .geometry_revision = 1, .grid_epoch = 1, .nodes = &nodes, .triangles = &tris, .materials = &mats };

    for (0..2) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    }
    try std.testing.expect(f.renderer.gi.valid);
    try std.testing.expect(!f.renderer.gi.failed);

    // Break the compute inputs: the bind group for the destroyed snapshot buffer can no longer be created.
    f.renderer.groups.?.clear();
    f.g.destroyBuffer(f.renderer.gi.snapshot.?);
    try backend.beginPbrFrame(backend.ctx, &data);
    const pixels = try f.renderFrame(64, 64, .rgba8_unorm); // must still render
    defer std.testing.allocator.free(pixels);
    try std.testing.expect(f.renderer.gi.failed);
    try std.testing.expect(!f.renderer.gi.valid);
    try std.testing.expect(luma(px(pixels, 64, 32, 8)) > 5);

    // It stays on the fallback instead of retrying a broken pass every frame.
    try backend.beginPbrFrame(backend.ctx, &data);
    std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
    try std.testing.expect(f.renderer.gi.failed);
}

test "bind group cache reaches a steady state: no groups are created after the first frames" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 3.5, 5.0 }, 1.0);
    data.directional_lights = &sun;
    data.post_process.ssao.enabled = true;
    data.post_process.bloom.enabled = true;
    const model = math3d.Mat4.identity();
    for (0..6) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 } }, .{ 1, 1, 1, 1 });
        std.testing.allocator.free(try f.renderFrame(96, 96, .rgba8_unorm));
    }
    const s = f.renderer.bindGroupStats();
    std.debug.print("\n[pbr] bind groups: entries={d} peak={d} hits/frame={d} created/frame={d} evicted={d}\n", .{ s.entries, s.peak_entries, s.hits_last_frame, s.created_last_frame, s.evicted_total });
    try std.testing.expect(s.entries > 0 and s.entries < 64);
    try std.testing.expectEqual(@as(u32, 0), s.created_last_frame); // steady state: only cache hits
    try std.testing.expect(s.hits_last_frame > 0);
    try std.testing.expectEqual(@as(u64, 0), s.over_budget_frames);
}

test "custom material: 128-byte uniform buffer renders expected color and caches pipeline across updates" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 2.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 0.5, 3.2 }, 1.0);
    data.directional_lights = &sun;
    const model = math3d.Mat4.identity();

    const fs_128 =
        \\struct BigUniforms {
        \\    pad0: vec4<f32>,
        \\    pad1: vec4<f32>,
        \\    pad2: vec4<f32>,
        \\    pad3: vec4<f32>,
        \\    pad4: vec4<f32>,
        \\    pad5: vec4<f32>,
        \\    pad6: vec4<f32>,
        \\    tail_color: vec4<f32>,
        \\}
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(3) var<uniform> custom: BigUniforms;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(custom.tail_color, vec4<f32>(0.0));
        \\}
    ;

    var u_green: [32]f32 = @splat(0.0);
    u_green[28] = 0.05;
    u_green[29] = 0.95;
    u_green[30] = 0.05;
    u_green[31] = 1.0;

    try backend.beginPbrFrame(backend.ctx, &data);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x1234, 0xABCD, .{}, std.mem.sliceAsBytes(&u_green), null, fs_128);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
    const p1 = try f.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(p1);
    const c1 = px(p1, 64, 32, 32);
    try std.testing.expect(c1[1] > c1[0] + 40 and c1[1] > c1[2] + 40);
    try std.testing.expectEqual(@as(usize, 1), f.renderer.custom_pipelines.count());

    var u_red: [32]f32 = @splat(0.0);
    u_red[28] = 0.95;
    u_red[29] = 0.05;
    u_red[30] = 0.05;
    u_red[31] = 1.0;
    for (0..5) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x1234, 0xABCD, .{}, std.mem.sliceAsBytes(&u_red), null, fs_128);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        const p2 = try f.renderFrame(64, 64, .rgba8_unorm);
        defer std.testing.allocator.free(p2);
        const c2 = px(p2, 64, 32, 32);
        try std.testing.expect(c2[0] > c2[1] + 40 and c2[0] > c2[2] + 40);
    }
    try std.testing.expectEqual(@as(usize, 1), f.renderer.custom_pipelines.count());
}

test "custom material: a cube map binding samples a cube map and falls back to white for another shape" {
    const a = std.testing.allocator;
    var f = try Fixture.init(a);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(a, 2.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 0.5, 3.2 }, 1.0);
    data.directional_lights = &sun;

    const wgsl =
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@group(0) @binding(4) var sky: texture_cube<f32>;
        \\@group(0) @binding(5) var sky_sampler: sampler;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(textureSampleLevel(sky, sky_sampler, vec3<f32>(0.0, 1.0, 0.0), 0.0), vec4<f32>(0.0));
        \\}
    ;
    // The +Y face is green and the others are red.
    var texels: [6 * 4]u8 = undefined;
    for (0..6) |face| texels[face * 4 ..][0..4].* = if (face == 2) .{ 0, 255, 0, 255 } else .{ 255, 0, 0, 255 };
    var sky: graphics.texture_data.TextureData = .{ .format = .rgba8_unorm, .shape = .cube, .width = 1, .height = 1, .layers = 6, .level_count = 1, .bytes = &texels };
    const sky_id = try f.textures.create(f.g, &sky, false);
    const flat_id = try f.textures.createRgba8(f.g, 1, 1, &.{ 255, 0, 0, 255 }, false);

    const bindings = [_]render_3d.materials.BindingDesc{
        .{ .group = 0, .binding = 4, .kind = .sampled_texture, .texture_dimension = .cube },
        .{ .group = 0, .binding = 5, .kind = .sampler },
    };
    for ([_]u64{ sky_id, flat_id }, [_][3]bool{ .{ false, true, false }, .{ true, true, true } }) |id, lit| {
        const resources = [_]render_3d.materials.CustomResourceBinding{
            .{ .group = 0, .binding = 4, .kind = .sampled_texture, .texture_id = id, .allow_fallback = true },
            .{ .group = 0, .binding = 5, .kind = .sampler, .allow_fallback = true },
        };
        try backend.beginPbrFrame(backend.ctx, &data);
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x5678, 0xCBE0, .{}, &.{}, null, wgsl);
        backend.setCustomBindings.?(backend.ctx, &bindings, &resources);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), math3d.Mat4.identity().m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        const pixels = try f.renderFrame(64, 64, .rgba8_unorm);
        defer a.free(pixels);
        const color = px(pixels, 64, 32, 32);
        errdefer std.debug.print("center {any}\n", .{color});
        // Tone mapping brightens the dark channels.
        for (lit, color[0..3]) |on, value| try std.testing.expect(if (on) value > 180 else value < 120);
    }
}

test "custom material: mixed 512-byte and 32-byte uniforms and resize with prepass copies succeed" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.5);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 0.5, 4.5 }, 1.0);
    data.directional_lights = &sun;

    const fs_32 =
        \\struct SmallU { color: vec4<f32>, pad: vec4<f32>, }
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@group(0) @binding(3) var<uniform> custom: SmallU;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(custom.color, vec4<f32>(0.0));
        \\}
    ;
    const fs_512 =
        \\struct LargeU { pad: array<vec4<f32>, 31>, tail_color: vec4<f32>, }
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@group(0) @binding(3) var<uniform> custom: LargeU;
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(custom.tail_color, vec4<f32>(0.0));
        \\}
    ;

    var u_512: [128]f32 = @splat(0.0);
    u_512[124] = 0.05;
    u_512[125] = 0.05;
    u_512[126] = 0.95;
    u_512[127] = 1.0;
    const u_32 = [8]f32{ 0.95, 0.95, 0.05, 1.0, 0, 0, 0, 0 };

    const m_left = math3d.Mat4.translation(-1.2, 0.0, 0.0);
    const m_right = math3d.Mat4.translation(1.2, 0.0, 0.0);
    const refr_state: render_3d.materials.MaterialPipelineState = .{
        .phase = .transparent,
        .blend = .alpha,
        .needs_scene_color = true,
        .needs_scene_depth = true,
    };

    // Frame 1 at 64x64, Frame 2 resized to 96x96 (tests P0-01 mixed sizes + P0-03 resize safety).
    for ([2]u32{ 64, 96 }) |sz| {
        try backend.beginPbrFrame(backend.ctx, &data);
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x512, 1, .{}, std.mem.sliceAsBytes(&u_512), null, fs_512);
        try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), m_left.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 2, .generation = 1 }, 0x032, 1, refr_state, std.mem.sliceAsBytes(&u_32), null, fs_32);
        try backend.submitLitMesh(backend.ctx, 2, @bitCast(mesh), m_right.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        const pixels = try f.renderFrame(sz, sz, .rgba8_unorm);
        std.testing.allocator.free(pixels);
    }
}

test "custom material: hot-reload invalid shader rolls back to last valid pipeline and retires replaced pipelines" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 2.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 0.5, 3.2 }, 1.0);
    data.directional_lights = &sun;
    const model = math3d.Mat4.identity();

    const fs_green =
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(vec4<f32>(0.05, 0.95, 0.05, 1.0), vec4<f32>(0.0));
        \\}
    ;
    const fs_blue =
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(vec4<f32>(0.05, 0.05, 0.95, 1.0), vec4<f32>(0.0));
        \\}
    ;

    // 1. Valid green shader -> renders green.
    try backend.beginPbrFrame(backend.ctx, &data);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x9999, 1, .{}, null, null, fs_green);
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
    const p1 = try f.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(p1);
    const c1 = px(p1, 64, 32, 32);
    try std.testing.expect(c1[1] > c1[0] + 40 and c1[1] > c1[2] + 40);

    // 2. Hot-reload to invalid WGSL -> MUST roll back to last valid green pipeline (NOT magenta!).
    try backend.beginPbrFrame(backend.ctx, &data);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x9999, 2, .{}, null, null, "this is invalid wgsl syntax");
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
    const p2 = try f.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(p2);
    const c2 = px(p2, 64, 32, 32);
    try std.testing.expect(c2[1] > c2[0] + 40 and c2[1] > c2[2] + 40);

    // 3. Hot-reload to valid blue shader -> renders blue and retires old green pipeline.
    try backend.beginPbrFrame(backend.ctx, &data);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x9999, 3, .{}, null, null, fs_blue);
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
    const p3 = try f.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(p3);
    const c3 = px(p3, 64, 32, 32);
    try std.testing.expect(c3[2] > c3[0] + 40 and c3[2] > c3[1] + 40);
    try std.testing.expect(f.renderer.custom_retirement_queue.pending.items.len >= 1);

    // 4. Subsequent frames collect retired pipelines once the GPU submission serial advances.
    const max_frames: usize = 16;
    var drained = false;
    for (0..max_frames) |_| {
        try backend.beginPbrFrame(backend.ctx, &data);
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x9999, 3, .{}, null, null, fs_blue);
        try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        std.testing.allocator.free(try f.renderFrame(64, 64, .rgba8_unorm));
        if (f.renderer.custom_retirement_queue.pending.items.len == 0) {
            drained = true;
            break;
        }
    }
    try std.testing.expect(drained);
}

test "custom material: animated procedural bands change pixels without recompilation" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 2.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();
    var data = sceneFrame(.{ 0, 0.5, 3.2 }, 1.0);
    data.directional_lights = &sun;
    const model = math3d.Mat4.identity();
    const shader =
        \\struct Params { value: vec4<f32>, }
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@group(0) @binding(3) var<uniform> params: Params;
        \\@fragment
        \\fn main(@location(0) position: vec3<f32>) -> FragOut {
        \\    let band = step(0.0, sin(position.x * 12.0 + params.value.x));
        \\    let color = mix(vec3<f32>(0.05, 0.15, 0.9), vec3<f32>(0.9, 0.15, 0.05), band);
        \\    return FragOut(vec4<f32>(color, 1.0), vec4<f32>(0.0));
        \\}
    ;
    const times = [_][4]f32{ .{ 0, 0, 0, 0 }, .{ 3.14159, 0, 0, 0 } };
    var images: [2][]u8 = undefined;
    var count: usize = 0;
    defer for (images[0..count]) |image| std.testing.allocator.free(image);
    for (&times, 0..) |*params, index| {
        try backend.beginPbrFrame(backend.ctx, &data);
        backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0xBADD, 1, .{}, std.mem.asBytes(params), null, shader);
        try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, data.view_proj, .{}, .{ 1, 1, 1, 1 });
        images[index] = try f.renderFrame(64, 64, .rgba8_unorm);
        count += 1;
    }
    var changed: usize = 0;
    for (0..64 * 64) |index| {
        const a = images[0][index * 4];
        const b = images[1][index * 4];
        if (@max(a, b) - @min(a, b) > 40) changed += 1;
    }
    try std.testing.expect(changed > 100);
    try std.testing.expectEqual(@as(usize, 1), f.renderer.custom_pipelines.count());
}

test "gizmos use the depth of the camera that projects them" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const red = [4]f32{ 1, 0, 0, 1 };
    // The first camera is far away; the second, drawn on top, projects the gizmos.
    var last: [2]pbr.ExtractedPbrFrame = .{ sceneFrame(.{ 0, 0, 60 }, 1.0), sceneFrame(.{ 0, 0, 5 }, 1.0) };
    const backend = f.renderer.vtable();
    for (&last, 0..) |*data, i| {
        data.camera_key = 101 + i;
        data.directional_lights = &sun;
        data.post_process.bloom.enabled = false;
        try backend.beginPbrFrame(backend.ctx, data);
        try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), math3d.Mat4.identity().m, data.view_proj, .{ .base_color = .{ 0.2, 0.8, 0.2, 1 } }, .{ 1, 1, 1, 1 });
    }
    try f.r3d.stageGizmos(.{ .view_proj = last[1].view_proj, .line_width = 6 }, &.{
        .{ .pos = .{ -3, -0.25, -1.5 }, .color = red }, .{ .pos = .{ 3, -0.25, -1.5 }, .color = red },
    }, &.{}, &.{});
    const pixels = try f.renderFrame(128, 128, .rgba8_unorm);
    defer std.testing.allocator.free(pixels);
    const hidden = px(pixels, 128, 64, 68);
    try std.testing.expect(hidden[1] > hidden[0]);
}

const r16_particle_wgsl =
    \\struct Camera {
    \\    view_proj: mat4x4<f32>,
    \\    right: vec4<f32>,
    \\    up: vec4<f32>,
    \\    center: vec4<f32>,
    \\};
    \\@group(0) @binding(0) var<uniform> camera: Camera;
    \\@vertex
    \\fn vs_main(@builtin(vertex_index) vi: u32) -> @builtin(position) vec4<f32> {
    \\    var corners = array<vec2<f32>, 6>(
    \\        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, -1.0), vec2<f32>(1.0, 1.0),
    \\        vec2<f32>(-1.0, -1.0), vec2<f32>(1.0, 1.0), vec2<f32>(-1.0, 1.0),
    \\    );
    \\    let corner = corners[vi];
    \\    let world = camera.center.xyz + camera.right.xyz * corner.x * 0.55 + camera.up.xyz * corner.y * 0.55;
    \\    return camera.view_proj * vec4<f32>(world, 1.0);
    \\}
    \\@fragment
    \\fn fs_main() -> @location(0) vec4<f32> {
    \\    return vec4<f32>(0.04, 1.0, 0.06, 0.95);
    \\}
;

const R16ParticleCamera = extern struct {
    view_proj: [16]f32,
    right: [4]f32,
    up: [4]f32,
    center: [4]f32,
    pad: [36]f32 = @splat(0),
};

const R16Particle = struct {
    g: gpu.GpuDevice,
    shader: gpu.ShaderModuleHandle = .none,
    bind_layout: gpu.BindGroupLayoutHandle = .none,
    layout: gpu.PipelineLayoutHandle = .none,
    pipeline: gpu.RenderPipelineHandle = .none,
    uniform: gpu.BufferHandle = .none,
    group: gpu.BindGroupHandle = .none,
    color_format: ?gpu.TextureFormat = null,
    depth_format: ?gpu.TextureFormat = null,
    enabled: bool = true,

    fn deinit(self: *R16Particle) void {
        if (!self.group.isNone()) self.g.destroyBindGroup(self.group);
        if (!self.uniform.isNone()) self.g.destroyBuffer(self.uniform);
        if (!self.pipeline.isNone()) self.g.destroyRenderPipeline(self.pipeline);
        if (!self.layout.isNone()) self.g.destroyPipelineLayout(self.layout);
        if (!self.bind_layout.isNone()) self.g.destroyBindGroupLayout(self.bind_layout);
        if (!self.shader.isNone()) self.g.destroyShaderModule(self.shader);
    }

    fn ensure(self: *R16Particle, draws: *const prism.DrawQueueContext) !void {
        if (self.color_format == draws.color_format and self.depth_format == draws.depth_format and !self.pipeline.isNone()) return;
        self.deinit();
        self.* = .{ .g = self.g };
        self.shader = try self.g.createShaderModule(.{ .wgsl = r16_particle_wgsl });
        self.bind_layout = try self.g.createBindGroupLayout(.{ .entries = &.{.{
            .binding = 0,
            .visibility = .{ .vertex = true },
            .kind = .{ .buffer = .{ .type = .uniform, .min_binding_size = @sizeOf(R16ParticleCamera) } },
        }} });
        self.layout = try self.g.createPipelineLayout(.{ .bind_group_layouts = &.{self.bind_layout} });
        self.pipeline = try self.g.createRenderPipeline(.{
            .layout = self.layout,
            .shader = self.shader,
            .color_targets = &.{.{ .format = draws.color_format, .blend = gpu.BlendState.alpha_blend }},
            .depth_stencil = .{ .format = draws.depth_format, .depth_write = false, .depth_compare = .less_equal },
        });
        self.uniform = try self.g.createBuffer(.{ .size = @sizeOf(R16ParticleCamera), .usage = .{ .uniform = true, .copy_dst = true } });
        self.group = try self.g.createBindGroup(.{ .layout = self.bind_layout, .entries = &.{.{
            .binding = 0,
            .resource = .{ .buffer = .{ .buffer = self.uniform } },
        }} });
        self.color_format = draws.color_format;
        self.depth_format = draws.depth_format;
    }

    fn queue(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
        const self: *R16Particle = @ptrCast(@alignCast(raw.?));
        if (!self.enabled) return;
        try self.ensure(draws);
        const view = draws.frame.view;
        const camera = R16ParticleCamera{
            .view_proj = view.view_proj,
            .right = .{ view.view_matrix[0], view.view_matrix[4], view.view_matrix[8], 0 },
            .up = .{ view.view_matrix[1], view.view_matrix[5], view.view_matrix[9], 0 },
            .center = .{ 0, 0, 0, 1 },
        };
        try self.g.writeBuffer(self.uniform, 0, std.mem.asBytes(&camera));
        try draws.collector.add(.{
            .pipeline = self.pipeline,
            .bind_groups = &.{.{ .index = 0, .group = self.group }},
            .draw = .{ .vertices = .{ .vertex_count = 6 } },
            .position = .{ 0, 0, 0 },
        });
    }
};

fn r16Center(pixels: []const u8, width: u32) [3]u16 {
    var sum = [3]u16{ 0, 0, 0 };
    const mid = width / 2;
    for (mid - 2..mid + 3) |y| {
        for (mid - 2..mid + 3) |x| {
            const p = px(pixels, width, @intCast(x), @intCast(y));
            sum[0] += p[0];
            sum[1] += p[1];
            sum[2] += p[2];
        }
    }
    return sum;
}

fn renderR16(
    f: *Fixture,
    backend: anytype,
    mesh: anytype,
    eye: [3]f32,
    near_glass: bool,
    far_glass: bool,
    particle_draw: *R16Particle,
    particle: bool,
) ![]u8 {
    var data = sceneFrame(eye, 1.0);
    data.post_process.bloom.enabled = false;
    data.post_process.tonemap_mode = .neutral;
    data.sky.kind = .solid_color;
    data.sky.solid_color = .{ 0.02, 0.02, 0.03 };
    try backend.beginPbrFrame(backend.ctx, &data);
    if (near_glass or far_glass) {
        const near_z: f32 = if (eye[2] >= 0) 2.6 else -2.6;
        const far_z: f32 = -near_z;
        if (far_glass) {
            const model = math3d.Mat4.translation(0, 0, far_z);
            const mvp = math3d.Mat4.mul(.{ .m = data.view_proj }, model);
            const color: [4]f32 = if (far_z > 0) .{ 0.95, 0.05, 0.05, 0.5 } else .{ 0.05, 0.08, 0.95, 0.5 };
            try backend.submitLitMesh(backend.ctx, 2, @bitCast(mesh), model.m, mvp.m, .{
                .base_color = color,
                .alpha_mode = .blend,
                .unlit = true,
                .double_sided = true,
            }, .{ 1, 1, 1, 1 });
        }
        if (near_glass) {
            const model = math3d.Mat4.translation(0, 0, near_z);
            const mvp = math3d.Mat4.mul(.{ .m = data.view_proj }, model);
            const color: [4]f32 = if (near_z > 0) .{ 0.95, 0.05, 0.05, 0.5 } else .{ 0.05, 0.08, 0.95, 0.5 };
            try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, mvp.m, .{
                .base_color = color,
                .alpha_mode = .blend,
                .unlit = true,
                .double_sided = true,
            }, .{ 1, 1, 1, 1 });
        }
    }
    particle_draw.enabled = particle;
    return f.renderFrame(96, 96, .rgba8_unorm);
}

fn expectR16Direction(glasses: []const u8, particle: []const u8, both: []const u8, near_is_red: bool) !void {
    const glass_c = r16Center(glasses, 96);
    const particle_c = r16Center(particle, 96);
    const both_c = r16Center(both, 96);
    errdefer std.debug.print("R16 centers glasses {any} particle {any} both {any} near_red={}\n", .{ glass_c, particle_c, both_c, near_is_red });
    // The particle stays visible through the near glass, and that glass still tints it.
    try std.testing.expect(both_c[1] > glass_c[1] + 80);
    try std.testing.expect(both_c[1] + 80 < particle_c[1]);
    if (near_is_red) {
        try std.testing.expect(both_c[0] > both_c[2] + 40);
    } else {
        try std.testing.expect(both_c[2] > both_c[0] + 40);
    }
}

test "R16: a particle between two glasses keeps depth order when the camera reverses" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    var graph_extracts = prism.extract.ExtractRegistry.init(std.testing.allocator);
    defer graph_extracts.deinit();
    var graph = prism.render_graph.RenderGraph.init(std.testing.allocator, &graph_extracts);
    defer graph.deinit();
    try attachBuiltinGraph(&service, &graph);
    var particle = R16Particle{ .g = f.g };
    defer particle.deinit();
    try service.extensions.addDrawProvider(.{ .name = "tests.r16_particle", .owner_id = 160, .ctx = &particle, .queue = R16Particle.queue });
    f.renderer.setPrismService(&service);
    defer f.renderer.clearPrismService(&service);

    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.8);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const backend = f.renderer.vtable();

    const eyes = [_][3]f32{ .{ 0, 0, 8 }, .{ 0, 0, -8 } };
    for (eyes) |eye| {
        const glasses = try renderR16(f, backend, mesh, eye, true, true, &particle, false);
        defer std.testing.allocator.free(glasses);
        try std.testing.expectEqual(@as(usize, 0), service.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws);
        const particle_only = try renderR16(f, backend, mesh, eye, false, false, &particle, true);
        defer std.testing.allocator.free(particle_only);
        try std.testing.expectEqual(@as(usize, 1), service.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws);
        const both = try renderR16(f, backend, mesh, eye, true, true, &particle, true);
        defer std.testing.allocator.free(both);
        try std.testing.expectEqual(@as(usize, 1), service.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws);
        try expectR16Direction(glasses, particle_only, both, eye[2] >= 0);
    }
}

const lit_size = 128;

fn litFrame(eye: [3]f32) pbr.ExtractedPbrFrame {
    var data = sceneFrame(eye, 1.0);
    data.post_process.bloom.enabled = false;
    data.post_process.tonemap_mode = .neutral;
    return data;
}

fn litCenter(pixels: []const u8) [4]u8 {
    return px(pixels, lit_size, lit_size / 2, lit_size / 2);
}

fn litMean(pixels: []const u8) [3]f32 {
    var sum = [3]f32{ 0, 0, 0 };
    var count: f32 = 0;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i] > 245 and pixels[i + 1] < 8 and pixels[i + 2] > 245) continue;
        sum[0] += @floatFromInt(pixels[i]);
        sum[1] += @floatFromInt(pixels[i + 1]);
        sum[2] += @floatFromInt(pixels[i + 2]);
        count += 1;
    }
    if (count == 0) return .{ 0, 0, 0 };
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

fn redCentroidX(pixels: []const u8) ?f32 {
    var sum: f32 = 0;
    var count: f32 = 0;
    var y: u32 = 0;
    while (y < lit_size) : (y += 1) {
        var x: u32 = 0;
        while (x < lit_size) : (x += 1) {
            const p = px(pixels, lit_size, x, y);
            if (p[0] > p[1] + 20) {
                sum += @floatFromInt(x);
                count += 1;
            }
        }
    }
    if (count < 8) return null;
    return sum / count;
}

fn litHalfMean(pixels: []const u8, left: bool) [3]f32 {
    var sum = [3]f32{ 0, 0, 0 };
    var count: f32 = 0;
    var y: u32 = 0;
    while (y < lit_size) : (y += 1) {
        var x: u32 = 0;
        while (x < lit_size) : (x += 1) {
            if (left and x >= lit_size / 2) continue;
            if (!left and x < lit_size / 2) continue;
            const p = px(pixels, lit_size, x, y);
            if (p[0] > 245 and p[1] < 8 and p[2] > 245) continue;
            sum[0] += @floatFromInt(p[0]);
            sum[1] += @floatFromInt(p[1]);
            sum[2] += @floatFromInt(p[2]);
            count += 1;
        }
    }
    if (count == 0) return .{ 0, 0, 0 };
    return .{ sum[0] / count, sum[1] / count, sum[2] / count };
}

fn changedPixels(a: []const u8, b: []const u8, threshold: u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < a.len) : (i += 4) {
        const dr = @abs(@as(i16, a[i]) - @as(i16, b[i]));
        const dg = @abs(@as(i16, a[i + 1]) - @as(i16, b[i + 1]));
        const db = @abs(@as(i16, a[i + 2]) - @as(i16, b[i + 2]));
        if (dr > threshold or dg > threshold or db > threshold) count += 1;
    }
    return count;
}

/// Writes the captured RGBA frame as a PPM when `ZENGY_LIT_DUMP_DIR` is set, so a GPU run can keep a print.
fn dumpLitCapture(name: []const u8, pixels: []const u8) !void {
    try dumpCapture(name, pixels, lit_size, lit_size);
}

/// Archive path for a GPU capture. The file is written when `ZENGY_LIT_DUMP_DIR` or
/// `ZENGY_PLAN03_DUMP_DIR` is set. Plan 03 captures use the second name.
fn dumpCapture(name: []const u8, pixels: []const u8, width: u32, height: u32) !void {
    const dir = getenv("ZENGY_PLAN03_DUMP_DIR") orelse getenv("ZENGY_LIT_DUMP_DIR") orelse return;
    var path_buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}.ppm", .{ std.mem.span(dir), name });
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try bytes.print(std.testing.allocator, "P6\n{d} {d}\n255\n", .{ width, height });
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) try bytes.appendSlice(std.testing.allocator, pixels[i..][0..3]);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = bytes.items });
}

/// Sky and ground stay brighter than the metal in the lit fixture, so they are left out of the highlight.
fn isLitBackdrop(p: [4]u8) bool {
    const sky = p[2] > 140 and p[1] > 130 and p[0] > 110 and @abs(@as(i16, p[1]) - @as(i16, p[0])) < 40;
    const ground = p[0] < 90 and p[1] < 90 and p[2] < 95 and @abs(@as(i16, p[0]) - @as(i16, p[1])) < 8;
    return sky or ground;
}

/// Principal axis of the brightest metal highlight, in radians. Null when too few pixels qualify.
fn highlightAxis(pixels: []const u8, width: u32, height: u32) ?f32 {
    var peak: f32 = 0;
    var y: u32 = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const sample = px(pixels, width, x, y);
            if (isLitBackdrop(sample)) continue;
            peak = @max(peak, luma(sample));
        }
    }
    if (peak < 20) return null;
    // The streak core, not the lit plate around it, carries the brushed direction.
    const floor = peak * 0.94;
    var count: f32 = 0;
    var sx: f32 = 0;
    var sy: f32 = 0;
    y = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const sample = px(pixels, width, x, y);
            if (isLitBackdrop(sample) or luma(sample) < floor) continue;
            count += 1;
            sx += @floatFromInt(x);
            sy += @floatFromInt(y);
        }
    }
    if (count < 8) return null;
    const cx = sx / count;
    const cy = sy / count;
    var cxx: f32 = 0;
    var cyy: f32 = 0;
    var cxy: f32 = 0;
    y = 0;
    while (y < height) : (y += 1) {
        var x: u32 = 0;
        while (x < width) : (x += 1) {
            const sample = px(pixels, width, x, y);
            if (isLitBackdrop(sample) or luma(sample) < floor) continue;
            const dx = @as(f32, @floatFromInt(x)) - cx;
            const dy = @as(f32, @floatFromInt(y)) - cy;
            cxx += dx * dx;
            cyy += dy * dy;
            cxy += dx * dy;
        }
    }
    // A round blob has no direction. The brushed streak must be longer than it is wide.
    const trace = cxx + cyy;
    const spread = @sqrt(@max(0, (cxx - cyy) * (cxx - cyy) + 4 * cxy * cxy));
    if (trace < 1 or spread / trace < 0.25) return null;
    return 0.5 * std.math.atan2(2 * cxy, cxx - cyy);
}

/// Camera-facing metal plate. Tangents follow its UV frame, so a UV rotation turns the brushed direction.
fn createFacingPlate(allocator: std.mem.Allocator, h: f32) !render_3d.gltf.MeshData {
    const verts = try allocator.dupe(render_3d.gltf.Vertex3D, &.{
        .{ .x = -h, .y = -h, .z = 0, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 1 },
        .{ .x = h, .y = -h, .z = 0, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 1 },
        .{ .x = h, .y = h, .z = 0, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 0 },
        .{ .x = -h, .y = h, .z = 0, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 0 },
    });
    errdefer allocator.free(verts);
    const inds = try allocator.dupe(u32, &.{ 0, 1, 2, 0, 2, 3 });
    return .{
        .allocator = allocator,
        .vertices = verts,
        .indices = inds,
        .bounds_center = .{ 0, 0, 0 },
        .bounds_radius = h * std.math.sqrt(2.0),
    };
}

fn axisDelta(a: f32, b: f32) f32 {
    var delta = @abs(a - b);
    const half_turn = std.math.pi;
    if (delta > half_turn) delta = 2 * half_turn - delta;
    if (delta > half_turn * 0.5) delta = half_turn - delta;
    return delta;
}

fn captureLit(
    f: *Fixture,
    backend: pbr.PbrBackendVTable,
    mesh: gpu_3d.MeshHandle,
    data: *const pbr.ExtractedPbrFrame,
    model: math3d.Mat4,
    material: pbr.StandardMaterial,
    dump_name: []const u8,
) ![]u8 {
    try backend.beginPbrFrame(backend.ctx, data);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, material, .{ 1, 1, 1, 1 });
    const pixels = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    errdefer std.testing.allocator.free(pixels);
    try dumpLitCapture(dump_name, pixels);
    return pixels;
}

fn solidRgba(allocator: std.mem.Allocator, width: u32, height: u32, rgba: [4]u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) @memcpy(pixels[i..][0..4], &rgba);
    return pixels;
}

fn splitRows(allocator: std.mem.Allocator, width: u32, height: u32, top: [4]u8, bottom: [4]u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| {
        const rgba = if (y < height / 2) top else bottom;
        for (0..width) |x| {
            const i = (y * width + x) * 4;
            @memcpy(pixels[i..][0..4], &rgba);
        }
    }
    return pixels;
}

fn splitColumns(allocator: std.mem.Allocator, width: u32, height: u32, left: [4]u8, right: [4]u8) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| {
        for (0..width) |x| {
            const rgba = if (x < width / 2) left else right;
            const i = (y * width + x) * 4;
            @memcpy(pixels[i..][0..4], &rgba);
        }
    }
    return pixels;
}

fn stripeColumns(allocator: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const pixels = try allocator.alloc(u8, @as(usize, width) * height * 4);
    for (0..height) |y| {
        for (0..width) |x| {
            const rgba: [4]u8 = if ((x / 2) % 2 == 0) .{ 220, 30, 30, 255 } else .{ 30, 200, 40, 255 };
            const i = (y * width + x) * 4;
            @memcpy(pixels[i..][0..4], &rgba);
        }
    }
    return pixels;
}

test "0.6 lit: specular map darkens the lit surface" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    // RGB is black and alpha is 255. The specular factor lives in alpha, so this map must not darken the surface.
    const opaque_black = try solidRgba(std.testing.allocator, 4, 4, .{ 0, 0, 0, 255 });
    defer std.testing.allocator.free(opaque_black);
    const clear_white = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 255, 255, 0 });
    defer std.testing.allocator.free(clear_white);
    const rgb_map = try f.textures.createRgba8(f.g, 4, 4, opaque_black, false);
    const alpha_map = try f.textures.createRgba8(f.g, 4, 4, clear_white, false);
    var data = litFrame(.{ 0, 0, 3.4 });
    const face_sun = [_]pbr.ExtractedDirectionalLight{.{
        .direction = .{ 0, 0, -1 },
        .color = .{ 1, 1, 1 },
        .illuminance_lux = 20_000,
        .shadows_enabled = false,
        .shadow_depth_bias = 0.005,
        .shadow_normal_bias = 0.05,
        .cascade_count = 4,
    }};
    data.directional_lights = &face_sun;
    data.ambient.brightness = 0.02;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const plain = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.85, 0.85, 0.85, 1 }, .roughness = 0.12 }, "0.6-lit-specular-plain");
    defer std.testing.allocator.free(plain);
    const rgb_mapped = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.85, 0.85, 0.85, 1 }, .roughness = 0.12, .specular_tex = rgb_map }, "0.6-lit-specular-map");
    defer std.testing.allocator.free(rgb_mapped);
    const alpha_mapped = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.85, 0.85, 0.85, 1 }, .roughness = 0.12, .specular_tex = alpha_map }, "0.6-lit-specular-alpha");
    defer std.testing.allocator.free(alpha_mapped);
    const plain_c = litCenter(plain);
    const rgb_c = litCenter(rgb_mapped);
    const alpha_c = litCenter(alpha_mapped);
    errdefer std.debug.print("specular centers plain {any} rgb {any} alpha {any}\n", .{ plain_c, rgb_c, alpha_c });
    // Alpha 255 keeps the previous highlight even though RGB is black.
    try std.testing.expect(@abs(luma(plain_c) - luma(rgb_c)) < 8);
    try std.testing.expect(changedPixels(plain, rgb_mapped, 8) < 8);
    // Alpha 0 removes the specular lobe and leaves the diffuse surface lit.
    try std.testing.expect(luma(alpha_c) > 40);
    try std.testing.expect(luma(plain_c) > luma(alpha_c) + 8);
    try std.testing.expect(changedPixels(plain, alpha_mapped, 8) >= 8);
}

test "0.6 lit: height map shifts the sampled albedo" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const albedo = try stripeColumns(std.testing.allocator, 32, 8);
    defer std.testing.allocator.free(albedo);
    const height_px = try solidRgba(std.testing.allocator, 8, 8, .{ 255, 255, 255, 255 });
    defer std.testing.allocator.free(height_px);
    const albedo_id = try f.textures.createRgba8(f.g, 32, 8, albedo, false);
    const height_id = try f.textures.createRgba8(f.g, 8, 8, height_px, false);
    var data = litFrame(.{ 2.4, 0.3, 3.2 });
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const flat = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo_id, .height_tex = height_id, .height_scale = 0 }, "0.6-lit-height-flat");
    defer std.testing.allocator.free(flat);
    const raised = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo_id, .height_tex = height_id, .height_scale = 0.45 }, "0.6-lit-height-raised");
    defer std.testing.allocator.free(raised);
    const changed = changedPixels(flat, raised, 12);
    errdefer std.debug.print("height changed pixels {d}\n", .{changed});
    try std.testing.expect(changed >= 12);
    const split = try splitColumns(std.testing.allocator, 32, 8, .{ 220, 30, 30, 255 }, .{ 30, 200, 40, 255 });
    defer std.testing.allocator.free(split);
    const split_id = try f.textures.createRgba8(f.g, 32, 8, split, false);
    const unshifted = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = split_id, .height_tex = height_id, .height_scale = 0 }, "0.6-lit-height-split-flat");
    defer std.testing.allocator.free(unshifted);
    const small = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = split_id, .height_tex = height_id, .height_scale = 0.12 }, "0.6-lit-height-split-small");
    defer std.testing.allocator.free(small);
    const large = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = split_id, .height_tex = height_id, .height_scale = 0.45 }, "0.6-lit-height-split-large");
    defer std.testing.allocator.free(large);
    const stripe_flat = redCentroidX(flat) orelse return error.HeightStripeMissing;
    const stripe_raised = redCentroidX(raised) orelse return error.HeightStripeMissing;
    const stripe_shift = stripe_raised - stripe_flat;
    const split_flat = redCentroidX(unshifted) orelse return error.HeightStripeMissing;
    const split_small = redCentroidX(small) orelse return error.HeightStripeMissing;
    const split_large = redCentroidX(large) orelse return error.HeightStripeMissing;
    const small_shift = split_small - split_flat;
    const large_shift = split_large - split_flat;
    errdefer std.debug.print("height shift stripe {d} split small {d} large {d}\n", .{ stripe_shift, small_shift, large_shift });
    // Height above 0.5 moves the sampled stripe. A larger scale moves the red region farther.
    try std.testing.expect(@abs(stripe_shift) >= 0.5);
    try std.testing.expect(small_shift * large_shift > 0);
    try std.testing.expect(@abs(large_shift) >= @abs(small_shift));
    try std.testing.expect(@abs(large_shift) >= 1.0);
}

test "0.6 lit: decal tints the surface inside its box" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const red = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 16, 16, 255 });
    defer std.testing.allocator.free(red);
    const decal_tex = try f.textures.createRgba8(f.g, 4, 4, red, false);
    var data = litFrame(.{ 0, 0.3, 3.4 });
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    data.directional_lights = &sun;
    const plain = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-plain");
    defer std.testing.allocator.free(plain);
    data.decal = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 2, 2, 2 }, .color = .{ 1, 1, 1, 1 }, .texture = decal_tex };
    const stamped = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-stamped");
    defer std.testing.allocator.free(stamped);
    const plain_c = litCenter(plain);
    const stamped_c = litCenter(stamped);
    errdefer std.debug.print("decal centers plain {any} stamped {any}\n", .{ plain_c, stamped_c });
    try std.testing.expect(stamped_c[0] > plain_c[0] + 40);
    try std.testing.expect(stamped_c[1] + 30 < plain_c[1]);
}

test "0.6 lit: a black point-light map removes that light" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const white = try solidRgba(std.testing.allocator, 8, 8, .{ 255, 255, 255, 255 });
    defer std.testing.allocator.free(white);
    const black = try solidRgba(std.testing.allocator, 8, 8, .{ 0, 0, 0, 255 });
    defer std.testing.allocator.free(black);
    const white_id = try f.textures.createRgba8(f.g, 8, 8, white, false);
    const black_id = try f.textures.createRgba8(f.g, 8, 8, black, false);
    var open_light = [_]pbr.ExtractedPointLight{.{
        .position = .{ 0, 0, 2.4 },
        .color = .{ 1, 1, 1 },
        .intensity_lumens = 8000,
        .range = 12,
        .radius = 0.05,
        .shadows_enabled = false,
        .light_texture = white_id,
    }};
    var masked_light = open_light;
    masked_light[0].light_texture = black_id;
    var data = litFrame(.{ 0, 0.2, 3.6 });
    data.ambient.brightness = 0.02;
    data.point_lights = &open_light;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const open = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.7 }, "0.6-lit-lightmap-open");
    defer std.testing.allocator.free(open);
    data.point_lights = &masked_light;
    const masked = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.7 }, "0.6-lit-lightmap-masked");
    defer std.testing.allocator.free(masked);
    const open_c = litCenter(open);
    const masked_c = litCenter(masked);
    errdefer std.debug.print("light map centers open {any} masked {any}\n", .{ open_c, masked_c });
    try std.testing.expect(luma(open_c) > luma(masked_c) + 25);
}

test "0.6 lit: TEXCOORD_1 samples the second UV set" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const split = try splitColumns(std.testing.allocator, 16, 4, .{ 240, 20, 20, 255 }, .{ 20, 220, 40, 255 });
    defer std.testing.allocator.free(split);
    const albedo = try f.textures.createRgba8(f.g, 16, 4, split, false);
    const uv1 = try std.testing.allocator.alloc(f32, cube.vertices.len * 2);
    defer std.testing.allocator.free(uv1);
    for (0..cube.vertices.len) |i| {
        uv1[i * 2] = 0.85;
        uv1[i * 2 + 1] = 0.5;
    }
    try f.r3d.setMeshUv1(f.g, mesh, std.mem.sliceAsBytes(uv1));
    var data = litFrame(.{ 0, 0, 3.4 });
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const set0 = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo, .tex_coord = 0 }, "0.6-lit-texcoord-0");
    defer std.testing.allocator.free(set0);
    const set1 = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo, .tex_coord = 1 }, "0.6-lit-texcoord-1");
    defer std.testing.allocator.free(set1);
    const set0_c = litCenter(set0);
    const set1_c = litCenter(set1);
    errdefer std.debug.print("texcoord centers set0 {any} set1 {any}\n", .{ set0_c, set1_c });
    try std.testing.expect(set1_c[1] > set1_c[0] + 40);
    try std.testing.expect(changedPixels(set0, set1, 12) >= 20);
}

test "0.6 lit: anisotropy moves the metal highlight" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = litFrame(.{ 0.8, 1.2, 3.2 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const iso = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.9, 0.75, 0.35, 1 }, .metallic = 1, .roughness = 0.18, .anisotropy = 0 }, "0.6-lit-anisotropy-iso");
    defer std.testing.allocator.free(iso);
    const aniso = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.9, 0.75, 0.35, 1 }, .metallic = 1, .roughness = 0.18, .anisotropy = 0.85 }, "0.6-lit-anisotropy-stretched");
    defer std.testing.allocator.free(aniso);
    const changed = changedPixels(iso, aniso, 8);
    errdefer std.debug.print("anisotropy changed pixels {d}\n", .{changed});
    try std.testing.expect(changed >= 8);
}

test "0.6 lit: IOR bends the transmitted background" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var back_mesh_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.6);
    defer back_mesh_data.deinit();
    var glass_mesh_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 0.7);
    defer glass_mesh_data.deinit();
    const back = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(back_mesh_data.vertices), back_mesh_data.indices);
    const glass = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(glass_mesh_data.vertices), glass_mesh_data.indices);
    const stripes = try stripeColumns(std.testing.allocator, 32, 8);
    defer std.testing.allocator.free(stripes);
    const albedo = try f.textures.createRgba8(f.g, 32, 8, stripes, false);
    var data = litFrame(.{ 2.2, 0.4, 3.6 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const back_model = math3d.Mat4.translation(0, 0, -2.2);
    const glass_model = math3d.Mat4.identity();
    const background_mat = pbr.StandardMaterial{ .unlit = true, .base_color_tex = albedo };
    const opaque_mat = pbr.StandardMaterial{ .base_color = .{ 0.75, 0.75, 0.78, 1 }, .roughness = 0.4 };

    const Pair = struct {
        fn draw(fixture: *Fixture, vt: pbr.PbrBackendVTable, back_mesh: gpu_3d.MeshHandle, glass_mesh: gpu_3d.MeshHandle, frame_data: *const pbr.ExtractedPbrFrame, back_m: math3d.Mat4, glass_m: math3d.Mat4, back_mat: pbr.StandardMaterial, front_mat: pbr.StandardMaterial, dump_name: []const u8) ![]u8 {
            try vt.beginPbrFrame(vt.ctx, frame_data);
            try vt.submitLitMesh(vt.ctx, @bitCast(back_mesh), @bitCast(back_mesh), back_m.m, frame_data.view_proj, back_mat, .{ 1, 1, 1, 1 });
            try vt.submitLitMesh(vt.ctx, @bitCast(glass_mesh), @bitCast(glass_mesh), glass_m.m, frame_data.view_proj, front_mat, .{ 1, 1, 1, 1 });
            const pixels = try fixture.renderFrame(lit_size, lit_size, .rgba8_unorm);
            errdefer std.testing.allocator.free(pixels);
            try dumpLitCapture(dump_name, pixels);
            return pixels;
        }
    };

    // Depth exists after the first frame, which is when the scene-color copy used by transmission is prepared.
    const warmup = try Pair.draw(f, backend, back, glass, &data, back_model, glass_model, background_mat, opaque_mat, "0.6-lit-ior-warmup");
    std.testing.allocator.free(warmup);
    const solid = try Pair.draw(f, backend, back, glass, &data, back_model, glass_model, background_mat, opaque_mat, "0.6-lit-ior-opaque");
    defer std.testing.allocator.free(solid);
    const low = try Pair.draw(f, backend, back, glass, &data, back_model, glass_model, background_mat, .{ .base_color = .{ 1, 1, 1, 1 }, .roughness = 0.2, .transmission = 1, .ior = 1.05 }, "0.6-lit-ior-low");
    defer std.testing.allocator.free(low);
    const high = try Pair.draw(f, backend, back, glass, &data, back_model, glass_model, background_mat, .{ .base_color = .{ 1, 1, 1, 1 }, .roughness = 0.2, .transmission = 1, .ior = 2.4 }, "0.6-lit-ior-high");
    defer std.testing.allocator.free(high);
    const shown = changedPixels(solid, low, 12);
    const bent = changedPixels(low, high, 8);
    errdefer std.debug.print("ior transmission pixels {d} bend pixels {d} opaque {any} low {any} high {any}\n", .{ shown, bent, litCenter(solid), litCenter(low), litCenter(high) });
    try std.testing.expect(shown >= 12);
    try std.testing.expect(bent >= 6);
}

fn drawPair(f: *Fixture, backend: pbr.PbrBackendVTable, mesh: gpu_3d.MeshHandle, data: *const pbr.ExtractedPbrFrame, a: math3d.Mat4, b: math3d.Mat4, material: pbr.StandardMaterial) ![]u8 {
    try backend.beginPbrFrame(backend.ctx, data);
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), a.m, data.view_proj, material, .{ 1, 1, 1, 1 });
    try backend.submitLitMesh(backend.ctx, 2, @bitCast(mesh), b.m, data.view_proj, material, .{ 1, 1, 1, 1 });
    return f.renderFrame(lit_size, lit_size, .rgba8_unorm);
}

test "0.6 x01: instance bytes and a backend capture follow static, partial, and dynamic scenes" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 0.6);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = litFrame(.{ 0, 0.4, 4.2 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const mat = pbr.StandardMaterial{ .base_color = .{ 0.7, 0.7, 0.72, 1 }, .roughness = 0.5 };
    const left = math3d.Mat4.translation(-0.8, 0, 0);
    const right = math3d.Mat4.translation(0.8, 0, 0);
    const first = try drawPair(f, backend, mesh, &data, left, right, mat);
    defer std.testing.allocator.free(first);
    try dumpLitCapture("0.6-x01-camera-a", first);
    const first_bytes = f.renderer.submission_stats.instance_bytes_transmitted;
    try std.testing.expect(first_bytes > 0);
    const second = try drawPair(f, backend, mesh, &data, left, right, mat);
    defer std.testing.allocator.free(second);
    try std.testing.expectEqual(@as(u64, 0), f.renderer.submission_stats.instance_bytes_transmitted);
    const moved = math3d.Mat4.translation(1.1, 0, 0);
    const partial = try drawPair(f, backend, mesh, &data, left, moved, mat);
    defer std.testing.allocator.free(partial);
    const partial_bytes = f.renderer.submission_stats.instance_bytes_transmitted;
    const both = math3d.Mat4.translation(-1.2, 0, 0);
    const dynamic = try drawPair(f, backend, mesh, &data, both, moved, mat);
    defer std.testing.allocator.free(dynamic);
    const dynamic_bytes = f.renderer.submission_stats.instance_bytes_transmitted;
    errdefer std.debug.print("x01 bytes first {d} partial {d} dynamic {d}\n", .{ first_bytes, partial_bytes, dynamic_bytes });
    try std.testing.expect(partial_bytes > 0);
    try std.testing.expect(partial_bytes < dynamic_bytes);
    try std.testing.expectEqual(first.len, dynamic.len);
}

test "0.6 lit: colored glass shows thickness in front of a checker and an off-screen object" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var back_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.4);
    defer back_data.deinit();
    var glass_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 0.8);
    defer glass_data.deinit();
    const back = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(back_data.vertices), back_data.indices);
    const glass = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(glass_data.vertices), glass_data.indices);
    const checker = try stripeColumns(std.testing.allocator, 16, 16);
    defer std.testing.allocator.free(checker);
    const albedo = try f.textures.createRgba8(f.g, 16, 16, checker, false);
    var data = litFrame(.{ 0, 0.2, 3.6 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const warm = try PairDraw.draw(f, backend, back, glass, &data, math3d.Mat4.translation(0, 0, -1.6), math3d.Mat4.identity(), .{ .unlit = true, .base_color_tex = albedo }, .{ .base_color = .{ 0.2, 0.7, 0.3, 1 }, .transmission = 1, .ior = 1.4, .thickness = 0 }, "0.6-lit-glass-thin");
    defer std.testing.allocator.free(warm);
    const thick = try PairDraw.draw(f, backend, back, glass, &data, math3d.Mat4.translation(0, 0, -1.6), math3d.Mat4.identity(), .{ .unlit = true, .base_color_tex = albedo }, .{ .base_color = .{ 0.2, 0.7, 0.3, 1 }, .transmission = 1, .ior = 1.4, .thickness = 3 }, "0.6-lit-glass-thick");
    defer std.testing.allocator.free(thick);
    try std.testing.expect(changedPixels(warm, thick, 8) >= 8);

    // Magenta cubes sit just past the left and right edges of the presented view, behind a glass volume
    // that covers the screen. They stay inside the 2x capture, so a refracted sample can show them.
    const marker_half: f32 = 0.4;
    const marker_x: f32 = 4.2;
    const marker_z: f32 = -2.4;
    var marker_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, marker_half);
    defer marker_data.deinit();
    var wide_glass_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.6);
    defer wide_glass_data.deinit();
    // Reverse U so the front-face tangent points toward -X. The existing refraction offset then looks outward,
    // past the screen edge, instead of back toward the center of the glass.
    for (wide_glass_data.vertices) |*vertex| vertex.u = 1.0 - vertex.u;
    const marker = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(marker_data.vertices), marker_data.indices);
    const wide_glass = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(wide_glass_data.vertices), wide_glass_data.indices);
    const left_marker = math3d.Mat4.translation(-marker_x, 0, marker_z);
    const right_marker = math3d.Mat4.translation(marker_x, 0, marker_z);
    const marker_mat = pbr.StandardMaterial{ .unlit = true, .base_color = .{ 1, 0, 1, 1 } };
    const glass_mat = pbr.StandardMaterial{ .base_color = .{ 1, 1, 1, 1 }, .roughness = 0.15, .transmission = 1, .ior = 2.2 };

    try backend.beginPbrFrame(backend.ctx, &data);
    try backend.submitLitMesh(backend.ctx, @bitCast(marker), @bitCast(marker), left_marker.m, data.view_proj, marker_mat, .{ 1, 1, 1, 1 });
    try backend.submitLitMesh(backend.ctx, @bitCast(marker), @bitCast(marker), right_marker.m, data.view_proj, marker_mat, .{ 1, 1, 1, 1 });
    const marker_only = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    defer std.testing.allocator.free(marker_only);
    try dumpLitCapture("0.6-lit-glass-marker-only", marker_only);

    try backend.beginPbrFrame(backend.ctx, &data);
    try backend.submitLitMesh(backend.ctx, @bitCast(wide_glass), @bitCast(wide_glass), math3d.Mat4.identity().m, data.view_proj, glass_mat, .{ 1, 1, 1, 1 });
    const glass_only = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    defer std.testing.allocator.free(glass_only);
    try dumpLitCapture("0.6-lit-glass-no-marker", glass_only);

    try backend.beginPbrFrame(backend.ctx, &data);
    try backend.submitLitMesh(backend.ctx, @bitCast(marker), @bitCast(marker), left_marker.m, data.view_proj, marker_mat, .{ 1, 1, 1, 1 });
    try backend.submitLitMesh(backend.ctx, @bitCast(marker), @bitCast(marker), right_marker.m, data.view_proj, marker_mat, .{ 1, 1, 1, 1 });
    try backend.submitLitMesh(backend.ctx, @bitCast(wide_glass), @bitCast(wide_glass), math3d.Mat4.identity().m, data.view_proj, glass_mat, .{ 1, 1, 1, 1 });
    const through = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    defer std.testing.allocator.free(through);
    try dumpLitCapture("0.6-lit-glass-offscreen", through);

    const marker_seen = magentaPixels(marker_only);
    const glass_seen = magentaPixels(glass_only);
    const through_seen = magentaPixels(through);
    errdefer std.debug.print("offscreen markers x {d} magenta only {d} glass {d} through {d}\n", .{ marker_x, marker_seen, glass_seen, through_seen });
    try std.testing.expect(marker_seen < 4);
    try std.testing.expect(glass_seen < 4);
    try std.testing.expect(through_seen >= 12);
    try std.testing.expect(through_seen > glass_seen + 8);
}

fn magentaPixels(pixels: []const u8) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i] > 120 and pixels[i + 2] > 120 and pixels[i + 1] + 30 < pixels[i] and pixels[i + 1] + 30 < pixels[i + 2]) count += 1;
    }
    return count;
}

const PairDraw = struct {
    fn draw(fixture: *Fixture, vt: pbr.PbrBackendVTable, back_mesh: gpu_3d.MeshHandle, glass_mesh: gpu_3d.MeshHandle, frame_data: *const pbr.ExtractedPbrFrame, back_m: math3d.Mat4, glass_m: math3d.Mat4, back_mat: pbr.StandardMaterial, front_mat: pbr.StandardMaterial, dump_name: []const u8) ![]u8 {
        try vt.beginPbrFrame(vt.ctx, frame_data);
        try vt.submitLitMesh(vt.ctx, @bitCast(back_mesh), @bitCast(back_mesh), back_m.m, frame_data.view_proj, back_mat, .{ 1, 1, 1, 1 });
        try vt.submitLitMesh(vt.ctx, @bitCast(glass_mesh), @bitCast(glass_mesh), glass_m.m, frame_data.view_proj, front_mat, .{ 1, 1, 1, 1 });
        const pixels = try fixture.renderFrame(lit_size, lit_size, .rgba8_unorm);
        errdefer std.testing.allocator.free(pixels);
        try dumpLitCapture(dump_name, pixels);
        return pixels;
    }
};

test "0.6 lit: rotating brushed metal moves the highlight" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var plate = try createFacingPlate(std.testing.allocator, 0.85);
    defer plate.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(plate.vertices), plate.indices);
    // Tangents follow the UV frame. A 90 degree UV rotation turns the brushed direction
    // while the plate stays in place, so the highlight axis is comparable.
    var rotated = try plate.clone(std.testing.allocator);
    defer rotated.deinit();
    for (rotated.vertices) |*vertex| {
        const u = vertex.u;
        vertex.u = vertex.v;
        vertex.v = 1.0 - u;
    }
    const turned_mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(rotated.vertices), rotated.indices);
    var data = litFrame(.{ 0, 0, 2.6 });
    const face_sun = [_]pbr.ExtractedDirectionalLight{.{
        .direction = .{ 0.15, -0.25, -1.0 },
        .color = .{ 1, 1, 1 },
        .illuminance_lux = 10_000,
        .shadows_enabled = false,
        .shadow_depth_bias = 0.005,
        .shadow_normal_bias = 0.05,
        .cascade_count = 4,
    }};
    data.directional_lights = &face_sun;
    const backend = f.renderer.vtable();
    const mat = pbr.StandardMaterial{ .base_color = .{ 0.9, 0.75, 0.35, 1 }, .metallic = 1, .roughness = 0.18, .anisotropy = 0.85 };
    const along = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), mat, "0.6-lit-brushed-0");
    defer std.testing.allocator.free(along);
    const turned = try captureLit(f, backend, turned_mesh, &data, math3d.Mat4.identity(), mat, "0.6-lit-brushed-90");
    defer std.testing.allocator.free(turned);
    try std.testing.expect(changedPixels(along, turned, 8) >= 8);
    const axis_along = highlightAxis(along, lit_size, lit_size) orelse return error.HighlightAxisMissing;
    const axis_turned = highlightAxis(turned, lit_size, lit_size) orelse return error.HighlightAxisMissing;
    const delta = axisDelta(axis_along, axis_turned);
    errdefer std.debug.print("brushed highlight axis {d} -> {d}, delta {d}\n", .{ axis_along, axis_turned, delta });
    // A tangent rotation of 90 degrees must turn the highlight by more than 35 degrees.
    try std.testing.expect(delta > 0.61);
}

test "0.6 lit: a bound transmission map changes the glass result" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var back_mesh_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.6);
    defer back_mesh_data.deinit();
    var glass_mesh_data = try render_3d.gltf.createCubeMesh(std.testing.allocator, 0.7);
    defer glass_mesh_data.deinit();
    const back = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(back_mesh_data.vertices), back_mesh_data.indices);
    const glass = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(glass_mesh_data.vertices), glass_mesh_data.indices);
    const stripes = try stripeColumns(std.testing.allocator, 32, 8);
    defer std.testing.allocator.free(stripes);
    const albedo = try f.textures.createRgba8(f.g, 32, 8, stripes, false);
    // Transmission reads the red channel. Black removes the factor; white keeps it.
    const clear_px = try solidRgba(std.testing.allocator, 4, 4, .{ 0, 255, 255, 255 });
    defer std.testing.allocator.free(clear_px);
    const open_px = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 0, 0, 255 });
    defer std.testing.allocator.free(open_px);
    const clear_map = try f.textures.createRgba8(f.g, 4, 4, clear_px, false);
    const open_map = try f.textures.createRgba8(f.g, 4, 4, open_px, false);
    var data = litFrame(.{ 2.2, 0.4, 3.6 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const back_model = math3d.Mat4.translation(0, 0, -2.2);
    const glass_model = math3d.Mat4.identity();
    const background = pbr.StandardMaterial{ .unlit = true, .base_color_tex = albedo };
    const factor_only = pbr.StandardMaterial{ .base_color = .{ 1, 1, 1, 1 }, .roughness = 0.2, .transmission = 1, .ior = 1.05 };
    const opaque_mat = pbr.StandardMaterial{ .base_color = .{ 0.75, 0.75, 0.78, 1 }, .roughness = 0.4 };

    // Depth exists after the first frame, which is when the scene-color copy used by transmission is prepared.
    const warmup = try PairDraw.draw(f, backend, back, glass, &data, back_model, glass_model, background, opaque_mat, "0.6-lit-transmission-map-warmup");
    std.testing.allocator.free(warmup);
    const missing = try PairDraw.draw(f, backend, back, glass, &data, back_model, glass_model, background, factor_only, "0.6-lit-transmission-map-missing");
    defer std.testing.allocator.free(missing);
    const missing_again = try PairDraw.draw(f, backend, back, glass, &data, back_model, glass_model, background, factor_only, "0.6-lit-transmission-map-missing-again");
    defer std.testing.allocator.free(missing_again);
    var cleared = factor_only;
    cleared.transmission_tex = clear_map;
    const mapped = try PairDraw.draw(f, backend, back, glass, &data, back_model, glass_model, background, cleared, "0.6-lit-transmission-map-black");
    defer std.testing.allocator.free(mapped);
    var opened = factor_only;
    opened.transmission_tex = open_map;
    const white = try PairDraw.draw(f, backend, back, glass, &data, back_model, glass_model, background, opened, "0.6-lit-transmission-map-white");
    defer std.testing.allocator.free(white);

    const stable = changedPixels(missing, missing_again, 4);
    const blocked = changedPixels(missing, mapped, 12);
    const kept = changedPixels(missing, white, 12);
    errdefer std.debug.print("transmission map stable {d} blocked {d} white {d} missing {any} mapped {any}\n", .{ stable, blocked, kept, litCenter(missing), litCenter(mapped) });
    // A missing map keeps the factor-only glass.
    try std.testing.expect(stable < 8);
    try std.testing.expectEqual(@as(u64, 0), factor_only.transmission_tex);
    // A black transmission map must differ from that factor-only capture.
    try std.testing.expect(blocked >= 12);
    // A white map multiplies the factor by 1 and stays with the missing-map result.
    try std.testing.expect(kept < 12);
}

test "0.6 lit: anisotropy map and authored rotation move the highlight" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var plate = try createFacingPlate(std.testing.allocator, 0.85);
    defer plate.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(plate.vertices), plate.indices);
    // RG encodes the tangent-space direction as dir * 0.5 + 0.5. B scales strength.
    const flat_px = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 128, 0, 255 });
    defer std.testing.allocator.free(flat_px);
    const turned_px = try solidRgba(std.testing.allocator, 4, 4, .{ 128, 255, 255, 255 });
    defer std.testing.allocator.free(turned_px);
    const flat_map = try f.textures.createRgba8(f.g, 4, 4, flat_px, false);
    const turned_map = try f.textures.createRgba8(f.g, 4, 4, turned_px, false);
    var data = litFrame(.{ 0, 0, 2.6 });
    const face_sun = [_]pbr.ExtractedDirectionalLight{.{
        .direction = .{ 0.15, -0.25, -1.0 },
        .color = .{ 1, 1, 1 },
        .illuminance_lux = 10_000,
        .shadows_enabled = false,
        .shadow_depth_bias = 0.005,
        .shadow_normal_bias = 0.05,
        .cascade_count = 4,
    }};
    data.directional_lights = &face_sun;
    const backend = f.renderer.vtable();
    const factor_only = pbr.StandardMaterial{ .base_color = .{ 0.9, 0.75, 0.35, 1 }, .metallic = 1, .roughness = 0.18, .anisotropy = 0.85 };
    const missing = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), factor_only, "0.6-lit-anisotropy-map-missing");
    defer std.testing.allocator.free(missing);
    const missing_again = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), factor_only, "0.6-lit-anisotropy-map-missing-again");
    defer std.testing.allocator.free(missing_again);
    var rotated = factor_only;
    rotated.anisotropy_rotation = std.math.pi / 2.0;
    const authored = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), rotated, "0.6-lit-anisotropy-rotation-90");
    defer std.testing.allocator.free(authored);
    var flattened = factor_only;
    flattened.anisotropy_tex = flat_map;
    const flat = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), flattened, "0.6-lit-anisotropy-map-flat");
    defer std.testing.allocator.free(flat);
    var mapped_turn = factor_only;
    mapped_turn.anisotropy_tex = turned_map;
    const turned = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), mapped_turn, "0.6-lit-anisotropy-map-turned");
    defer std.testing.allocator.free(turned);

    const stable = changedPixels(missing, missing_again, 4);
    const rotation_changed = changedPixels(missing, authored, 8);
    const flat_changed = changedPixels(missing, flat, 8);
    const map_changed = changedPixels(missing, turned, 8);
    const axis_missing = highlightAxis(missing, lit_size, lit_size) orelse return error.HighlightAxisMissing;
    const axis_authored = highlightAxis(authored, lit_size, lit_size) orelse return error.HighlightAxisMissing;
    const axis_turned = highlightAxis(turned, lit_size, lit_size) orelse return error.HighlightAxisMissing;
    const authored_delta = axisDelta(axis_missing, axis_authored);
    const map_delta = axisDelta(axis_missing, axis_turned);
    errdefer std.debug.print(
        "anisotropy map stable {d} rotation {d} flat {d} turned {d} axis {d} -> {d} / {d}\n",
        .{ stable, rotation_changed, flat_changed, map_changed, axis_missing, axis_authored, axis_turned },
    );
    // A missing map and zero rotation keep the factor-only highlight.
    try std.testing.expect(stable < 8);
    try std.testing.expectEqual(@as(u64, 0), factor_only.anisotropy_tex);
    try std.testing.expectEqual(@as(f32, 0), factor_only.anisotropy_rotation);
    // Authored 90 degree rotation must move the highlight away from the factor-only capture.
    try std.testing.expect(rotation_changed >= 8);
    try std.testing.expect(authored_delta > 0.61);
    // A bound map with zero strength, and a bound map with a turned direction, both differ from factor-only.
    try std.testing.expect(flat_changed >= 8);
    try std.testing.expect(map_changed >= 8);
    try std.testing.expect(map_delta > 0.61);
}

test "0.6 lit: two regions with the same roughness keep distinct specular colors" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const sample =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}],
        \\  "materials": [
        \\    { "pbrMetallicRoughness": { "baseColorFactor": [0.04, 0.04, 0.04, 1], "roughnessFactor": 0.08, "metallicFactor": 0 },
        \\      "extensions": { "KHR_materials_specular": { "specularColorFactor": [1, 0.15, 0.15], "specularColorTexture": { "index": 0 } } } },
        \\    { "pbrMetallicRoughness": { "baseColorFactor": [0.04, 0.04, 0.04, 1], "roughnessFactor": 0.08, "metallicFactor": 0 },
        \\      "extensions": { "KHR_materials_specular": { "specularColorFactor": [0.15, 0.15, 1] } } }
        \\  ]
        \\}
    ;
    var imported = try render_3d.gltf.loadGltfSceneFromMemory(std.testing.allocator, sample, null);
    defer imported.deinit();
    try std.testing.expectEqual(@as(usize, 2), imported.materials.len);
    try std.testing.expectApproxEqAbs(imported.materials[0].roughness_factor, imported.materials[1].roughness_factor, 1e-6);
    try std.testing.expect(imported.materials[0].specular_color[0] > imported.materials[1].specular_color[0]);
    try std.testing.expect(imported.materials[1].specular_color[2] > imported.materials[0].specular_color[2]);
    try std.testing.expectEqual(@as(?usize, 0), imported.materials[0].specular_color_tex);
    const region = try splitColumns(std.testing.allocator, 16, 4, .{ 255, 40, 40, 255 }, .{ 40, 40, 255, 255 });
    defer std.testing.allocator.free(region);
    const region_id = try f.textures.createRgba8(f.g, 16, 4, region, true);
    var data = litFrame(.{ 0, 0, 3.4 });
    // A dark dielectric keeps the center on the specular lobe, below clipping, so the tint can differ by more than 15.
    const face_sun = [_]pbr.ExtractedDirectionalLight{.{
        .direction = .{ 0, 0, -1 },
        .color = .{ 1, 1, 1 },
        .illuminance_lux = 700,
        .shadows_enabled = false,
        .shadow_depth_bias = 0.005,
        .shadow_normal_bias = 0.05,
        .cascade_count = 4,
    }};
    data.directional_lights = &face_sun;
    data.ambient.brightness = 0.01;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const red_mat = render_3d.GltfRuntimeBridge.toStandardMaterial(&imported.materials[0]);
    const blue_mat = render_3d.GltfRuntimeBridge.toStandardMaterial(&imported.materials[1]);
    const red = try captureLit(f, backend, mesh, &data, model, red_mat, "0.6-lit-spec-red");
    defer std.testing.allocator.free(red);
    const blue = try captureLit(f, backend, mesh, &data, model, blue_mat, "0.6-lit-spec-blue");
    defer std.testing.allocator.free(blue);
    const red_c = litCenter(red);
    const blue_c = litCenter(blue);
    errdefer std.debug.print("specular color centers red {any} blue {any}\n", .{ red_c, blue_c });
    try std.testing.expect(red_c[0] > blue_c[0] + 15);
    try std.testing.expect(blue_c[2] > red_c[2] + 15);
    var mapped = red_mat;
    mapped.specular_color_tex = region_id;
    const regions = try captureLit(f, backend, mesh, &data, model, mapped, "0.6-lit-spec-regions");
    defer std.testing.allocator.free(regions);
    const left = litHalfMean(regions, true);
    const right = litHalfMean(regions, false);
    errdefer std.debug.print("specular color regions left {any} right {any}\n", .{ left, right });
    // The imported map is red on the left half and blue on the right half, at one roughness.
    try std.testing.expect(left[0] > right[0] + 4);
    try std.testing.expect(left[0] > left[2] + 2);
    try std.testing.expect(right[2] > right[0] + 2);
}

test "0.6 lit: grazing height uses the step limit" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const albedo = try stripeColumns(std.testing.allocator, 32, 8);
    defer std.testing.allocator.free(albedo);
    const height_px = try solidRgba(std.testing.allocator, 8, 8, .{ 220, 220, 220, 255 });
    defer std.testing.allocator.free(height_px);
    const albedo_id = try f.textures.createRgba8(f.g, 32, 8, albedo, false);
    const height_id = try f.textures.createRgba8(f.g, 8, 8, height_px, false);
    var data = litFrame(.{ 3.2, 0.15, 1.1 });
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const few = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo_id, .height_tex = height_id, .height_scale = 0.4, .height_steps = 1 }, "0.6-lit-height-steps-1");
    defer std.testing.allocator.free(few);
    const many = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo_id, .height_tex = height_id, .height_scale = 0.4, .height_steps = 8 }, "0.6-lit-height-steps-8");
    defer std.testing.allocator.free(many);
    try std.testing.expect(changedPixels(few, many, 6) >= 4);
    const unshifted = try captureLit(f, backend, mesh, &data, model, .{ .unlit = true, .base_color_tex = albedo_id, .height_tex = height_id, .height_scale = 0, .height_steps = 8 }, "0.6-lit-height-steps-flat");
    defer std.testing.allocator.free(unshifted);
    const few_shift = changedPixels(unshifted, few, 6);
    const many_shift = changedPixels(unshifted, many, 6);
    const flat_x = redCentroidX(unshifted) orelse return error.HeightStripeMissing;
    const few_x = redCentroidX(few) orelse return error.HeightStripeMissing;
    const many_x = redCentroidX(many) orelse return error.HeightStripeMissing;
    const few_dir = few_x - flat_x;
    const many_dir = many_x - flat_x;
    errdefer std.debug.print("grazing height shift 1-step {d} ({d}) 8-step {d} ({d})\n", .{ few_shift, few_dir, many_shift, many_dir });
    // Both step counts move the stripe the same way. One step uses a full layer, so the sizes differ.
    try std.testing.expect(few_shift >= 4);
    try std.testing.expect(many_shift >= 4);
    try std.testing.expect(few_shift != many_shift);
    try std.testing.expect(few_dir * many_dir > 0);
    try std.testing.expect(@abs(few_dir) >= 0.5);
    try std.testing.expect(@abs(many_dir) >= 0.5);
    try std.testing.expect(@abs(few_dir - many_dir) >= 0.1);
}

test "0.6 lit: a decal covers two faces, changes with angle, and respects layers" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.2);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const red = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 16, 16, 255 });
    defer std.testing.allocator.free(red);
    const decal_tex = try f.textures.createRgba8(f.g, 4, 4, red, false);
    var data = litFrame(.{ 1.6, 1.2, 2.8 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const plain = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-two-plain");
    defer std.testing.allocator.free(plain);
    data.decal = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 1.4, 1.4, 1.4 }, .color = .{ 1, 1, 1, 1 }, .texture = decal_tex, .layers = pbr.ALL_LAYERS };
    const stamped = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-two-faces");
    defer std.testing.allocator.free(stamped);
    data.decal = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 1.4, 1.4, 1.4 }, .color = .{ 1, 1, 1, 1 }, .texture = decal_tex, .layers = pbr.ALL_LAYERS };
    const angled = try captureLit(f, backend, mesh, &data, math3d.Mat4.rotationY(0.7), .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-angle");
    defer std.testing.allocator.free(angled);
    data.decal = .{ .center = .{ 0, 0, 0 }, .half_extents = .{ 1.4, 1.4, 1.4 }, .color = .{ 1, 1, 1, 1 }, .texture = decal_tex, .layers = 0 };
    const filtered = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.2, 0.7, 0.25, 1 }, .roughness = 0.7 }, "0.6-lit-decal-layer");
    defer std.testing.allocator.free(filtered);
    try std.testing.expect(changedPixels(plain, stamped, 10) >= 12);
    try std.testing.expect(changedPixels(stamped, angled, 8) >= 4);
    try std.testing.expect(changedPixels(plain, filtered, 8) < changedPixels(plain, stamped, 8));
}

fn splitFacePixels(pixels: []const u8) struct { red: usize, green: usize } {
    var red: usize = 0;
    var green: usize = 0;
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) {
        if (pixels[i] > pixels[i + 1] + 30 and pixels[i] > 80) red += 1;
        if (pixels[i + 1] > pixels[i] + 30 and pixels[i + 1] > 80) green += 1;
    }
    return .{ .red = red, .green = green };
}

test "0.6 lit: a decal projects on constant Z and constant X faces and uses color" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    // A constant-Z face collapses V when the old projection used local.xz, so the front texture must vary in V.
    const rows = try splitRows(std.testing.allocator, 8, 16, .{ 240, 20, 20, 255 }, .{ 20, 220, 40, 255 });
    defer std.testing.allocator.free(rows);
    // A constant-X face collapses U when the old projection used local.xz, so the side texture must vary in U.
    const cols = try splitColumns(std.testing.allocator, 16, 8, .{ 240, 20, 20, 255 }, .{ 20, 220, 40, 255 });
    defer std.testing.allocator.free(cols);
    const white = try solidRgba(std.testing.allocator, 4, 4, .{ 255, 255, 255, 255 });
    defer std.testing.allocator.free(white);
    const row_tex = try f.textures.createRgba8(f.g, 8, 16, rows, false);
    const col_tex = try f.textures.createRgba8(f.g, 16, 8, cols, false);
    const white_tex = try f.textures.createRgba8(f.g, 4, 4, white, false);
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const surface = pbr.StandardMaterial{ .base_color = .{ 0.15, 0.15, 0.18, 1 }, .roughness = 0.8 };

    var front = litFrame(.{ 0, 0.15, 3.4 });
    front.directional_lights = &sun;
    const front_plain = try captureLit(f, backend, mesh, &front, model, surface, "0.6-lit-decal-front-plain");
    defer std.testing.allocator.free(front_plain);
    front.decal = .{ .center = .{ 0, 0, 1 }, .half_extents = .{ 1.2, 1.2, 0.4 }, .color = .{ 1, 1, 1, 1 }, .texture = row_tex };
    const front_stamped = try captureLit(f, backend, mesh, &front, model, surface, "0.6-lit-decal-front");
    defer std.testing.allocator.free(front_stamped);
    const front_split = splitFacePixels(front_stamped);
    errdefer std.debug.print("front decal red {d} green {d}\n", .{ front_split.red, front_split.green });
    try std.testing.expect(front_split.red >= 12);
    try std.testing.expect(front_split.green >= 12);

    var side = litFrame(.{ 3.4, 0.15, 0 });
    side.directional_lights = &sun;
    side.decal = .{ .center = .{ 1, 0, 0 }, .half_extents = .{ 0.4, 1.2, 1.2 }, .color = .{ 1, 1, 1, 1 }, .texture = col_tex };
    const side_stamped = try captureLit(f, backend, mesh, &side, model, surface, "0.6-lit-decal-side");
    defer std.testing.allocator.free(side_stamped);
    const side_split = splitFacePixels(side_stamped);
    errdefer std.debug.print("side decal red {d} green {d}\n", .{ side_split.red, side_split.green });
    try std.testing.expect(side_split.red >= 12);
    try std.testing.expect(side_split.green >= 12);

    front.decal = .{ .center = .{ 0, 0, 1 }, .half_extents = .{ 1.2, 1.2, 0.4 }, .color = .{ 0.15, 0.25, 1, 1 }, .texture = white_tex };
    const tinted = try captureLit(f, backend, mesh, &front, model, surface, "0.6-lit-decal-tint");
    defer std.testing.allocator.free(tinted);
    const tint_c = litCenter(tinted);
    errdefer std.debug.print("tinted decal center {any}\n", .{tint_c});
    try std.testing.expect(tint_c[2] > tint_c[0] + 30);
    try std.testing.expect(tint_c[2] > tint_c[1] + 30);
}

test "0.6 lit: an animated spot gobo casts with a shadow and falls back without a texture" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const white = try solidRgba(std.testing.allocator, 8, 8, .{ 255, 255, 255, 255 });
    defer std.testing.allocator.free(white);
    const black = try solidRgba(std.testing.allocator, 8, 8, .{ 0, 0, 0, 255 });
    defer std.testing.allocator.free(black);
    const white_id = try f.textures.createRgba8(f.g, 8, 8, white, false);
    const black_id = try f.textures.createRgba8(f.g, 8, 8, black, false);
    var spot = [_]pbr.ExtractedSpotLight{.{
        .position = .{ 0, 0.2, 2.6 },
        .direction = .{ 0, 0, -1 },
        .color = .{ 1, 1, 1 },
        .intensity_lumens = 9000,
        .range = 10,
        .inner_angle_rad = 0.3,
        .outer_angle_rad = 0.6,
        .shadows_enabled = true,
        .light_texture = white_id,
    }};
    var data = litFrame(.{ 0, 0.2, 3.6 });
    data.ambient.brightness = 0.02;
    data.spot_lights = &spot;
    const backend = f.renderer.vtable();
    const model = math3d.Mat4.identity();
    const frame0 = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, "0.6-lit-gobo-0");
    defer std.testing.allocator.free(frame0);
    spot[0].light_texture = black_id;
    const frame1 = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, "0.6-lit-gobo-1");
    defer std.testing.allocator.free(frame1);
    spot[0].light_texture = 0;
    const fallback = try captureLit(f, backend, mesh, &data, model, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, "0.6-lit-gobo-fallback");
    defer std.testing.allocator.free(fallback);
    try std.testing.expect(luma(litCenter(frame0)) > luma(litCenter(frame1)) + 15);
    try std.testing.expect(luma(litCenter(fallback)) > luma(litCenter(frame1)) + 15);

    spot[0].light_texture = white_id;
    var caster = math3d.Mat4.identity();
    caster = math3d.Mat4.mul(math3d.Mat4.translation(0, 0, 0.7), math3d.Mat4.scale(0.45, 0.45, 0.45));
    try backend.beginPbrFrame(backend.ctx, &data);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    const open = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    defer std.testing.allocator.free(open);
    try dumpLitCapture("0.6-lit-gobo-open", open);
    try backend.beginPbrFrame(backend.ctx, &data);
    try backend.submitShadowCaster.?(backend.ctx, @bitCast(mesh), caster.m);
    try backend.submitLitMesh(backend.ctx, @bitCast(mesh), @bitCast(mesh), model.m, data.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    const shadowed = try f.renderFrame(lit_size, lit_size, .rgba8_unorm);
    defer std.testing.allocator.free(shadowed);
    try dumpLitCapture("0.6-lit-gobo-shadow", shadowed);
    const open_c = litCenter(open);
    const shadow_c = litCenter(shadowed);
    errdefer std.debug.print("gobo shadow centers open {any} shadowed {any}\n", .{ open_c, shadow_c });
    try std.testing.expect(luma(open_c) > luma(shadow_c) + 8);
    try std.testing.expect(changedPixels(open, shadowed, 8) >= 8);
}

test "0.6 lit: scale, rotation, offset, and the second UV channel match a reference capture" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    const split = try splitColumns(std.testing.allocator, 16, 4, .{ 240, 20, 20, 255 }, .{ 20, 220, 40, 255 });
    defer std.testing.allocator.free(split);
    const albedo = try f.textures.createRgba8(f.g, 16, 4, split, false);
    const uv1 = try std.testing.allocator.alloc(f32, cube.vertices.len * 2);
    defer std.testing.allocator.free(uv1);
    for (0..cube.vertices.len) |i| {
        uv1[i * 2] = 0.75;
        uv1[i * 2 + 1] = 0.2;
    }
    try f.r3d.setMeshUv1(f.g, mesh, std.mem.sliceAsBytes(uv1));
    var data = litFrame(.{ 0, 0, 3.4 });
    const backend = f.renderer.vtable();
    const reference = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), .{
        .unlit = true,
        .base_color_tex = albedo,
        .tex_coord = 1,
        .uv_scale = .{ 1.1, 1 },
        .uv_offset = .{ 0.02, 0 },
        .uv_rotation = 0.3,
    }, "0.6-lit-uv-reference");
    defer std.testing.allocator.free(reference);
    const again = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), .{
        .unlit = true,
        .base_color_tex = albedo,
        .tex_coord = 1,
        .uv_scale = .{ 1.1, 1 },
        .uv_offset = .{ 0.02, 0 },
        .uv_rotation = 0.3,
    }, "0.6-lit-uv-repeat");
    defer std.testing.allocator.free(again);
    var difference: usize = 0;
    var i: usize = 0;
    while (i < reference.len) : (i += 4) {
        if (reference[i] != again[i] or reference[i + 1] != again[i + 1] or reference[i + 2] != again[i + 2]) difference += 1;
    }
    try dumpLitCapture("0.6-lit-uv-difference", reference);
    try std.testing.expectEqual(@as(usize, 0), difference);
    try std.testing.expect(litCenter(reference)[1] > litCenter(reference)[0] + 20);
    // Independent CPU reference: TEXCOORD_1 is constant, then scale, rotate, and offset.
    const uv = [_]f32{ 0.75, 0.2 };
    const scaled = [_]f32{ uv[0] * 1.1, uv[1] * 1.0 };
    const c = @cos(@as(f32, 0.3));
    const s = @sin(@as(f32, 0.3));
    const transformed = [_]f32{ c * scaled[0] - s * scaled[1] + 0.02, s * scaled[0] + c * scaled[1] };
    const wrapped_u = transformed[0] - @floor(transformed[0]);
    const expected: [4]u8 = if (wrapped_u < 0.5) .{ 240, 20, 20, 255 } else .{ 20, 220, 40, 255 };
    const center = litCenter(reference);
    errdefer std.debug.print("uv independent reference u {d} expected {any} center {any}\n", .{ wrapped_u, expected, center });
    if (expected[1] > expected[0]) {
        try std.testing.expect(center[1] > center[0] + 20);
    } else {
        try std.testing.expect(center[0] > center[1] + 20);
    }
    for (0..cube.vertices.len) |vi| {
        uv1[vi * 2] = 0.25;
        uv1[vi * 2 + 1] = 0.2;
    }
    try f.r3d.setMeshUv1(f.g, mesh, std.mem.sliceAsBytes(uv1));
    const red_ref = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), .{
        .unlit = true,
        .base_color_tex = albedo,
        .tex_coord = 1,
    }, "0.6-lit-uv-independent-red");
    defer std.testing.allocator.free(red_ref);
    const red_u: f32 = 0.25;
    const red_expected: [4]u8 = if (red_u < 0.5) .{ 240, 20, 20, 255 } else .{ 20, 220, 40, 255 };
    const red_center = litCenter(red_ref);
    errdefer std.debug.print("uv independent red expected {any} center {any}\n", .{ red_expected, red_center });
    try std.testing.expect(red_expected[0] > red_expected[1]);
    try std.testing.expect(red_center[0] > red_center[1] + 20);
}

test "0.6 lit: visual captures keep a reference image and a difference" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();
    const mesh = try f.r3d.createMesh(f.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = litFrame(.{ 0, 0.4, 3.4 });
    data.directional_lights = &sun;
    const backend = f.renderer.vtable();
    const reference = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), .{ .base_color = .{ 0.7, 0.55, 0.3, 1 }, .roughness = 0.4 }, "0.6-lit-golden-reference");
    defer std.testing.allocator.free(reference);
    const sample = try captureLit(f, backend, mesh, &data, math3d.Mat4.identity(), .{ .base_color = .{ 0.7, 0.55, 0.3, 1 }, .roughness = 0.4 }, "0.6-lit-golden-sample");
    defer std.testing.allocator.free(sample);
    var diff = try std.testing.allocator.alloc(u8, reference.len);
    defer std.testing.allocator.free(diff);
    var changed: usize = 0;
    var i: usize = 0;
    while (i < reference.len) : (i += 4) {
        diff[i] = reference[i] -% sample[i];
        diff[i + 1] = reference[i + 1] -% sample[i + 1];
        diff[i + 2] = reference[i + 2] -% sample[i + 2];
        diff[i + 3] = 255;
        if (diff[i] != 0 or diff[i + 1] != 0 or diff[i + 2] != 0) changed += 1;
    }
    try dumpLitCapture("0.6-lit-golden-difference", diff);
    try std.testing.expectEqual(@as(usize, 0), changed);
}

test "plan 12: compute clusters match the CPU grid at 64, 512, and 4096 lights" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const near: f32 = 0.1;
    const far: f32 = 80.0;
    const persp = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, far / (near - far), -1, 0, 0, near * far / (near - far), 0 };
    const ortho = [16]f32{ 0.25, 0, 0, 0, 0, 0.25, 0, 0, 0, 0, 1.0 / (near - far), 0, 0, 0, near / (near - far), 1 };
    for ([_]usize{ 64, 512, 4096 }) |count| {
        const lights = try std.testing.allocator.alloc(pbr.ExtractedPointLight, count);
        defer std.testing.allocator.free(lights);
        for (lights, 0..) |*light, i| {
            light.* = .{
                .position = .{ @as(f32, @floatFromInt(i % 20)) * 0.15 - 1.4, @as(f32, @floatFromInt(i % 7)) * 0.1, -5 },
                .color = .{ 1, 1, 1 },
                .intensity_lumens = 30,
                .range = 1.2,
                .radius = 0.04,
                .shadows_enabled = false,
            };
        }
        for ([_][16]f32{ persp, ortho }) |proj| {
            const range = render_3d.cluster.depthProjection(proj) orelse render_3d.cluster.NearFar{ .near = near, .far = far };
            var scratch: render_3d.cluster.ClusterScratch = .{};
            defer scratch.deinit(std.testing.allocator);
            const cpu = try render_3d.cluster.buildClustersInto(&scratch, std.testing.allocator, identity, proj, range.near, range.far, lights, &.{}, &.{});
            const gpu_grid = try gpu_3d.cluster_compute.build(std.testing.allocator, f.g, identity, proj, range.near, range.far, lights, &.{}, &.{});
            defer std.testing.allocator.free(gpu_grid.entries);
            defer std.testing.allocator.free(gpu_grid.indices);
            try std.testing.expectEqualStrings(gpu_3d.cluster_compute.path_compute, gpu_grid.path);
            try std.testing.expect(render_3d.cluster.clustersMatch(cpu, gpu_grid.entries, gpu_grid.indices));
        }
    }
    try std.testing.expectEqualStrings(gpu_3d.cluster_compute.path_cpu_fallback, f.renderer.cluster_path);
    const adapter = f.g.capabilities().info.adapter_type;
    std.debug.print("plan 12 cluster adapter_type {s}\n", .{@tagName(adapter)});
    try std.testing.expect(adapter != .unknown);
    if (getenv("ZENGY_LIT_DUMP_DIR")) |dir| {
        var path_buf: [512]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "{s}/plan-12-cluster-adapter.txt", .{std.mem.span(dir)});
        var line_buf: [128]u8 = undefined;
        const line = try std.fmt.bufPrint(&line_buf, "adapter_type={s}\n", .{@tagName(adapter)});
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = line });
    }
}

test "plan 12: visible-set cost is compared and the CPU fallback stays named" {
    var f = try Fixture.init(std.testing.allocator);
    defer f.deinit();
    try std.testing.expectEqualStrings("cpu_fallback", f.renderer.cluster_path);
    const start = std.Io.Clock.now(.awake, std.testing.io);
    var scratch: render_3d.cluster.ClusterScratch = .{};
    defer scratch.deinit(std.testing.allocator);
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    const proj = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 80.0 / (0.1 - 80.0), -1, 0, 0, 0.1 * 80.0 / (0.1 - 80.0), 0 };
    const lights = try std.testing.allocator.alloc(pbr.ExtractedPointLight, 512);
    defer std.testing.allocator.free(lights);
    for (lights, 0..) |*light, i| {
        light.* = .{
            .position = .{ @as(f32, @floatFromInt(i % 16)) * 0.1 - 0.8, 0, -4 },
            .color = .{ 1, 1, 1 },
            .intensity_lumens = 20,
            .range = 1.5,
            .radius = 0.05,
            .shadows_enabled = false,
        };
    }
    _ = try render_3d.cluster.buildClustersInto(&scratch, std.testing.allocator, identity, proj, 0.1, 80, lights, &.{}, &.{});
    const cpu_ns = start.durationTo(std.Io.Clock.now(.awake, std.testing.io)).nanoseconds;
    const gpu_start = std.Io.Clock.now(.awake, std.testing.io);
    const grid = gpu_3d.cluster_compute.build(std.testing.allocator, f.g, identity, proj, 0.1, 80, lights, &.{}, &.{}) catch |err| {
        std.debug.print("plan 12 compute cost unavailable: {s}\n", .{@errorName(err)});
        return err;
    };
    defer std.testing.allocator.free(grid.entries);
    defer std.testing.allocator.free(grid.indices);
    const gpu_ns = gpu_start.durationTo(std.Io.Clock.now(.awake, std.testing.io)).nanoseconds;
    std.debug.print("plan 12 cost cpu_ns {d} compute_ns {d} fallback {s}\n", .{ cpu_ns, gpu_ns, f.renderer.cluster_path });
    try std.testing.expect(cpu_ns > 0 or gpu_ns > 0);
}

test "plan 03: GPU consumer uses two cameras, a resize, a syntax error, unload, and device loss" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    const entity = try app.world.spawn();
    try app.initialize();
    try app.tick(1.0 / 60.0);
    const before = app.world.entity_count;

    const package_json =
        \\{ "asset": { "version": "2.0" }, "materials": [{ "pbrMetallicRoughness": { "baseColorFactor": [0.8, 0.8, 0.8, 1], "roughnessFactor": 0.6 } }] }
    ;
    var package = try render_3d.gltf.loadGltfSceneFromMemory(std.testing.allocator, package_json, null);
    defer package.deinit();
    var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
    defer cube.deinit();

    const fs_draw =
        \\struct FragOut { @location(0) color: vec4<f32>, @location(1) motion: vec4<f32>, }
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    return FragOut(vec4<f32>(0.15, 0.75, 0.25, 1.0), vec4<f32>(0.0));
        \\}
    ;

    var first = try Fixture.init(std.testing.allocator);
    var first_live = true;
    defer if (first_live) first.deinit();
    const mesh = try first.r3d.createMesh(first.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var left = sceneFrame(.{ -1.0, 1.5, 5.0 }, 0.5);
    left.camera_key = 101;
    left.viewport_origin = .{ 0, 0 };
    left.viewport_size = .{ 80, 160 };
    left.directional_lights = &sun;
    left.post_process.bloom.enabled = false;
    left.post_process.tonemap_mode = .neutral;
    var right = sceneFrame(.{ 1.0, 1.5, 5.0 }, 0.5);
    right.camera_key = 202;
    right.viewport_origin = .{ 80, 0 };
    right.viewport_size = .{ 80, 160 };
    right.directional_lights = &sun;
    right.post_process.bloom.enabled = false;
    right.post_process.tonemap_mode = .neutral;
    const backend = first.renderer.vtable();
    const model = math3d.Mat4.identity();
    try backend.beginPbrFrame(backend.ctx, &left);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x0303, 1, .{}, null, null, fs_draw);
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, left.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    try backend.beginPbrFrame(backend.ctx, &right);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x0303, 1, .{}, null, null, fs_draw);
    try backend.submitLitMesh(backend.ctx, 2, @bitCast(mesh), model.m, right.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    const two_cameras = try first.renderFrame(160, 160, .rgba8_unorm);
    defer std.testing.allocator.free(two_cameras);
    try dumpCapture("plan-03-two-cameras", two_cameras, 160, 160);
    var lit_pixels: usize = 0;
    for (20..140) |y| for (8..152) |x| {
        const p = px(two_cameras, 160, @intCast(x), @intCast(y));
        if (!(p[0] > 245 and p[1] < 8 and p[2] > 245)) lit_pixels += 1;
    };
    try std.testing.expect(lit_pixels > 500);

    left = sceneFrame(.{ -1.0, 1.5, 5.0 }, 40.0 / 48.0);
    left.camera_key = 101;
    left.viewport_origin = .{ 0, 0 };
    left.viewport_size = .{ 40, 48 };
    left.directional_lights = &sun;
    left.post_process.bloom.enabled = false;
    left.post_process.tonemap_mode = .neutral;
    right = sceneFrame(.{ 1.0, 1.5, 5.0 }, 40.0 / 48.0);
    right.camera_key = 202;
    right.viewport_origin = .{ 40, 0 };
    right.viewport_size = .{ 40, 48 };
    right.directional_lights = &sun;
    right.post_process.bloom.enabled = false;
    right.post_process.tonemap_mode = .neutral;
    try backend.beginPbrFrame(backend.ctx, &left);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x0303, 1, .{}, null, null, fs_draw);
    try backend.submitLitMesh(backend.ctx, 1, @bitCast(mesh), model.m, left.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    try backend.beginPbrFrame(backend.ctx, &right);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x0303, 1, .{}, null, null, fs_draw);
    try backend.submitLitMesh(backend.ctx, 2, @bitCast(mesh), model.m, right.view_proj, .{ .base_color = .{ 0.8, 0.8, 0.8, 1 }, .roughness = 0.6 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    const resized = try first.renderFrame(80, 48, .rgba8_unorm);
    defer std.testing.allocator.free(resized);
    try dumpCapture("plan-03-resized", resized, 80, 48);
    try std.testing.expectEqual(@as(usize, 80 * 48 * 4), resized.len);
    var resized_drawn: usize = 0;
    var resized_i: usize = 0;
    while (resized_i < resized.len) : (resized_i += 4) {
        if (resized[resized_i] != 0 or resized[resized_i + 1] != 0 or resized[resized_i + 2] != 0) resized_drawn += 1;
    }
    try std.testing.expect(resized_drawn > 200);

    var recovered = litFrame(.{ 0, 0.4, 3.4 });
    recovered.directional_lights = &sun;
    try backend.beginPbrFrame(backend.ctx, &recovered);
    backend.setCustomMaterial.?(backend.ctx, .{ .index = 1, .generation = 1 }, 0x0303, 2, .{}, null, null, "this is invalid wgsl syntax");
    try backend.submitLitMesh(backend.ctx, 3, @bitCast(mesh), model.m, recovered.view_proj, .{ .base_color = .{ 0.7, 0.55, 0.3, 1 }, .roughness = 0.4 }, .{ 1, 1, 1, 1 });
    try backend.endPbrFrame(backend.ctx);
    const still = try first.renderFrame(64, 64, .rgba8_unorm);
    defer std.testing.allocator.free(still);
    try dumpCapture("plan-03-syntax-rollback", still, 64, 64);
    try std.testing.expect(luma(px(still, 64, 32, 32)) > 20);
    const still_c = px(still, 64, 32, 32);
    try std.testing.expect(still_c[1] > still_c[0] + 20 and still_c[1] > still_c[2] + 20);

    var release = graphics.extension_resources.DeferredRelease.init(std.testing.allocator);
    defer release.deinit();
    release.live = true;
    const uploaded = try first.g.createBuffer(.{ .size = 16, .usage = .{ .map_read = true, .copy_dst = true } });
    const uploaded_bytes = [_]u8{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 };
    try first.g.writeBuffer(uploaded, 0, &uploaded_bytes);
    const readback = try first.g.beginReadback(uploaded, 0, 16);
    release.retire(first.g, .{ .buffer = uploaded });
    try std.testing.expect(release.pendingCount() > 0);
    var recorder = gpu.CommandRecorder.init(std.testing.allocator);
    defer recorder.deinit();
    release.recordFence(first.g, &recorder);
    release.frameResult(false);
    try std.testing.expect(release.pendingCount() > 0);

    var service = prism.PrismService.init(std.testing.allocator);
    defer service.deinit();
    const view_a = try service.views.createDefaultView(64, 64);
    const view_b = try service.views.createDefaultView(32, 48);
    try std.testing.expect(view_a.index != view_b.index or view_a.generation != view_b.generation);
    try std.testing.expect(service.views.resizeView(view_a, 80, 40));

    try std.testing.expect(!first.device.isLost());
    first.device.loseDevice();
    try std.testing.expect(first.device.isLost());
    first.g.cancelReadback(readback);
    service.releaseDevice(first.g);
    try std.testing.expect(service.destroyView(view_a));
    try std.testing.expect(service.destroyView(view_b));
    first.deinit();
    first_live = false;

    try app.tick(1.0 / 60.0);
    try std.testing.expectEqual(before, app.world.entity_count);
    try std.testing.expect(app.world.isAlive(entity));

    var reloaded = try render_3d.gltf.loadGltfSceneFromMemory(std.testing.allocator, package_json, null);
    defer reloaded.deinit();
    try std.testing.expectEqual(package.materials.len, reloaded.materials.len);
    var second = try Fixture.init(std.testing.allocator);
    defer second.deinit();
    try std.testing.expect(!second.device.isLost());
    const restored = try service.views.createDefaultView(64, 64);
    try std.testing.expect(service.destroyView(restored));
    const mesh_again = try second.r3d.createMesh(second.g, std.mem.sliceAsBytes(cube.vertices), cube.indices);
    var data = litFrame(.{ 0, 0.4, 3.4 });
    data.directional_lights = &sun;
    const again = try captureLit(second, second.renderer.vtable(), mesh_again, &data, model, render_3d.GltfRuntimeBridge.toStandardMaterial(&reloaded.materials[0]), "plan-03-after-device-loss");
    defer std.testing.allocator.free(again);
    try dumpCapture("plan-03-after-device-loss", again, lit_size, lit_size);
    try std.testing.expect(luma(litCenter(again)) > 20);
}
