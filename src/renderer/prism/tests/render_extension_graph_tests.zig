//! Headless contract tests of the 0.5 render extension layer: graph-ordered GPU passes, draw phases,
//! preparation steps, deferred release and shader replacement. A fake `GpuDevice` stands in for a GPU.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");
const render_3d = @import("render_3d");

const gpu = graphics.gpu;
const testing = std.testing;
const DeferredRelease = graphics.extension_resources.DeferredRelease;

/// Implements only the device entry points these tests reach; any other call is a test bug.
const FakeDevice = struct {
    next: u32 = 1,
    destroyed: u32 = 0,
    modules: u32 = 0,
    readback_ready: bool = false,
    readback_cancelled: bool = false,
    lost: bool = false,

    fn lose(self: *FakeDevice) void {
        self.lost = true;
    }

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
        v.cancel_readback = cancelReadback;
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
        const fake = self_(ctx);
        if (fake.lost) return error.GpuFailure;
        if (fake.readback_cancelled) return false;
        return fake.readback_ready;
    }
    fn cancelReadback(ctx: *anyopaque, _: gpu.ReadbackHandle) void {
        self_(ctx).readback_cancelled = true;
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

test "dependency invalidation rebuilds only dependents and keeps the last good pipeline" {
    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.lit", .ctx = &builds, .build = Builds.build };

    try shaders.register(3, "tests.lit", "v1");
    try shaders.register(3, "tests.other", "other");
    try shaders.setDependencies("tests.lit", &.{"lib://noise"});
    const first = try shaders.pipeline(request, device, 1, &release);
    try testing.expectEqual(@as(usize, 0), shaders.invalidateDependency("lib://unrelated"));
    try testing.expectEqual(@as(?u64, 1), shaders.revision("tests.lit"));
    try testing.expectEqual(@as(usize, 1), shaders.invalidateDependency("lib://noise"));
    try testing.expectEqual(@as(?u64, 2), shaders.revision("tests.lit"));
    try testing.expectEqual(@as(?u64, 1), shaders.revision("tests.other"));

    try shaders.update("tests.lit", "broken");
    try testing.expectEqual(first, try shaders.pipeline(request, device, 1, &release));
    try testing.expectEqual(error.GpuValidation, shaders.last_error.?);
}

test "plugin unload waits for pending frames and device loss drops cached pipelines" {
    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    release.live = true;
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.plugin", .ctx = &builds, .build = Builds.build };

    try shaders.register(9, "tests.plugin", "v1");
    _ = try shaders.pipeline(request, device, 1, &release);
    try testing.expectEqual(@as(usize, 1), shaders.unregisterByOwner(9, &release));
    try testing.expect(release.pendingCount() > 0);
    release.recordFence(device, &recorder);
    release.frameResult(false);
    release.poll(device);
    try testing.expect(release.pendingCount() > 0);

    try shaders.register(9, "tests.plugin", "v1");
    _ = try shaders.pipeline(request, device, 1, &release);
    shaders.releaseDevice(&release);
    // Sources stay registered. A new device generation rebuilds instead of reusing the lost pipeline.
    _ = try shaders.pipeline(request, device, 2, &release);
    try testing.expect(builds.count >= 2);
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

test "a rejected shader is built again only after an update" {
    var fake: FakeDevice = .{};
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    const Failing = struct {
        fn build(raw: ?*anyopaque, _: gpu.GpuDevice, _: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
            const n: *u32 = @ptrCast(@alignCast(raw.?));
            n.* += 1;
            return error.GpuValidation;
        }
    };
    var attempts: u32 = 0;
    try shaders.register(7, "tests.bad", "v1");
    for (0..10) |_| _ = shaders.pipeline(.{ .shader = "tests.bad", .ctx = &attempts, .build = Failing.build }, fake.device(), 1, &release) catch {};
    try testing.expectEqual(@as(u32, 1), attempts);
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.bad", .ctx = &attempts, .build = Failing.build };
    try testing.expectError(error.GpuValidation, shaders.pipeline(request, fake.device(), 1, &release));
    try shaders.update("tests.bad", "v2");
    try testing.expectError(error.GpuValidation, shaders.pipeline(request, fake.device(), 1, &release));
    // Another device may accept what this one rejected.
    try testing.expectError(error.GpuValidation, shaders.pipeline(request, fake.device(), 2, &release));
    try testing.expectEqual(@as(u32, 3), attempts);
}

const Nested = struct {
    shaders: *prism.ShaderRegistry,
    release: *DeferredRelease,
    builds: u32 = 0,

    fn inner(raw: ?*anyopaque, _: gpu.GpuDevice, _: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *Nested = @ptrCast(@alignCast(raw.?));
        self.builds += 1;
        return .{ .render = .{ .index = 100 + self.builds, .generation = 1 } };
    }
    fn outer(raw: ?*anyopaque, device: gpu.GpuDevice, _: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *Nested = @ptrCast(@alignCast(raw.?));
        for (0..64) |i| _ = try self.shaders.pipeline(.{ .shader = "tests.inner", .variant = i, .ctx = self, .build = inner }, device, 1, self.release);
        self.builds += 1;
        return .{ .render = .{ .index = 7, .generation = 1 } };
    }
};

test "a pipeline build may request other pipelines" {
    var fake: FakeDevice = .{};
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    try shaders.register(7, "tests.outer", "v1");
    try shaders.register(7, "tests.inner", "v1");
    var nested: Nested = .{ .shaders = &shaders, .release = &release };
    _ = try shaders.pipeline(.{ .shader = "tests.outer", .ctx = &nested, .build = Nested.outer }, fake.device(), 1, &release);
    const before = nested.builds;
    _ = try shaders.pipeline(.{ .shader = "tests.outer", .ctx = &nested, .build = Nested.outer }, fake.device(), 1, &release);
    try testing.expectEqual(before, nested.builds);
}

fn cpuOnly(_: ?*anyopaque, _: *const prism.extract.ExtractRegistry) anyerror!void {}

const ScheduleOnlyPlugin = struct {
    pub const id = "tests.schedule_only";
    pub const required_capabilities = &.{"engine.render.prism/1"};
    pub fn build(app: *engine.App) !void {
        const service = app.resources.get(prism.PrismService).?;
        try service.extensions.registerPass(.{ .name = "m.marker", .owner_id = app.currentPluginOwnerId().?, .after = &.{"Shadow"}, .execute = cpuOnly });
        try prism.registerPluginGpuPass(app, .{ .name = "n.after_marker", .after = &.{"m.marker"}, .execute = record('n') });
    }
};

test "a GPU pass runs after a pass that has no GPU callback" {
    log = .{};
    defer log.bytes.deinit(testing.allocator);
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.addPlugin(ScheduleOnlyPlugin);
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var frame = testFrame(&recorder);
    var context: prism.RenderExtensionContext = .{ .point = .before_opaque, .view_id = prism.RenderViewId.invalid, .frame_epoch = 1, .frame = &frame };
    var cursor = service.extensions.gpu.begin();
    _ = try service.extensions.gpu.advance(service.extensions.passes.?, &cursor, null, &context);
    try testing.expectEqualStrings("n", log.bytes.items);
    app.shutdown();
}

test "draw items keep their order rules when many are queued" {
    var collector = prism.draw_phase.DrawCollector.init(testing.allocator);
    defer collector.deinit();
    var rng = std.Random.DefaultPrng.init(11);
    const random = rng.random();
    for ([_]prism.RenderPhase{ .transparent, .opaque_geometry }) |phase| {
        collector.reset();
        for (0..500) |i| try collector.add(.{
            .pipeline = .{ .index = random.intRangeAtMost(u32, 1, 4), .generation = 1 },
            .bind_groups = &.{.{ .index = 0, .group = .{ .index = random.intRangeAtMost(u32, 1, 3), .generation = 1 } }},
            // Few distinct depths on both sides of the camera, so ties and signs matter.
            .position = .{ 0, 0, @floatFromInt(random.intRangeAtMost(i32, -3, 3)) },
            .sort_bias = @floatFromInt(random.intRangeAtMost(i32, -1, 1)),
            .draw = .{ .vertices = .{ .vertex_count = @intCast(i + 1) } },
        });
        collector.sort(phase, .{ 0, 0, 0 }, .{ 0, 0, -1 });
        for (collector.order.items[1..], collector.order.items[0 .. collector.order.items.len - 1]) |next, previous| {
            const a = collector.items.items[previous.index];
            const b = collector.items.items[next.index];
            const order: std.math.Order = switch (phase) {
                .transparent => switch (std.math.order(a.position[2], b.position[2])) {
                    .eq => std.math.order(a.sort_bias, b.sort_bias),
                    else => |depth| depth,
                },
                .opaque_geometry => switch (std.math.order(a.pipeline.index, b.pipeline.index)) {
                    .eq => std.math.order(a.bind_groups[0].group.index, b.bind_groups[0].group.index),
                    else => |pipeline| pipeline,
                },
            };
            try testing.expect(order == .lt or (order == .eq and previous.index < next.index));
        }
    }
}

fn transparentContext(frame: *graphics.frame.FrameInput, service: *prism.PrismService) prism.RenderExtensionContext {
    return .{
        .point = .before_bloom,
        .view_id = .invalid,
        .frame_epoch = 1,
        .frame = frame,
        .scene_color = .{ .index = 1, .generation = 1 },
        .scene_color_format = .rgba16_float,
        .depth = .{ .index = 2, .generation = 1 },
        .depth_format = .depth32_float,
        .failures = &service.extensions.failures,
    };
}

const some_pipeline: gpu.RenderPipelineHandle = .{ .index = 1, .generation = 1 };
const some_buffer: gpu.BufferHandle = .{ .index = 1, .generation = 1 };

/// Queues a good item, then one the recorder would refuse.
fn queueBadItem(_: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
    try draws.collector.add(.{ .pipeline = some_pipeline, .draw = .{ .vertices = .{ .vertex_count = 3 } } });
    try draws.collector.add(.{ .pipeline = some_pipeline, .index_buffer = .{ .buffer = some_buffer, .format = .uint16, .size = 6 }, .draw = .{ .indexed_indirect = .{ .buffer = some_buffer, .offset = 2 } } });
}

fn queueGoodItem(_: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
    try draws.collector.add(.{ .pipeline = some_pipeline, .draw = .{ .vertices = .{ .vertex_count = 6 } } });
}

const FailingPlugin = struct {
    pub const id = "tests.failing";
    pub const required_capabilities = &.{"engine.render.prism/1"};

    fn failPrepare(_: ?*anyopaque, _: *prism.PrepareContext) anyerror!void {
        return error.TooManyViews;
    }
    fn failPass(_: ?*anyopaque, _: *prism.RenderExtensionContext) anyerror!void {
        return error.TooManyViews;
    }
    pub fn build(app: *engine.App) !void {
        try prism.registerPluginDrawProvider(app, .{ .name = "tests.failing.draw", .failure = .skip_pass, .queue = queueBadItem });
        try prism.registerPluginPrepare(app, .{ .name = "tests.failing.prepare", .failure = .skip_pass, .run = failPrepare });
        try prism.registerPluginGpuPass(app, .{ .name = "tests.failing.pass", .failure = .skip_pass, .execute = failPass });
    }
};

test "an optional extension that fails is skipped, keeps the frame and warns once" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.addPlugin(FailingPlugin);
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    try service.extensions.addDrawProvider(.{ .name = "tests.good", .owner_id = 9, .queue = queueGoodItem });
    var fake: FakeDevice = .{};
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var frame = testFrame(&recorder);
    var context = transparentContext(&frame, service);
    const before = app.diagnostics.total_logs;
    for (0..5) |_| {
        app.resources.get(engine.Time).?.advance(0.1, 1.0 / 60.0);
        try service.runPrepare(fake.device(), &recorder);
        // Only the item of the healthy provider is left.
        try service.recordPhase(.transparent, &context);
        try testing.expectEqual(@as(usize, 1), service.phase_stats[@backingInt(prism.RenderPhase.transparent)].items);
        var cursor = service.extensions.gpu.begin();
        _ = try service.extensions.gpu.advance(service.extensions.passes.?, &cursor, null, &context);
        service.deviceFrameResult(true);
    }
    try testing.expectEqual(@as(u64, 3), app.diagnostics.total_logs - before);
    var named = false;
    for (0..app.diagnostics.count()) |i| {
        const record_ = app.diagnostics.get(i).?;
        if (std.mem.indexOf(u8, record_.message, "tests.failing.pass") != null) {
            named = true;
            try testing.expect(std.mem.indexOf(u8, record_.message, "TooManyViews") != null);
        }
    }
    try testing.expect(named);
    // Unloading forgets the reports, so that a reloaded plugin warns again.
    _ = service.extensions.unregisterByOwner(service.extensions.failures.entries.items[0].owner_id);
    try testing.expectEqual(@as(usize, 0), service.extensions.failures.entries.items.len);
    app.shutdown();
}

test "draw items that cannot be recorded are refused when they are queued" {
    var collector = prism.draw_phase.DrawCollector.init(testing.allocator);
    defer collector.deinit();
    const index: prism.draw_phase.IndexBufferRef = .{ .buffer = some_buffer, .format = .uint16, .size = 6 };
    try testing.expectError(error.InvalidDrawItem, collector.add(.{ .pipeline = .none, .draw = .{ .vertices = .{ .vertex_count = 3 } } }));
    try testing.expectError(error.InvalidDrawItem, collector.add(.{ .pipeline = some_pipeline, .draw = .{ .indexed = .{ .index_count = 3 } } }));
    try testing.expectError(error.InvalidDrawItem, collector.add(.{ .pipeline = some_pipeline, .draw = .{ .indirect = .{ .buffer = .none } } }));
    try testing.expectError(error.Unaligned, collector.add(.{ .pipeline = some_pipeline, .draw = .{ .indirect = .{ .buffer = some_buffer, .offset = 6 } } }));
    try testing.expectError(error.OutOfBounds, collector.add(.{ .pipeline = some_pipeline, .index_buffer = index, .draw = .{ .indexed_indirect = .{ .buffer = some_buffer, .offset = std.math.maxInt(u64) - 3 } } }));
    try testing.expectEqual(@as(usize, 0), collector.count());
    try collector.add(.{ .pipeline = some_pipeline, .index_buffer = index, .draw = .{ .indexed_indirect = .{ .buffer = some_buffer, .offset = 20 } } });
    try testing.expectEqual(@as(usize, 1), collector.count());
}

const DeltaSum = struct {
    gpu_seconds: f64 = 0,
    cpu_seconds: f64 = 0,

    fn run(raw: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
        const self: *DeltaSum = @ptrCast(@alignCast(raw.?));
        self.gpu_seconds = context.delta_seconds;
        self.cpu_seconds += context.cpu_delta_seconds;
    }
};

test "the time of frames that never reached the GPU is simulated later" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    var sum: DeltaSum = .{};
    try service.extensions.addPrepareStep(.{ .name = "tests.sum", .owner_id = 9, .ctx = &sum, .run = DeltaSum.run });
    var fake: FakeDevice = .{};
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    const time = app.resources.get(engine.Time).?;
    var on_gpu: f64 = 0;
    // The first frame is lost too, and the frame of tick 4 is lost once and recorded again.
    for ([_]struct { new_tick: bool, submitted: bool }{
        .{ .new_tick = true, .submitted = false },
        .{ .new_tick = true, .submitted = true },
        .{ .new_tick = true, .submitted = false },
        .{ .new_tick = true, .submitted = false },
        .{ .new_tick = false, .submitted = true },
        .{ .new_tick = true, .submitted = true },
    }) |frame| {
        if (frame.new_tick) time.advance(0.1, 1.0 / 60.0);
        try service.runPrepare(fake.device(), &recorder);
        if (frame.submitted) on_gpu += sum.gpu_seconds;
        service.deviceFrameResult(frame.submitted);
    }
    try testing.expectApproxEqAbs(time.elapsed_s, on_gpu, 1e-5);
    try testing.expectApproxEqAbs(time.elapsed_s, sum.cpu_seconds, 1e-5);
    app.shutdown();
}

