//! Headless contract tests of the 0.5 render extension layer: graph-ordered GPU passes, draw phases,
//! preparation steps, deferred release and shader replacement. A fake `GpuDevice` stands in for a GPU.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;
const testing = std.testing;
const DeferredRelease = graphics.extension_resources.DeferredRelease;

/// Implements only the device entry points these tests reach; any other call is a test bug.
const FakeDevice = struct {
    next: u32 = 1,
    destroyed: u32 = 0,
    modules: u32 = 0,
    readback_ready: bool = false,

    fn device(self: *FakeDevice) gpu.GpuDevice {
        return .{ .ctx = self, .vtable = &vtable };
    }

    const vtable: gpu.GpuDevice.VTable = blk: {
        var v: gpu.GpuDevice.VTable = undefined;
        v.create_buffer = createBuffer;
        v.destroy_buffer = destroyBuffer;
        v.create_shader_module = createShaderModule;
        v.destroy_shader_module = destroyShaderModule;
        v.destroy_render_pipeline = destroyRenderPipeline;
        v.begin_readback = beginReadback;
        v.poll_readback = pollReadback;
        v.cancel_readback = null;
        v.poll = poll;
        v.now_ns = null;
        break :blk v;
    };

    fn self_(ctx: *anyopaque) *FakeDevice {
        return @ptrCast(@alignCast(ctx));
    }
    fn handle(ctx: *anyopaque, comptime H: type) H {
        const fake = self_(ctx);
        defer fake.next += 1;
        return .{ .index = fake.next, .generation = 1 };
    }
    fn createBuffer(ctx: *anyopaque, _: gpu.BufferDesc) anyerror!gpu.BufferHandle {
        return handle(ctx, gpu.BufferHandle);
    }
    fn destroyBuffer(ctx: *anyopaque, _: gpu.BufferHandle) void {
        self_(ctx).destroyed += 1;
    }
    fn createShaderModule(ctx: *anyopaque, desc: gpu.ShaderModuleDesc) anyerror!gpu.ShaderModuleHandle {
        if (std.mem.eql(u8, desc.wgsl, "broken")) return error.GpuValidation;
        self_(ctx).modules += 1;
        return handle(ctx, gpu.ShaderModuleHandle);
    }
    fn destroyShaderModule(ctx: *anyopaque, _: gpu.ShaderModuleHandle) void {
        self_(ctx).destroyed += 1;
    }
    fn destroyRenderPipeline(ctx: *anyopaque, _: gpu.RenderPipelineHandle) void {
        self_(ctx).destroyed += 1;
    }
    fn beginReadback(ctx: *anyopaque, _: gpu.BufferHandle, _: u64, _: u64) anyerror!gpu.ReadbackHandle {
        return handle(ctx, gpu.ReadbackHandle);
    }
    fn pollReadback(ctx: *anyopaque, _: gpu.ReadbackHandle, _: []u8) anyerror!bool {
        return self_(ctx).readback_ready;
    }
    fn poll(_: *anyopaque, _: bool) void {}
};

fn graphicsModule() engine.Module {
    const Build = struct {
        fn build(_: *anyopaque) !void {}
    };
    return .{
        .descriptor = .{ .id = "tests.graphics", .version = "1.0.0", .provides_capabilities = &.{"engine.graphics.device/1"} },
        .build = Build.build,
    };
}

const Log = struct {
    bytes: std.ArrayList(u8) = .empty,
    fail: u8 = 0,

    fn add(self: *Log, tag: u8) !void {
        try self.bytes.append(testing.allocator, tag);
        if (self.fail == tag) return error.InjectedFailure;
    }
};

var log: Log = .{};

fn record(comptime tag: u8) *const fn (?*anyopaque, *prism.RenderExtensionContext) anyerror!void {
    return struct {
        fn run(_: ?*anyopaque, context: *prism.RenderExtensionContext) anyerror!void {
            try context.frame.recorder.beginComputePass(.{});
            try context.frame.recorder.dispatch(1, 1, 1);
            try context.frame.recorder.endComputePass();
            try log.add(tag);
        }
    }.run;
}

/// Registers consumers before producers exist in name order, and two passes that only share `hdr_color`.
const ProducerPlugin = struct {
    pub const id = "tests.producer";
    pub const required_capabilities = &.{"engine.render.prism/1"};
    pub fn build(app: *engine.App) !void {
        try prism.registerPluginRenderResource(app, .{ .name = "tests.data" });
        try prism.registerPluginGpuPass(app, .{ .name = "z.simulate", .after = &.{"Shadow"}, .before = &.{"Local Shadows"}, .outputs = &.{"tests.data"}, .failure = .skip_pass, .execute = record('s') });
        try prism.registerPluginGpuPass(app, .{ .name = "a.draw", .point = .before_bloom, .inputs = &.{ "tests.data", "hdr_color" }, .outputs = &.{"hdr_color"}, .failure = .skip_pass, .execute = record('d') });
    }
};

