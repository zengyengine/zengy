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

test "0.5 gallery: effects survive cameras that open and close" {
    const allocator = std.testing.allocator;
    var empty = try Harness.init(.{});
    defer empty.deinit();
    const base = try empty.renderSplit();
    defer allocator.free(base);

    var h = try Harness.init(.all);
    defer h.deinit();
    // Each round leaves several views behind; without their release the slots of `max_views` run out.
    for (0..gallery.common.max_views) |_| {
        const split = try h.renderSplit();
        defer allocator.free(split);
        try std.testing.expect(changed(base, split, 196, 99, 195) >= 20);
        for (0..2) |_| allocator.free(try h.render(96, 96));
    }
    var used: usize = 0;
    for (h.app.resources.get(gallery.Trail).?.billboard.views) |view| used += @intFromBool(view.id != null);
    try std.testing.expectEqual(@as(usize, 1), used);
    used = 0;
    for (h.app.resources.get(gallery.Shockwave).?.views) |view| used += @intFromBool(view.id != null);
    try std.testing.expectEqual(@as(usize, 1), used);
}

test "0.5 gallery: beams may change between preparation and drawing" {
    const allocator = std.testing.allocator;
    var h = try Harness.init(.{ .beams = true });
    defer h.deinit();
    const beams = h.app.resources.get(gallery.Beams).?;
    const before = try h.render(96, 96);
    defer allocator.free(before);
    // The same tick is drawn again from what was uploaded.
    beams.beams = &.{};
    const same_tick = try h.render(96, 96);
    defer allocator.free(same_tick);
    try std.testing.expectEqualSlices(u8, before, same_tick);
    try h.app.tick(1.0 / 60.0);
    allocator.free(try h.render(96, 96));
    try std.testing.expectEqual(@as(u32, 0), beams.count);
}

/// Matrices a transparent provider, an opaque provider, and a pass after the temporal resolve receive.
const CameraProbe = struct {
    transparent: prism.ViewData = .{},
    scene: prism.ViewData = .{},
    after_resolve: prism.ViewData = .{},
    after_resolve_seen: bool = false,

    fn queue(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
        const self: *CameraProbe = @ptrCast(@alignCast(raw.?));
        if (draws.phase == .transparent) self.transparent = draws.frame.view else self.scene = draws.frame.view;
    }

    fn afterResolve(raw: ?*anyopaque, context: *prism.RenderExtensionContext) anyerror!void {
        const self: *CameraProbe = @ptrCast(@alignCast(raw.?));
        self.after_resolve = context.view;
        self.after_resolve_seen = true;
    }
};

test "0.5 gallery: transparent effects share the jittered scene camera before the temporal resolve" {
    var h = try Harness.init(.{});
    defer h.deinit();
    const service = h.service.?;
    service.views.default_settings.anti_aliasing = .taa;
    var backend = prism.RecordingBackend.init(std.testing.allocator, .{ .supports_taa = true });
    defer backend.deinit();
    service.setBackend(backend.vtable());
    defer service.setBackend(null);
    var probe: CameraProbe = .{};
    try service.extensions.addDrawProvider(.{ .name = "tests.transparent", .owner_id = 99, .ctx = &probe, .queue = CameraProbe.queue });
    try service.extensions.addDrawProvider(.{ .name = "tests.opaque", .owner_id = 99, .phase = .opaque_geometry, .ctx = &probe, .queue = CameraProbe.queue });
    try service.extensions.registerHook(.{
        .id = "tests.after_resolve_camera",
        .owner_id = 99,
        .point = .before_bloom,
        .ctx = &probe,
        .execute = CameraProbe.afterResolve,
        .accesses = &.{.{ .resource = .scene_color, .mode = .read }},
    });
    const camera = sceneFrame(.{ 0, 1, 5 }, 1);
    for (0..4) |i| {
        probe.after_resolve_seen = false;
        std.testing.allocator.free(try h.render(96, 96));
        try std.testing.expectEqual(@as(u64, i + 1), h.renderer.taa_resolve_draw_count);
        // Transparent plugins draw with the lit transparent meshes, before the resolve, so they use the jittered camera.
        try std.testing.expectEqual(probe.scene.view_proj, probe.transparent.view_proj);
        try std.testing.expectEqual(probe.scene.proj_matrix, probe.transparent.proj_matrix);
        try std.testing.expect(!std.mem.eql(f32, &camera.view_proj, &probe.transparent.view_proj));
        try std.testing.expect(!std.mem.eql(f32, &camera.proj_matrix, &probe.transparent.proj_matrix));
        try std.testing.expectEqual(probe.transparent.view_proj, probe.transparent.depth_view_proj);
        try std.testing.expectEqual(probe.scene.view_proj, probe.transparent.depth_view_proj);
        // Passes after the resolve keep the plain camera. Depth stays the jittered scene matrix.
        try std.testing.expect(probe.after_resolve_seen);
        try std.testing.expectEqual(camera.view_proj, probe.after_resolve.view_proj);
        try std.testing.expectEqual(camera.proj_matrix, probe.after_resolve.proj_matrix);
        try std.testing.expectEqual(probe.scene.view_proj, probe.after_resolve.depth_view_proj);
    }
}