const ViewCounter = struct {
    released: u32 = 0,
    last: prism.RenderViewId = .invalid,

    fn run(raw: ?*anyopaque, view_id: prism.RenderViewId, _: *DeferredRelease) void {
        const self: *ViewCounter = @ptrCast(@alignCast(raw.?));
        self.released += 1;
        self.last = view_id;
    }
};

test "destroying a view tells its plugins exactly once" {
    var service = prism.PrismService.init(testing.allocator);
    defer service.deinit();
    var counter: ViewCounter = .{};
    try service.extensions.addViewReleaseHandler(.{ .name = "tests.views", .owner_id = 9, .ctx = &counter, .release = ViewCounter.run });
    const view = try service.views.createDefaultView(64, 64);
    try testing.expect(service.destroyView(view));
    try testing.expect(!service.destroyView(view));
    try testing.expectEqual(@as(u32, 1), counter.released);
    try testing.expectEqual(view, counter.last);
    _ = service.extensions.unregisterByOwner(9);
    try testing.expect(service.destroyView(try service.views.createDefaultView(64, 64)));
    try testing.expectEqual(@as(u32, 1), counter.released);
}

test "WESL diagnostic keeps its origin and recovery keeps the last good pipeline" {
    var lib = render_3d.shaders.ShaderLibrary.init(testing.allocator);
    defer lib.deinit();
    try lib.register("game://broken.wesl", "import missing::{gone};\n");
    var diag: ?render_3d.shaders.ShaderCompileDiagnostic = null;
    try testing.expectError(
        error.ShaderImportNotFound,
        render_3d.shaders.composeWithDiagnostics(testing.allocator, "game://broken.wesl", lib.asResolver(), .{}, &diag),
    );
    try testing.expect(diag != null);
    try testing.expectEqualStrings("game://broken.wesl", diag.?.uri);
    try testing.expect(diag.?.line >= 1);
    testing.allocator.free(diag.?.uri);
    testing.allocator.free(diag.?.message);

    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.wesl", .ctx = &builds, .build = Builds.build };
    try shaders.register(4, "tests.wesl", "v1");
    const first = try shaders.pipeline(request, device, 1, &release);
    try shaders.update("tests.wesl", "broken");
    try testing.expectEqual(first, try shaders.pipeline(request, device, 1, &release));
    try testing.expectEqual(error.GpuValidation, shaders.last_error.?);
}

