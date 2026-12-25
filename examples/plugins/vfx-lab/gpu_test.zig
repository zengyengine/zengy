//! Real-adapter integration test for the compute-driven HDR energy VFX plugin.
extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;

fn requireGpu() bool {
    const value = getenv("ZENGY_REQUIRE_GPU") orelse return false;
    return value[0] == '1' and value[1] == 0;
}

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");
const wgpu_gpu = @import("wgpu_gpu");
const gpu_3d = @import("gpu_3d");
const render_3d = @import("render_3d");
const vfx_lab = @import("vfx_lab");

const gpu = graphics.gpu;
const frame = graphics.frame;
const pbr = render_3d.pbr;
const math3d = render_3d.math3d;

fn provideGraphicsLifetimeCapability(_: *anyopaque) !void {}

fn testGraphicsLifetimeModule() engine.Module {
    return .{
        .descriptor = .{
            .id = "tests.graphics_lifetime",
            .version = "1.0.0",
            .provides_capabilities = &.{"engine.graphics.device/1"},
        },
        .build = provideGraphicsLifetimeCapability,
    };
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

    fn renderFrame(self: *Fixture, width: u32, height: u32) ![]u8 {
        const format: gpu.TextureFormat = .rgba8_unorm;
        const target = try self.g.createTexture(.{
            .width = width,
            .height = height,
            .format = format,
            .usage = .{ .render_attachment = true, .copy_src = true },
        });
        defer self.g.destroyTexture(target);
        const view = try self.g.createTextureView(.{ .texture = target });
        defer self.g.destroyTextureView(view);

        var recorder = gpu.CommandRecorder.init(self.allocator);
        defer recorder.deinit();
        var input: frame.FrameInput = .{
            .device = self.g,
            .recorder = &recorder,
            .textures = &self.textures,
            .target = .{ .width = width, .height = height, .dpi_scale = 1, .color_format = format },
            .clear = .{ .r = 1, .g = 0, .b = 1, .a = 1 },
            .draw_commands = &.{},
            .color_target = .{ .view = view },
        };
        const renderer = self.renderer.frameRenderer();
        var submitted = false;
        defer if (renderer.frame_result) |notify| notify(renderer.ctx, submitted);
        try renderer.render(renderer.ctx, &input);
        try recorder.finish();
        try self.g.submit(recorder.slice());
        submitted = true;

        const row_pitch = gpu.alignedBytesPerRow(width * 4);
        const staging = try self.g.createBuffer(.{
            .size = @as(u64, row_pitch) * height,
            .usage = .{ .map_read = true, .copy_dst = true },
        });
        defer self.g.destroyBuffer(staging);
        var copy = gpu.CommandRecorder.init(self.allocator);
        defer copy.deinit();
        try copy.copyTextureToBuffer(.{ .texture = target }, staging, .{ .bytes_per_row = row_pitch, .rows_per_image = height }, .{ .width = width, .height = height });
        try self.g.submit(copy.slice());
        const raw = try self.allocator.alloc(u8, @as(usize, row_pitch) * height);
        defer self.allocator.free(raw);
        try self.g.readBufferBlocking(staging, 0, raw);
        const tight = try self.allocator.alloc(u8, @as(usize, width) * 4 * height);
        for (0..height) |row| @memcpy(tight[row * width * 4 ..][0 .. width * 4], raw[row * row_pitch ..][0 .. width * 4]);
        return tight;
    }
};

