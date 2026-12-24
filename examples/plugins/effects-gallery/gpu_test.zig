//! Real-adapter pixel tests of the effect gallery: independent plugins, depth test, bloom, multiview,
//! resize and unload. Nothing here needs a compute pipeline; the emitters draw indirectly from CPU data.
//! Set `ZENGY_GALLERY_DUMP=<file.ppm>` to also write a screenshot of all four effects.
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
const gallery = @import("effects_gallery");

const gpu = graphics.gpu;
const frame = graphics.frame;
const pbr = render_3d.pbr;
const math3d = render_3d.math3d;

const Effects = struct {
    trail: bool = false,
    emitters: bool = false,
    beams: bool = false,
    shockwave: bool = false,

    const all: Effects = .{ .trail = true, .emitters = true, .beams = true, .shockwave = true };
};

fn provideGraphicsLifetimeCapability(_: *anyopaque) !void {}

fn testGraphicsLifetimeModule() engine.Module {
    return .{
        .descriptor = .{ .id = "tests.graphics_lifetime", .version = "1.0.0", .provides_capabilities = &.{"engine.graphics.device/1"} },
        .build = provideGraphicsLifetimeCapability,
    };
}

/// One device, one PBR renderer and, when any effect is enabled, one App with its plugins.
const Harness = struct {
    device: *wgpu_gpu.Device,
    g: gpu.GpuDevice,
    r3d: gpu_3d.Renderer3D,
    renderer: gpu_3d.PbrRenderer,
    textures: graphics.textures.TextureStore,
    app: engine.App,
    service: ?*prism.PrismService = null,
    wall: ?u64 = null,
    bloom: bool = false,

    fn init(effects: Effects) !*Harness {
        const allocator = std.testing.allocator;
        const device = wgpu_gpu.Device.initHeadless(allocator) catch |err| {
            if (requireGpu()) return err;
            return error.SkipZigTest;
        };
        const self = try allocator.create(Harness);
        self.* = .{
            .device = device,
            .g = device.gpuDevice(),
            .r3d = gpu_3d.Renderer3D.init(allocator),
            .renderer = undefined,
            .textures = graphics.textures.TextureStore.init(allocator),
            .app = engine.App.init(allocator, .{}),
        };
        self.renderer = try gpu_3d.PbrRenderer.init(allocator, &self.r3d);

        const app = &self.app;
        try app.resources.insert(gallery.Trail, gallery.Trail.init(allocator));
        try app.resources.insert(gallery.Emitters, gallery.Emitters.init(allocator));
        try app.resources.insert(gallery.Beams, gallery.Beams.init(allocator));
        try app.resources.insert(gallery.Shockwave, gallery.Shockwave.init(allocator));
        app.resources.get(gallery.Shockwave).?.fixed_radius = 0.28;
        try app.registerModule(prism.module());
        try app.registerModule(testGraphicsLifetimeModule());
        if (effects.trail) try app.addPlugin(gallery.TrailPlugin);
        if (effects.emitters) try app.addPlugin(gallery.EmitterPlugin);
        if (effects.beams) try app.addPlugin(gallery.BeamPlugin);
        if (effects.shockwave) try app.addPlugin(gallery.ShockwavePlugin);
        try app.initialize();
        if (effects.emitters) {
            const entity = try app.world.spawn();
            try app.world.set(entity, gallery.Emitter, .{ .origin = .{ 0, -0.2, 0 } });
        }
        try app.tick(1.0 / 60.0);

        self.service = app.resources.get(prism.PrismService).?;
        self.renderer.setPrismService(self.service.?);
        return self;
    }

    fn detach(self: *Harness) void {
        if (self.service) |service| self.renderer.clearPrismService(service);
        self.service = null;
    }

    fn deinit(self: *Harness) void {
        const allocator = std.testing.allocator;
        self.detach();
        self.app.deinit();
        self.renderer.deinit();
        self.r3d.deinit();
        self.textures.deinit(self.g);
        self.device.deinit();
        allocator.destroy(self);
    }

    /// An opaque slab between the camera and every effect.
    fn addWall(self: *Harness) !void {
        var cube = try render_3d.gltf.createCubeMesh(std.testing.allocator, 1.0);
        defer cube.deinit();
        self.wall = @bitCast(try self.r3d.createMesh(self.g, std.mem.sliceAsBytes(cube.vertices), cube.indices));
    }

    fn queue(self: *Harness, data: *pbr.ExtractedPbrFrame) !void {
        data.post_process.bloom.enabled = self.bloom;
        const backend = self.renderer.vtable();
        try backend.beginPbrFrame(backend.ctx, data);
        if (self.wall) |mesh| {
            const model = math3d.Mat4.mul(math3d.Mat4.translation(0, 0, 2), math3d.Mat4.scale(12, 12, 0.1));
            const mvp = math3d.Mat4.mul(.{ .m = data.view_proj }, model);
            try backend.submitLitMesh(backend.ctx, mesh, mesh, model.m, mvp.m, .{}, .{ 1, 1, 1, 1 });
        }
    }

    fn render(self: *Harness, width: u32, height: u32) ![]u8 {
        var data = sceneFrame(.{ 0, 1, 5 }, @as(f32, @floatFromInt(width)) / @as(f32, @floatFromInt(height)));
        data.viewport_size = .{ width, height };
        try self.queue(&data);
        return self.present(width, height);
    }

    /// Two cameras side by side. The origins are non-zero so that neither view takes the whole target.
    fn renderSplit(self: *Harness) ![]u8 {
        var left = sceneFrame(.{ 0, 1, 5 }, 1);
        left.camera_key = 1;
        left.viewport_origin = .{ 1, 0 };
        left.viewport_size = .{ 96, 96 };
        try self.queue(&left);
        var right = sceneFrame(.{ 2.5, 1.5, 4 }, 1);
        right.camera_key = 2;
        right.viewport_origin = .{ 99, 0 };
        right.viewport_size = .{ 96, 96 };
        try self.queue(&right);
        return self.present(196, 96);
    }

    fn present(self: *Harness, width: u32, height: u32) ![]u8 {
        const allocator = std.testing.allocator;
        const format: gpu.TextureFormat = .rgba8_unorm;
        const target = try self.g.createTexture(.{ .width = width, .height = height, .format = format, .usage = .{ .render_attachment = true, .copy_src = true } });
        defer self.g.destroyTexture(target);
        const view = try self.g.createTextureView(.{ .texture = target });
        defer self.g.destroyTextureView(view);

        var recorder = gpu.CommandRecorder.init(allocator);
        defer recorder.deinit();
        var input: frame.FrameInput = .{
            .device = self.g,
            .recorder = &recorder,
            .textures = &self.textures,
            .target = .{ .width = width, .height = height, .dpi_scale = 1, .color_format = format },
            .clear = .{ .r = 0, .g = 0, .b = 0, .a = 1 },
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
        const staging = try self.g.createBuffer(.{ .size = @as(u64, row_pitch) * height, .usage = .{ .map_read = true, .copy_dst = true } });
        defer self.g.destroyBuffer(staging);
        var copy = gpu.CommandRecorder.init(allocator);
        defer copy.deinit();
        try copy.copyTextureToBuffer(.{ .texture = target }, staging, .{ .bytes_per_row = row_pitch, .rows_per_image = height }, .{ .width = width, .height = height });
        try self.g.submit(copy.slice());
        const raw = try allocator.alloc(u8, @as(usize, row_pitch) * height);
        defer allocator.free(raw);
        try self.g.readBufferBlocking(staging, 0, raw);
        const tight = try allocator.alloc(u8, @as(usize, width) * 4 * height);
        for (0..height) |row| @memcpy(tight[row * width * 4 ..][0 .. width * 4], raw[row * row_pitch ..][0 .. width * 4]);
        return tight;
    }
};

fn sceneFrame(eye: [3]f32, aspect: f32) pbr.ExtractedPbrFrame {
    const view = math3d.Mat4.lookAt(.{ .x = eye[0], .y = eye[1], .z = eye[2] }, .{ .x = 0, .y = 0, .z = 0 }, .{ .x = 0, .y = 1, .z = 0 });
    const proj = math3d.Mat4.perspective(std.math.pi / 3.0, aspect, 0.1, 100.0);
    var result: pbr.ExtractedPbrFrame = .{};
    result.camera_position = eye;
    const forward = math3d.Vec3.normalize(.{ .x = -eye[0], .y = -eye[1], .z = -eye[2] });
    result.camera_forward = .{ forward.x, forward.y, forward.z };
    result.view_matrix = view.m;
    result.proj_matrix = proj.m;
    result.view_proj = math3d.Mat4.mul(proj, view).m;
    result.sky.kind = .solid_color;
    result.sky.solid_color = .{ 0.04, 0.04, 0.06 };
    return result;
}

/// Pixels of the rectangle whose colour moved by more than a rounding step.
fn changed(a: []const u8, b: []const u8, width: u32, x0: u32, x1: u32) usize {
    var count: usize = 0;
    for (0..a.len / 4 / width) |y| {
        for (x0..x1) |x| {
            const i = (y * width + x) * 4;
            for (0..3) |channel| {
                if (@abs(@as(i16, a[i + channel]) - @as(i16, b[i + channel])) > 12) {
                    count += 1;
                    break;
                }
            }
        }
    }
    return count;
}

fn renderOnce(effects: Effects, bloom: bool) ![]u8 {
    var harness = try Harness.init(effects);
    defer harness.deinit();
    harness.bloom = bloom;
    return harness.render(96, 96);
}

test "0.5 gallery: each effect draws on its own and the four coexist" {
    const allocator = std.testing.allocator;
    const baseline = try renderOnce(.{}, false);
    defer allocator.free(baseline);

    const singles = [_]Effects{ .{ .trail = true }, .{ .emitters = true }, .{ .beams = true }, .{ .shockwave = true } };
    for (singles) |effects| {
        const pixels = try renderOnce(effects, false);
        defer allocator.free(pixels);
        try std.testing.expect(changed(baseline, pixels, 96, 0, 96) >= 20);
    }

    // Together: two independent sets of plugins must differ from each other, and the distortion must
    // bend effects drawn by other plugins (the transparent phase precedes `.before_bloom` passes).
    const drawn = try renderOnce(.{ .trail = true, .emitters = true, .beams = true }, false);
    defer allocator.free(drawn);
    const all = try renderOnce(.all, false);
    defer allocator.free(all);
    try std.testing.expect(changed(baseline, all, 96, 0, 96) > changed(baseline, drawn, 96, 0, 96));
    try std.testing.expect(changed(drawn, all, 96, 0, 96) >= 20);
}

test "0.5 gallery: transparent draws are depth tested against opaque geometry" {
    const allocator = std.testing.allocator;
    var empty = try Harness.init(.{});
    defer empty.deinit();
    try empty.addWall();
    const baseline = try empty.render(96, 96);
    defer allocator.free(baseline);

    var harness = try Harness.init(.{ .trail = true, .emitters = true, .beams = true });
    defer harness.deinit();
    try harness.addWall();
    const hidden = try harness.render(96, 96);
    defer allocator.free(hidden);
    try std.testing.expectEqual(@as(usize, 0), changed(baseline, hidden, 96, 0, 96));
    // The draws were recorded, so the wall is what hid them.
    try std.testing.expect(harness.service.?.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws > 0);
}

test "0.5 gallery: emissive effects feed bloom" {
    const allocator = std.testing.allocator;
    const off = try renderOnce(.{ .beams = true }, false);
    defer allocator.free(off);
    const off_base = try renderOnce(.{}, false);
    defer allocator.free(off_base);
    const on = try renderOnce(.{ .beams = true }, true);
    defer allocator.free(on);
    const on_base = try renderOnce(.{}, true);
    defer allocator.free(on_base);
    // The glow reaches pixels the beams themselves do not cover.
    try std.testing.expect(changed(on_base, on, 96, 0, 96) > changed(off_base, off, 96, 0, 96));
}

test "0.5 gallery: split screen, resize and unload" {
    const allocator = std.testing.allocator;
    var empty = try Harness.init(.{});
    defer empty.deinit();
    const split_base = try empty.renderSplit();
    defer allocator.free(split_base);

    var harness = try Harness.init(.all);
    defer harness.deinit();
    const split = try harness.renderSplit();
    defer allocator.free(split);
    try std.testing.expect(changed(split_base, split, 196, 1, 97) >= 20);
    try std.testing.expect(changed(split_base, split, 196, 99, 195) >= 20);
    // One draw list per view: the beam batch is recorded for both cameras.
    try std.testing.expect(harness.service.?.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws > 0);
    harness.detach();

    var resized = try Harness.init(.all);
    defer resized.deinit();
    for ([_]u32{ 96, 128, 64, 96 }) |size| {
        const pixels = try resized.render(size, size);
        allocator.free(pixels);
    }
    const app = &resized.app;
    resized.detach();
    app.shutdown();
    try std.testing.expectEqual(@as(u64, 0), app.resources.get(gallery.Trail).?.billboard.generation);
    try std.testing.expectEqual(@as(u64, 0), app.resources.get(gallery.Emitters).?.billboard.generation);
    try std.testing.expectEqual(@as(u64, 0), app.resources.get(gallery.Beams).?.billboard.generation);
    try std.testing.expectEqual(@as(u64, 0), app.resources.get(gallery.Shockwave).?.generation);
}

test "0.5 gallery: screenshot" {
    const path = getenv("ZENGY_GALLERY_DUMP") orelse return;
    var harness = try Harness.init(.all);
    defer harness.deinit();
    harness.bloom = true;
    const width = 960;
    const height = 640;
    const pixels = try harness.render(width, height);
    defer std.testing.allocator.free(pixels);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(std.testing.allocator);
    try bytes.print(std.testing.allocator, "P6\n{d} {d}\n255\n", .{ width, height });
    var i: usize = 0;
    while (i < pixels.len) : (i += 4) try bytes.appendSlice(std.testing.allocator, pixels[i..][0..3]);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = std.mem.span(path), .data = bytes.items });
}