test "device loss during a pending upload and readback recreates views and keeps simulation" {
    var fake: FakeDevice = .{};
    const device = fake.device();
    const uploaded = try device.createBuffer(.{ .size = 16, .usage = .{ .copy_dst = true } });
    const readback = try device.beginReadback(uploaded, 0, 16);
    var pending: [16]u8 = undefined;
    try testing.expect(!try device.pollReadback(readback, &pending));

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const entity = try app.world.spawn();
    try app.initialize();
    try app.tick(1.0 / 60.0);
    const before = app.world.entity_count;

    var service = prism.PrismService.init(testing.allocator);
    defer service.deinit();
    const lost_view = try service.views.createDefaultView(64, 64);

    fake.lose();
    try testing.expect(fake.lost);
    try testing.expectError(error.GpuFailure, device.pollReadback(readback, &pending));
    device.cancelReadback(readback);
    try testing.expect(fake.readback_cancelled);

    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    try shaders.register(2, "tests.recover", "v1");
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.recover", .ctx = &builds, .build = Builds.build };
    _ = try shaders.pipeline(request, device, 1, &release);
    shaders.releaseDevice(&release);
    _ = try shaders.pipeline(request, device, 2, &release);
    try testing.expect(builds.count >= 2);

    try testing.expect(service.destroyView(lost_view));
    const restored = try service.views.createDefaultView(80, 48);
    try testing.expect(service.destroyView(restored));

    try app.tick(1.0 / 60.0);
    try testing.expectEqual(before, app.world.entity_count);
    try testing.expect(app.world.isAlive(entity));
}