const OtherPlugin = struct {
    pub const id = "tests.other";
    pub const required_capabilities = &.{"engine.render.prism/1"};
    pub fn build(app: *engine.App) !void {
        try prism.registerPluginGpuPass(app, .{ .name = "b.overlay", .point = .before_bloom, .inputs = &.{"hdr_color"}, .outputs = &.{"hdr_color"}, .execute = record('o') });
    }
};

fn testFrame(recorder: *gpu.CommandRecorder) graphics.frame.FrameInput {
    return .{ .device = undefined, .recorder = recorder, .textures = undefined, .target = .{ .width = 8, .height = 8, .dpi_scale = 1, .color_format = .rgba8_unorm }, .clear = .{}, .draw_commands = &.{} };
}

test "external passes run in graph order between built-ins, and independent plugins share hdr_color" {
    log = .{};
    defer log.bytes.deinit(testing.allocator);
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.addPlugin(ProducerPlugin);
    try app.addPlugin(OtherPlugin);
    try app.initialize();

    const service = app.resources.get(prism.PrismService).?;
    const graph = service.extensions.passes.?;
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var frame = testFrame(&recorder);
    var context: prism.RenderExtensionContext = .{ .point = .before_opaque, .view_id = prism.RenderViewId.invalid, .frame_epoch = 1, .frame = &frame };

    var cursor = service.extensions.gpu.begin();
    try testing.expectEqual(@as(usize, 0), try service.extensions.gpu.advance(graph, &cursor, "Shadow", &context));
    try testing.expectEqual(@as(usize, 1), try service.extensions.gpu.advance(graph, &cursor, "Local Shadows", &context));
    try testing.expectEqual(@as(usize, 0), try service.extensions.gpu.advance(graph, &cursor, "Forward+", &context));
    try testing.expectEqualStrings("s", log.bytes.items);
    try testing.expectEqual(@as(usize, 2), try service.extensions.gpu.advance(graph, &cursor, "Bloom", &context));
    // Unordered co-writers run in name order.
    try testing.expectEqualStrings("sdo", log.bytes.items);
    try testing.expectEqual(@as(usize, 0), try service.extensions.gpu.advance(graph, &cursor, null, &context));

    // A failed optional producer rolls back its commands and suppresses only its consumers.
    log.bytes.clearRetainingCapacity();
    log.fail = 's';
    recorder.reset();
    var second = service.extensions.gpu.begin();
    try testing.expectEqual(@as(usize, 1), try service.extensions.gpu.advance(graph, &second, null, &context));
    try testing.expectEqualStrings("so", log.bytes.items);
    try testing.expectEqual(@as(usize, 3), recorder.slice().len);
    try recorder.finish();

    app.shutdown();
}

test "draw phases sort transparent items back to front and merge contiguous instances" {
    var collector = prism.draw_phase.DrawCollector.init(testing.allocator);
    defer collector.deinit();
    const near_pipe: gpu.RenderPipelineHandle = .{ .index = 1, .generation = 1 };
    const far_pipe: gpu.RenderPipelineHandle = .{ .index = 2, .generation = 1 };
    try collector.add(.{ .pipeline = near_pipe, .position = .{ 0, 0, -1 }, .draw = .{ .vertices = .{ .vertex_count = 6 } } });
    try collector.add(.{ .pipeline = far_pipe, .position = .{ 0, 0, -9 }, .draw = .{ .vertices = .{ .vertex_count = 6 } } });
    try collector.add(.{ .pipeline = near_pipe, .position = .{ 0, 0, -0.5 }, .draw = .{ .vertices = .{ .vertex_count = 6, .first_instance = 1 } } });
    collector.sort(.transparent, .{ 0, 0, 0 }, .{ 0, 0, -1 });

    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    try recorder.beginRenderPass(.{});
    const stats = try collector.record(&recorder);
    try recorder.endRenderPass();
    // The far item comes first; the two near items share state and become one instanced draw.
    try testing.expectEqual(@as(usize, 2), stats.draws);
    try testing.expectEqual(@as(usize, 2), stats.pipeline_binds);
    var instance_counts: [2]u32 = @splat(0);
    var draws: usize = 0;
    for (recorder.slice()) |command| if (command == .draw) {
        instance_counts[draws] = command.draw.instance_count;
        draws += 1;
    };
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, &instance_counts);
}