fn sceneFrame() pbr.ExtractedPbrFrame {
    const eye = [_]f32{ 0, 1, 5 };
    const view = math3d.Mat4.lookAt(.{ .x = eye[0], .y = eye[1], .z = eye[2] }, .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = math3d.Mat4.perspective(std.math.pi / 3.0, 1.0, 0.1, 100.0);
    var result: pbr.ExtractedPbrFrame = .{};
    result.camera_position = eye;
    const forward = math3d.Vec3.normalize(.{ .x = -eye[0], .y = -eye[1], .z = -eye[2] });
    result.camera_forward = .{ forward.x, forward.y, forward.z };
    result.view_matrix = view.m;
    result.proj_matrix = proj.m;
    result.view_proj = math3d.Mat4.mul(proj, view).m;
    result.sky.kind = .solid_color;
    result.sky.solid_color = .{ 0.8, 0.8, 0.8 };
    // Exercise the emission/bloom composition path rather than only shader compilation.
    result.post_process.bloom.enabled = true;
    return result;
}

fn luma(pixels: []const u8, width: u32, x: u32, y: u32) f32 {
    const i = (@as(usize, y) * width + x) * 4;
    return 0.2126 * @as(f32, @floatFromInt(pixels[i])) +
        0.7152 * @as(f32, @floatFromInt(pixels[i + 1])) +
        0.0722 * @as(f32, @floatFromInt(pixels[i + 2]));
}

test "0.5: third-party GPU effect records compute and instancing into live HDR" {
    var fixture = try Fixture.init(std.testing.allocator);
    defer fixture.deinit();

    // Capture the identical static PBR scene before installing the plugin.
    // A correctly created pipeline that draws zero pixels must now FAIL.
    const baseline_backend = fixture.renderer.vtable();
    var baseline_scene = sceneFrame();
    try baseline_backend.beginPbrFrame(baseline_backend.ctx, &baseline_scene);
    const baseline = try fixture.renderFrame(96, 96);
    defer std.testing.allocator.free(baseline);

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.resources.insert(vfx_lab.EnergyVfxState, vfx_lab.EnergyVfxState.init(std.testing.allocator));
    const state = app.resources.get(vfx_lab.EnergyVfxState).?;
    try app.registerModule(prism.module());
    try app.registerModule(testGraphicsLifetimeModule());
    try app.addPlugin(vfx_lab.EnergyVfxPlugin);
    try app.initialize();

    const service = app.resources.get(prism.PrismService).?;
    fixture.renderer.setPrismService(service);
    var renderer_attached = true;
    defer if (renderer_attached) fixture.renderer.clearPrismService(service);

    const backend = fixture.renderer.vtable();
    var data = sceneFrame();
    try backend.beginPbrFrame(backend.ctx, &data);
    const pixels = try fixture.renderFrame(96, 96);
    defer std.testing.allocator.free(pixels);

    // This tests shader compilation, GPU dispatch, compute-to-render synchronization,
    // instancing, and live HDR blending rather than only CPU-side pass registration.
    try std.testing.expectEqual(@as(u32, 1), state.frame_number);
    try std.testing.expect(state.simulation_pipeline != null);
    try std.testing.expect(state.drawing_pipeline != null);
    try std.testing.expectEqual(@as(usize, 2), service.extensions.gpu.count());
    try std.testing.expectEqual(@as(usize, 96 * 96 * 4), pixels.len);

    // The animated purple energy occupies the middle-right portion of the
    // image. Compare actual resolved RGBA8 pixels, not just draw counters.
    var changed_blue_pixels: usize = 0;
    for (25..62) |y| {
        for (24..74) |x| {
            const idx: usize = (y * 96 + x) * 4;
            if (@as(u16, pixels[idx + 2]) > @as(u16, baseline[idx + 2]) + 8 and
                pixels[idx + 2] > pixels[idx])
            {
                changed_blue_pixels += 1;
            }
        }
    }
    try std.testing.expect(changed_blue_pixels >= 8);

    // Two camera renders in one App tick must not advance the GPU simulation
    // twice, even though the Prism per-view epoch changes.
    var another_view = sceneFrame();
    try backend.beginPbrFrame(backend.ctx, &another_view);
    const second_view_pixels = try fixture.renderFrame(96, 96);
    defer std.testing.allocator.free(second_view_pixels);
    try std.testing.expectEqual(@as(u32, 1), state.frame_number);

    // Advancing the game clock, rather than drawing again, permits a new step.
    if (app.resources.get(engine.Time)) |time| {
        time.frame_count += 1;
        time.delta_s = 1.0 / 30.0;
    }
    var following_tick = sceneFrame();
    try backend.beginPbrFrame(backend.ctx, &following_tick);
    const advanced_pixels = try fixture.renderFrame(96, 96);
    defer std.testing.allocator.free(advanced_pixels);
    try std.testing.expectEqual(@as(u32, 2), state.frame_number);

    fixture.renderer.clearPrismService(service);
    renderer_attached = false;
    app.shutdown();
    try std.testing.expectEqual(@as(?gpu.ComputePipelineHandle, null), state.simulation_pipeline);
    try std.testing.expectEqual(@as(?gpu.RenderPipelineHandle, null), state.drawing_pipeline);
    try std.testing.expectEqual(@as(?gpu.BufferHandle, null), state.particles);
}