test "plan 03 consumer uses two cameras, a resize, a syntax error, unload, and device loss" {
    // Headless host sequence. The drawing sequence is the GPU test of the same plan.
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(prism.module());
    try app.registerModule(graphicsModule());
    try app.initialize();
    const service = app.resources.get(prism.PrismService).?;
    const first = try service.views.createDefaultView(64, 64);
    const second = try service.views.createDefaultView(32, 48);
    try testing.expect(first.index != second.index or first.generation != second.generation);
    try testing.expect(service.views.resizeView(first, 80, 40));

    var fake: FakeDevice = .{};
    const device = fake.device();
    var release = DeferredRelease.init(testing.allocator);
    defer release.deinit();
    release.live = true;
    var recorder = gpu.CommandRecorder.init(testing.allocator);
    defer recorder.deinit();
    var shaders = prism.ShaderRegistry.init(testing.allocator);
    defer shaders.deinit();
    var builds: Builds = .{};
    const request: prism.shader_registry.PipelineRequest = .{ .shader = "tests.consumer", .ctx = &builds, .build = Builds.build };
    try shaders.register(5, "tests.consumer", "v1");
    const live = try shaders.pipeline(request, device, 1, &release);

    var cache = render_3d.shaders.ShaderReloadCache.init(testing.allocator);
    defer cache.deinit();
    try cache.library.register("game://consumer.wesl", "fn consumer() {}\n");
    _ = try cache.add("game://consumer.wesl", .{});
    const rejected = try cache.updateSource("game://consumer.wesl", "import broken::{", null, null);
    try testing.expect(rejected.failed >= 1);
    try testing.expectEqual(live, try shaders.pipeline(request, device, 1, &release));

    try testing.expectEqual(@as(usize, 1), shaders.unregisterByOwner(5, &release));
    try testing.expect(release.pendingCount() > 0);
    release.recordFence(device, &recorder);
    release.frameResult(false);

    fake.lose();
    try testing.expect(fake.lost);
    shaders.releaseDevice(&release);
    try testing.expect(service.destroyView(first));
    try testing.expect(service.destroyView(second));
    const restored = try service.views.createDefaultView(64, 64);
    try testing.expect(service.destroyView(restored));
}