test "deferred release waits for the submission that could use the resource" {
    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    release.live = true;
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();

    release.retire(device, .{ .buffer = .{ .index = 40, .generation = 1 } });
    // A frame that never reaches the GPU keeps the resource.
    release.recordFence(device, &recorder);
    release.frameResult(false);
    release.poll(device);
    try testing.expectEqual(@as(usize, 1), release.pendingCount());

    release.recordFence(device, &recorder);
    release.frameResult(true);
    release.poll(device);
    try testing.expectEqual(@as(usize, 1), release.pendingCount());
    fake.readback_ready = true;
    release.poll(device);
    try testing.expectEqual(@as(usize, 0), release.pendingCount());
    try testing.expectEqual(@as(u32, 1), fake.destroyed);

    // Without a frame owner nothing would ever complete, so destruction is immediate.
    release.flush();
    release.live = false;
    release.retire(device, .{ .buffer = .{ .index = 41, .generation = 1 } });
    try testing.expectEqual(@as(usize, 0), release.pendingCount());
}

const Builds = struct {
    count: u32 = 0,

    fn build(raw: ?*anyopaque, _: gpu.GpuDevice, _: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *Builds = @ptrCast(@alignCast(raw.?));
        self.count += 1;
        return .{ .render = .{ .index = self.count, .generation = 1 } };
    }
};

test "shader replacement keeps the last good pipeline and rebuilds per device generation" {
    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.glow", .ctx = &builds, .build = Builds.build };

    try shaders.register(7, "tests.glow", "v1");
    try testing.expectError(error.DuplicateShader, shaders.register(8, "tests.glow", "v1"));
    const first = try shaders.pipeline(request, device, 1, &release);
    try testing.expectEqual(first, try shaders.pipeline(request, device, 1, &release));
    try testing.expectEqual(@as(u32, 1), builds.count);

    try shaders.update("tests.glow", "broken");
    try testing.expectEqual(first, try shaders.pipeline(request, device, 1, &release));
    try testing.expectEqual(error.GpuValidation, shaders.last_error.?);
    // The rejected revision is not compiled again every frame.
    const modules = fake.modules;
    _ = try shaders.pipeline(request, device, 1, &release);
    try testing.expectEqual(modules, fake.modules);

    try shaders.update("tests.glow", "v2");
    const second = try shaders.pipeline(request, device, 1, &release);
    try testing.expect(second.render.index != first.render.index);
    try testing.expectEqual(@as(?anyerror, null), shaders.last_error);

    _ = try shaders.pipeline(request, device, 2, &release);
    try testing.expectEqual(@as(u32, 3), builds.count);
    try testing.expectEqual(@as(usize, 1), shaders.unregisterByOwner(7, &release));
    try testing.expectError(error.UnknownShader, shaders.pipeline(request, device, 2, &release));
}

const PreparePlugin = struct {
    pub const id = "tests.prepare";
    pub const required_capabilities = &.{"engine.render.prism/1"};
    var runs: u32 = 0;
    var last_delta: f32 = -1;

    fn run(_: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
        runs += 1;
        last_delta = context.delta_seconds;
    }

    pub fn build(app: *engine.App) !void {
        try prism.registerPluginPrepare(app, .{ .name = "tests.prepare.step", .run = run });
    }
};

test "preparation runs once per tick, pauses with the clock and repeats after loss" {
    PreparePlugin.runs = 0;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.addPlugin(PreparePlugin);
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    var fake: FakeDevice = .{};
    const device = fake.device();
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();

    const time = app.resources.get(engine.Time).?;
    time.advance(0.5, 1.0 / 60.0);
    try service.runPrepare(device, &recorder);
    try service.runPrepare(device, &recorder); // Second camera, same tick.
    service.deviceFrameResult(true);
    try testing.expectEqual(@as(u32, 1), PreparePlugin.runs);

    // Two ticks between presented frames are covered by one step.
    time.advance(0.25, 1.0 / 60.0);
    time.advance(0.25, 1.0 / 60.0);
    try service.runPrepare(device, &recorder);
    try testing.expectApproxEqAbs(@as(f32, 0.5), PreparePlugin.last_delta, 0.0001);
    // The frame was dropped: its recorded work is produced again.
    service.deviceFrameResult(false);
    try service.runPrepare(device, &recorder);
    try testing.expectEqual(@as(u32, 3), PreparePlugin.runs);
    service.deviceFrameResult(true);

    time.paused = true;
    time.advance(0.5, 1.0 / 60.0);
    try service.runPrepare(device, &recorder);
    try testing.expectEqual(@as(f32, 0), PreparePlugin.last_delta);
    app.shutdown();
}