test "0.5 gallery: emitters draw one by one, far particles first" {
    var h = try Harness.init(.{ .emitters = true });
    defer h.deinit();
    for (0..2) |i| {
        const entity = try h.app.world.spawn();
        try h.app.world.set(entity, gallery.Emitter, .{ .origin = .{ 0, 0, @as(f32, @floatFromInt(i)) - 2 } });
    }
    try h.app.tick(1.0 / 60.0);
    std.testing.allocator.free(try h.render(96, 96));
    const state = h.app.resources.get(gallery.Emitters).?;
    try std.testing.expectEqual(@as(usize, 3), h.service.?.phase_stats[@backingInt(prism.RenderPhase.transparent)].draws);
    const eye = [3]f32{ 0, 1, 5 };
    const forward = sceneFrame(eye, 1).camera_forward;
    const each = state.live / 3;
    for (0..3) |e| {
        var previous = std.math.inf(f32);
        for (state.particles[e * each ..][0..each]) |particle| {
            var depth: f32 = 0;
            for (0..3) |axis| depth += (particle.position_size[axis] - eye[axis]) * forward[axis];
            try std.testing.expect(depth <= previous);
            previous = depth;
        }
    }
}

test "0.5 gallery: items beyond the capacity are reported once" {
    var h = try Harness.init(.{ .emitters = true, .beams = true });
    defer h.deinit();
    for (0..8) |_| {
        const entity = try h.app.world.spawn();
        try h.app.world.set(entity, gallery.Emitter, .{});
    }
    const many: [20]gallery.Beam = @splat(.{ .from = .{ -1, 0, 0 }, .to = .{ 1, 0, 0 } });
    h.app.resources.get(gallery.Beams).?.beams = &many;
    const before = h.app.diagnostics.total_logs;
    for (0..3) |_| {
        try h.app.tick(1.0 / 60.0);
        std.testing.allocator.free(try h.render(96, 96));
    }
    try std.testing.expectEqual(@as(u64, 2), h.app.diagnostics.total_logs - before);
}

test "0.5 gallery: motion stays smooth after a very long session" {
    var h = try Harness.init(.{ .trail = true, .emitters = true, .beams = true });
    defer h.deinit();
    const time = h.app.resources.get(engine.Time).?;
    const trail = h.app.resources.get(gallery.Trail).?;
    const emitters = h.app.resources.get(gallery.Emitters).?;
    const beams = h.app.resources.get(gallery.Beams).?;
    // A year: an f32 clock would advance in steps of two seconds.
    time.elapsed_s = 365.0 * 24 * 3600;
    try h.app.tick(1.0 / 60.0);
    std.testing.allocator.free(try h.render(96, 96));
    const start = [_]f32{ trail.elapsed, emitters.elapsed, beams.elapsed };
    try h.app.tick(1.0 / 60.0);
    std.testing.allocator.free(try h.render(96, 96));
    const periods = [_]f32{ std.math.tau, 1.0 / 0.6, std.math.tau };
    for (start, [_]f32{ trail.elapsed, emitters.elapsed, beams.elapsed }, periods) |a, b, period| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0 / 60.0), @mod(b - a, period), 1e-4);
    }
}

/// Device whose layout creation fails while it is asked to; everything else reaches the real one.
const FlakyDevice = struct {
    real: gpu.GpuDevice,
    vtable: gpu.GpuDevice.VTable,
    fail: bool = true,
    buffers: i32 = 0,
    var current: *FlakyDevice = undefined;

    fn createBuffer(ctx: *anyopaque, desc: gpu.BufferDesc) anyerror!gpu.BufferHandle {
        const handle = try current.real.vtable.create_buffer(ctx, desc);
        current.buffers += 1;
        return handle;
    }
    fn destroyBuffer(ctx: *anyopaque, handle: gpu.BufferHandle) void {
        current.buffers -= 1;
        current.real.vtable.destroy_buffer(ctx, handle);
    }
    fn createLayout(ctx: *anyopaque, desc: gpu.BindGroupLayoutDesc) anyerror!gpu.BindGroupLayoutHandle {
        if (current.fail) return error.OutOfMemory;
        return current.real.vtable.create_bind_group_layout(ctx, desc);
    }
    fn createGroup(ctx: *anyopaque, desc: gpu.BindGroupDesc) anyerror!gpu.BindGroupHandle {
        if (current.fail) return error.OutOfMemory;
        return current.real.vtable.create_bind_group(ctx, desc);
    }
};

test "0.5 gallery: a failed setup leaves nothing behind and is retried" {
    var h = try Harness.init(.{});
    defer h.deinit();
    var flaky: FlakyDevice = .{ .real = h.g, .vtable = h.g.vtable.* };
    FlakyDevice.current = &flaky;
    flaky.vtable.create_buffer = FlakyDevice.createBuffer;
    flaky.vtable.destroy_buffer = FlakyDevice.destroyBuffer;
    flaky.vtable.create_bind_group_layout = FlakyDevice.createLayout;
    flaky.vtable.create_bind_group = FlakyDevice.createGroup;
    const device: gpu.GpuDevice = .{ .ctx = h.g.ctx, .vtable = &flaky.vtable };
    var billboard = gallery.common.Billboard.init(std.testing.allocator, .{ .data_size = 256 });
    defer billboard.deinit();
    const camera = gallery.common.Camera.from(.{}, 0);
    for (0..3) |_| try std.testing.expectError(error.OutOfMemory, billboard.ensure(device, 1));
    try std.testing.expectEqual(@as(i32, 0), flaky.buffers);
    flaky.fail = false;
    try billboard.ensure(device, 1);
    flaky.fail = true;
    for (0..3) |_| try std.testing.expectError(error.OutOfMemory, billboard.viewObjects(device, .invalid, camera));
    try std.testing.expectEqual(@as(i32, 1), flaky.buffers);
    flaky.fail = false;
    _ = try billboard.viewObjects(device, .invalid, camera);
    billboard.release();
    try std.testing.expectEqual(@as(i32, 0), flaky.buffers);
}
