//! Four independent example effects built only on the public extension contracts:
//!
//! - `TrailPlugin`: a ribbon trail, per-tick CPU points expanded in the vertex shader.
//! - `EmitterPlugin`: CPU particle emitters placed by an ECS component, sorted per view, drawn with indirect arguments.
//! - `BeamPlugin`: instanced energy beams, sorted per beam and merged back into instanced draws.
//! - `ShockwavePlugin`: a screen-space distortion pass that copies and resamples the HDR scene.
//!
//! These are extensibility proofs, not a particle library. Add any subset; they do not know each other.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");
/// GPU plumbing shared by the effects.
pub const common = @import("common.zig");

const gpu = graphics.gpu;
const Billboard = common.Billboard;

// ---------------------------------------------------------------------------------------------- trail

const trail_points = 64;
const TrailPoint = extern struct { position_width: [4]f32, color: [4]f32 };

/// State of the ribbon trail. Insert with `init` before adding `TrailPlugin`.
pub const Trail = struct {
    billboard: Billboard,
    service: ?*prism.PrismService = null,
    center: [3]f32 = .{ 0, 0.2, 0 },
    elapsed: f32 = 0,
    ready_generation: u64 = 0,

    pub fn init(allocator: std.mem.Allocator) Trail {
        return .{ .billboard = Billboard.init(allocator, .{ .data_size = trail_points * @sizeOf(TrailPoint) }) };
    }

    pub fn deinit(self: *Trail) void {
        self.billboard.deinit();
    }

    /// Position of the trail head at `time`.
    fn path(self: *const Trail, time: f32) [3]f32 {
        return .{
            self.center[0] + 1.5 * @cos(time * 2.0),
            self.center[1] + 0.45 * @sin(time * 3.0),
            self.center[2] + 0.7 * @sin(time * 2.0),
        };
    }

    fn prepare(raw: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
        const self: *Trail = @ptrCast(@alignCast(raw.?));
        try self.billboard.ensure(context.device, context.device_generation);
        // Every wave of the path repeats after one turn.
        self.elapsed = common.wrapped(context.elapsed_seconds, std.math.tau);
        var points: [trail_points]TrailPoint = undefined;
        for (&points, 0..) |*point, i| {
            const age = @as(f32, @floatFromInt(i)) / (trail_points - 1);
            const p = self.path(self.elapsed - age * 1.4);
            const fade = 1.0 - age;
            point.* = .{
                .position_width = .{ p[0], p[1], p[2], 0.11 * fade + 0.01 },
                .color = .{ 0.2 * fade, 2.6 * fade, 3.2 * fade, fade },
            };
        }
        try context.device.writeBuffer(self.billboard.data, 0, std.mem.asBytes(&points));
        self.ready_generation = context.device_generation;
    }

    fn queue(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
        const self: *Trail = @ptrCast(@alignCast(raw.?));
        const frame = draws.frame;
        if (self.ready_generation != frame.device_generation) return;
        const view = try self.billboard.viewObjects(frame.frame.device, frame.view_id, common.Camera.from(frame.view, self.elapsed));
        try draws.collector.add(.{
            .pipeline = try common.transparentPipeline(self.service.?, TrailPlugin.shader, &self.billboard, draws, gpu.BlendState.additive, .triangle_strip),
            .bind_groups = &.{.{ .index = 0, .group = view.groups[0] }},
            .draw = .{ .vertices = .{ .vertex_count = trail_points * 2 } },
            .position = self.center,
        });
    }

    fn releaseView(raw: ?*anyopaque, view_id: prism.RenderViewId, released: *graphics.extension_resources.DeferredRelease) void {
        const self: *Trail = @ptrCast(@alignCast(raw.?));
        self.billboard.releaseView(view_id, released);
    }

    fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
        const self: *Trail = @ptrCast(@alignCast(raw.?));
        self.billboard.release();
        self.ready_generation = 0;
    }
};

pub const TrailPlugin = struct {
    pub const id = "zengy.example.gallery.trail";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    const shader = id ++ ".wgsl";

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(Trail) orelse return error.MissingTrailState;
        state.service = app.resources.get(prism.PrismService) orelse return error.PrismNotRegistered;
        try prism.registerPluginShader(app, shader, @embedFile("trail.wgsl"));
        try prism.registerPluginPrepare(app, .{ .name = id, .ctx = state, .run = Trail.prepare });
        try prism.registerPluginDrawProvider(app, .{ .name = id, .ctx = state, .queue = Trail.queue, .failure = .skip_pass });
        try prism.registerPluginDeviceRelease(app, .{ .name = id, .ctx = state, .release = Trail.releaseDevice });
        try prism.registerPluginViewRelease(app, .{ .name = id, .ctx = state, .release = Trail.releaseView });
        try app.registerPluginCleanup(@ptrCast(state), cleanup);
    }

    fn cleanup(raw: *anyopaque, _: u64) void {
        Trail.releaseDevice(raw, undefined);
    }
};

// ---------------------------------------------------------------------------------------------- emitters

/// ECS component that places a CPU particle emitter in the world.
pub const Emitter = struct {
    origin: [3]f32 = .{ 0, 0, 0 },
    color: [3]f32 = .{ 3.0, 1.1, 0.2 },
};

const particles_per_emitter = 160;
const max_emitters = common.max_batches;
const Particle = extern struct { position_size: [4]f32, color: [4]f32 };
const DrawArgs = extern struct { vertex_count: u32, instance_count: u32, first_vertex: u32, first_instance: u32 };

/// State of the emitters. Insert with `init` before adding `EmitterPlugin`.
pub const Emitters = struct {
    billboard: Billboard,
    service: ?*prism.PrismService = null,
    arguments: ?gpu.BufferHandle = null,
    particles: [max_emitters * particles_per_emitter]Particle = undefined,
    live: u32 = 0,
    /// Origins of the drawn emitters. Emitter `i` owns particles `i * particles_per_emitter` onwards.
    origins: [max_emitters][3]f32 = undefined,
    /// Seconds within one particle life cycle.
    elapsed: f32 = 0,
    limit_reported: bool = false,
    ready_generation: u64 = 0,

    const lane = EmitterPlugin.id ++ ".lane";
    /// Lives per second.
    const rate = 0.6;

    pub fn init(allocator: std.mem.Allocator) Emitters {
        return .{ .billboard = Billboard.init(allocator, .{
            .data_size = max_emitters * particles_per_emitter * @sizeOf(Particle),
            .batches = max_emitters,
            .data_per_view = true,
        }) };
    }

    pub fn deinit(self: *Emitters) void {
        self.billboard.deinit();
    }

    fn hash(seed: u32) f32 {
        var x = seed *% 747796405 +% 2891336453;
        x = ((x >> @intCast((x >> 28) + 4)) ^ x) *% 277803737;
        return @as(f32, @floatFromInt((x >> 22) ^ x)) / @as(f32, @floatFromInt(std.math.maxInt(u32)));
    }

    /// Fountain particles as a pure function of time, so the simulation is deterministic and frame-rate free.
    fn simulate(self: *Emitters, lanes: ?*const prism.extract.ExtractRegistry) void {
        self.live = 0;
        const registry = lanes orelse return;
        const published = (registry.lane(lane) orelse return).rows(Emitter) orelse return;
        common.reportLimit(self.service.?, &self.limit_reported, EmitterPlugin.id, published.len, max_emitters);
        for (published[0..@min(published.len, max_emitters)], 0..) |row, e| {
            self.origins[e] = row.value.origin;
            for (0..particles_per_emitter) |i| {
                const seed: u32 = @intCast(e * particles_per_emitter + i);
                const age = @mod(self.elapsed * rate + hash(seed), 1.0);
                const angle = hash(seed +% 1013) * std.math.tau;
                const spread = 0.15 + hash(seed +% 2027) * 0.55;
                const fade = 1.0 - age;
                self.particles[self.live] = .{
                    .position_size = .{
                        row.value.origin[0] + @cos(angle) * spread * age,
                        row.value.origin[1] + 1.8 * age - 1.5 * age * age,
                        row.value.origin[2] + @sin(angle) * spread * age,
                        0.025 + 0.03 * fade,
                    },
                    .color = .{ row.value.color[0], row.value.color[1] * fade, row.value.color[2], fade },
                };
                self.live += 1;
            }
        }
    }

    fn prepare(raw: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
        const self: *Emitters = @ptrCast(@alignCast(raw.?));
        if (self.billboard.generation != context.device_generation) self.arguments = null;
        try self.billboard.ensure(context.device, context.device_generation);
        if (self.arguments == null) {
            self.arguments = try self.billboard.resources.createBuffer(.{ .label = "emitter indirect", .size = max_emitters * @sizeOf(DrawArgs), .usage = .{ .indirect = true, .copy_dst = true } });
        }
        self.elapsed = common.wrapped(context.elapsed_seconds, 1.0 / @as(f64, rate));
        self.simulate(context.lanes);
        const arguments: [max_emitters]DrawArgs = @splat(.{ .vertex_count = 6, .instance_count = particles_per_emitter, .first_vertex = 0, .first_instance = 0 });
        try context.device.writeBuffer(self.arguments.?, 0, std.mem.asBytes(&arguments));
        self.ready_generation = context.device_generation;
    }

    const FarFirst = struct {
        camera: [3]f32,
        forward: [3]f32,

        fn depth(self: FarFirst, particle: Particle) f32 {
            var sum: f32 = 0;
            for (0..3) |axis| sum += (particle.position_size[axis] - self.camera[axis]) * self.forward[axis];
            return sum;
        }

        fn lessThan(self: FarFirst, a: Particle, b: Particle) bool {
            return self.depth(a) > self.depth(b);
        }
    };

    /// One draw per emitter, so that emitters sort against each other and against other plugins. Alpha blending needs
    /// far particles first, which depends on the camera, so every view uploads its own order.
    fn queue(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
        const self: *Emitters = @ptrCast(@alignCast(raw.?));
        const frame = draws.frame;
        if (self.ready_generation != frame.device_generation or self.live == 0) return;
        const view = try self.billboard.viewObjects(frame.frame.device, frame.view_id, common.Camera.from(frame.view, self.elapsed));
        const pipeline = try common.transparentPipeline(self.service.?, EmitterPlugin.shader, &self.billboard, draws, gpu.BlendState.alpha_blend, .triangle_list);
        const order: FarFirst = .{ .camera = frame.view.camera_position, .forward = frame.view.camera_forward };
        for (0..self.live / particles_per_emitter) |e| {
            const particles = self.particles[e * particles_per_emitter ..][0..particles_per_emitter];
            std.mem.sortUnstable(Particle, particles, order, FarFirst.lessThan);
            try draws.collector.add(.{
                .pipeline = pipeline,
                .bind_groups = &.{.{ .index = 0, .group = view.groups[e] }},
                .draw = .{ .indirect = .{ .buffer = self.arguments.?, .offset = e * @sizeOf(DrawArgs) } },
                .position = self.origins[e],
            });
        }
        try frame.frame.device.writeBuffer(view.data, 0, std.mem.sliceAsBytes(self.particles[0..self.live]));
    }

    fn releaseView(raw: ?*anyopaque, view_id: prism.RenderViewId, released: *graphics.extension_resources.DeferredRelease) void {
        const self: *Emitters = @ptrCast(@alignCast(raw.?));
        self.billboard.releaseView(view_id, released);
    }

    fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
        const self: *Emitters = @ptrCast(@alignCast(raw.?));
        self.billboard.release();
        self.arguments = null;
        self.ready_generation = 0;
    }
};

fn copyEmitter(source: *const Emitter) Emitter {
    return source.*;
}

pub const EmitterPlugin = struct {
    pub const id = "zengy.example.gallery.emitters";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    const shader = id ++ ".wgsl";

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(Emitters) orelse return error.MissingEmitterState;
        state.service = app.resources.get(prism.PrismService) orelse return error.PrismNotRegistered;
        const Extract = prism.extract.ComponentExtractor(Emitter, Emitter, copyEmitter, .{});
        try prism.extract_schedule.registerExtractor(app, Extract.descriptor(Emitters.lane, 0), &.{});
        try prism.registerPluginShader(app, shader, @embedFile("emitter.wgsl"));
        try prism.registerPluginPrepare(app, .{ .name = id, .ctx = state, .run = Emitters.prepare });
        try prism.registerPluginDrawProvider(app, .{ .name = id, .ctx = state, .queue = Emitters.queue, .failure = .skip_pass });
        try prism.registerPluginDeviceRelease(app, .{ .name = id, .ctx = state, .release = Emitters.releaseDevice });
        try prism.registerPluginViewRelease(app, .{ .name = id, .ctx = state, .release = Emitters.releaseView });
        try app.registerPluginCleanup(@ptrCast(state), cleanup);
    }

    fn cleanup(raw: *anyopaque, _: u64) void {
        Emitters.releaseDevice(raw, undefined);
    }
};

// ---------------------------------------------------------------------------------------------- beams

const BeamInstance = extern struct { from_width: [4]f32, to: [4]f32, color: [4]f32 };

/// One energy beam in world space.
pub const Beam = struct { from: [3]f32, to: [3]f32, color: [3]f32 = .{ 2.8, 0.3, 2.2 }, width: f32 = 0.09 };

const max_beams = 16;

/// State of the beams. Insert with `init` before adding `BeamPlugin`; a change of `beams` shows from the next tick.
pub const Beams = struct {
    billboard: Billboard,
    service: ?*prism.PrismService = null,
    beams: []const Beam = &default_beams,
    count: u32 = 0,
    /// Sorting anchors of the uploaded beams. Drawing must not read `beams`, which may have changed since.
    middles: [max_beams][3]f32 = undefined,
    limit_reported: bool = false,
    elapsed: f32 = 0,
    ready_generation: u64 = 0,

    const default_beams = [_]Beam{
        .{ .from = .{ -1.8, -0.9, 0.2 }, .to = .{ 1.8, -0.55, -0.4 } },
        .{ .from = .{ -1.7, -1.25, 0.4 }, .to = .{ 1.7, -1.05, 0.1 }, .color = .{ 0.4, 2.8, 0.5 } },
    };

    pub fn init(allocator: std.mem.Allocator) Beams {
        return .{ .billboard = Billboard.init(allocator, .{ .data_size = max_beams * @sizeOf(BeamInstance) }) };
    }

    pub fn deinit(self: *Beams) void {
        self.billboard.deinit();
    }

    fn prepare(raw: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
        const self: *Beams = @ptrCast(@alignCast(raw.?));
        try self.billboard.ensure(context.device, context.device_generation);
        // The flicker of the shader repeats after one turn.
        self.elapsed = common.wrapped(context.elapsed_seconds, std.math.tau);
        common.reportLimit(self.service.?, &self.limit_reported, BeamPlugin.id, self.beams.len, max_beams);
        var instances: [max_beams]BeamInstance = undefined;
        self.count = @intCast(@min(self.beams.len, max_beams));
        for (self.beams[0..self.count], instances[0..self.count], self.middles[0..self.count]) |beam, *instance, *middle| {
            for (middle, beam.from, beam.to) |*m, a, b| m.* = (a + b) * 0.5;
            instance.* = .{
                .from_width = .{ beam.from[0], beam.from[1], beam.from[2], beam.width },
                .to = .{ beam.to[0], beam.to[1], beam.to[2], 0 },
                .color = .{ beam.color[0], beam.color[1], beam.color[2], 1 },
            };
        }
        if (self.count > 0) try context.device.writeBuffer(self.billboard.data, 0, std.mem.sliceAsBytes(instances[0..self.count]));
        self.ready_generation = context.device_generation;
    }

    fn queue(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
        const self: *Beams = @ptrCast(@alignCast(raw.?));
        const frame = draws.frame;
        if (self.ready_generation != frame.device_generation or self.count == 0) return;
        const view = try self.billboard.viewObjects(frame.frame.device, frame.view_id, common.Camera.from(frame.view, self.elapsed));
        const pipeline = try common.transparentPipeline(self.service.?, BeamPlugin.shader, &self.billboard, draws, gpu.BlendState.additive, .triangle_list);
        for (self.middles[0..self.count], 0..) |middle, i| {
            try draws.collector.add(.{
                .pipeline = pipeline,
                .bind_groups = &.{.{ .index = 0, .group = view.groups[0] }},
                .draw = .{ .vertices = .{ .vertex_count = 6, .first_instance = @intCast(i) } },
                .position = middle,
            });
        }
    }

    fn releaseView(raw: ?*anyopaque, view_id: prism.RenderViewId, released: *graphics.extension_resources.DeferredRelease) void {
        const self: *Beams = @ptrCast(@alignCast(raw.?));
        self.billboard.releaseView(view_id, released);
    }

    fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
        const self: *Beams = @ptrCast(@alignCast(raw.?));
        self.billboard.release();
        self.ready_generation = 0;
    }
};

pub const BeamPlugin = struct {
    pub const id = "zengy.example.gallery.beams";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    const shader = id ++ ".wgsl";

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(Beams) orelse return error.MissingBeamState;
        state.service = app.resources.get(prism.PrismService) orelse return error.PrismNotRegistered;
        try prism.registerPluginShader(app, shader, @embedFile("beam.wgsl"));
        try prism.registerPluginPrepare(app, .{ .name = id, .ctx = state, .run = Beams.prepare });
        try prism.registerPluginDrawProvider(app, .{ .name = id, .ctx = state, .queue = Beams.queue, .failure = .skip_pass });
        try prism.registerPluginDeviceRelease(app, .{ .name = id, .ctx = state, .release = Beams.releaseDevice });
        try prism.registerPluginViewRelease(app, .{ .name = id, .ctx = state, .release = Beams.releaseView });
        try app.registerPluginCleanup(@ptrCast(state), cleanup);
    }

    fn cleanup(raw: *anyopaque, _: u64) void {
        Beams.releaseDevice(raw, undefined);
    }
};

// ---------------------------------------------------------------------------------------------- shockwave

const Wave = extern struct {
    /// xy centre in UV, z ring radius, w aspect ratio.
    shape: [4]f32,
};

const ShockView = struct {
    id: ?u64 = null,
    width: u32 = 0,
    height: u32 = 0,
    copy: gpu.TextureHandle = .none,
    resources: graphics.extension_resources.GpuResourceScope,
    uniform: gpu.BufferHandle = .none,
    group: gpu.BindGroupHandle = .none,
};

/// State of the shockwave. Insert with `init` before adding `ShockwavePlugin`.
pub const Shockwave = struct {
    service: ?*prism.PrismService = null,
    center: [3]f32 = .{ 0, 0, 0 },
    /// Ring radius in screen heights; advances with the clock unless `fixed_radius` is set.
    fixed_radius: ?f32 = null,
    app: ?*engine.App = null,
    generation: u64 = 0,
    shared: graphics.extension_resources.GpuResourceScope,
    bind_layout: gpu.BindGroupLayoutHandle = .none,
    pipeline_layout: gpu.PipelineLayoutHandle = .none,
    sampler: gpu.SamplerHandle = .none,
    views: [common.max_views]ShockView,

    pub fn init(allocator: std.mem.Allocator) Shockwave {
        const empty: ShockView = .{ .resources = graphics.extension_resources.GpuResourceScope.init(allocator) };
        return .{ .shared = graphics.extension_resources.GpuResourceScope.init(allocator), .views = @splat(empty) };
    }

    pub fn deinit(self: *Shockwave) void {
        for (&self.views) |*view| view.resources.deinit();
        self.shared.deinit();
    }

    fn release(self: *Shockwave) void {
        for (&self.views) |*view| {
            view.resources.releaseWhenIdle();
            view.id = null;
        }
        self.shared.releaseWhenIdle();
        self.generation = 0;
    }

    fn ensureShared(self: *Shockwave, device: gpu.GpuDevice, generation: u64) !void {
        if (self.generation == generation) return;
        self.release();
        try self.shared.bind(device);
        self.bind_layout = try self.shared.createBindGroupLayout(.{ .label = "shockwave bindings", .entries = &.{
            .{ .binding = 0, .visibility = .{ .fragment = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            .{ .binding = 1, .visibility = .{ .fragment = true }, .kind = .{ .texture = .{ .sample_type = .float } } },
            .{ .binding = 2, .visibility = .{ .fragment = true }, .kind = .{ .sampler = .{ .type = .filtering } } },
        } });
        self.pipeline_layout = try self.shared.createPipelineLayout(.{ .label = "shockwave layout", .bind_group_layouts = &.{self.bind_layout} });
        self.sampler = try self.shared.createSampler(.{ .label = "shockwave sampler", .mag_filter = .linear, .min_filter = .linear });
        self.generation = generation;
    }

    /// Per-view scene copy, recreated when the view is resized. Old objects go to the release queue.
    fn viewResources(self: *Shockwave, context: *prism.RenderExtensionContext) !*ShockView {
        const id: u64 = @bitCast(context.view_id);
        const slot = blk: {
            for (&self.views) |*view| if (view.id == id) break :blk view;
            for (&self.views) |*view| if (view.id == null) break :blk view;
            return error.TooManyViews;
        };
        if (slot.id == id and slot.width == context.view.width and slot.height == context.view.height) return slot;
        context.release.?.retireScope(&slot.resources);
        slot.id = null;
        try slot.resources.bind(context.frame.device);
        slot.copy = try slot.resources.createTexture(.{ .label = "shockwave scene copy", .width = context.view.width, .height = context.view.height, .format = context.scene_color_format.?, .usage = .{ .texture_binding = true, .copy_dst = true } });
        const view = try slot.resources.createTextureView(.{ .texture = slot.copy });
        slot.uniform = try slot.resources.createBuffer(.{ .label = "shockwave parameters", .size = @sizeOf(Wave), .usage = .{ .uniform = true, .copy_dst = true } });
        slot.group = try slot.resources.createBindGroup(.{ .label = "shockwave view", .layout = self.bind_layout, .entries = &.{
            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = slot.uniform } } },
            .{ .binding = 1, .resource = .{ .texture_view = view } },
            .{ .binding = 2, .resource = .{ .sampler = self.sampler } },
        } });
        slot.id = id;
        slot.width = context.view.width;
        slot.height = context.view.height;
        return slot;
    }

    const Args = struct {
        layout: gpu.PipelineLayoutHandle,
        format: gpu.TextureFormat,

        fn build(raw: ?*anyopaque, device: gpu.GpuDevice, module: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
            const self: *const Args = @ptrCast(@alignCast(raw.?));
            return .{ .render = try device.createRenderPipeline(.{ .label = "shockwave", .layout = self.layout, .shader = module, .color_targets = &.{.{ .format = self.format }} }) };
        }
    };

    fn record(raw: ?*anyopaque, context: *prism.RenderExtensionContext) anyerror!void {
        const self: *Shockwave = @ptrCast(@alignCast(raw.?));
        const device = context.frame.device;
        const format = context.scene_color_format orelse return error.MissingExtensionResource;
        const scene = context.scene_color_texture orelse return error.MissingExtensionResource;
        // Project the world-space centre; skip waves behind the camera.
        const m = context.view.view_proj;
        const c = self.center;
        const clip_w = m[3] * c[0] + m[7] * c[1] + m[11] * c[2] + m[15];
        if (clip_w <= 0) return;
        const x = (m[0] * c[0] + m[4] * c[1] + m[8] * c[2] + m[12]) / clip_w;
        const y = (m[1] * c[0] + m[5] * c[1] + m[9] * c[2] + m[13]) / clip_w;

        try self.ensureShared(device, context.device_generation);
        const view = try self.viewResources(context);
        const elapsed: f64 = if (self.app.?.resources.get(engine.Time)) |time| time.elapsed_s else 0;
        const radius: f32 = self.fixed_radius orelse @floatCast(@mod(elapsed * 0.35, 0.8));
        const wave = Wave{ .shape = .{ x * 0.5 + 0.5, 0.5 - y * 0.5, radius, @as(f32, @floatFromInt(view.width)) / @as(f32, @floatFromInt(view.height)) } };
        try device.writeBuffer(view.uniform, 0, std.mem.asBytes(&wave));
        var args = Args{ .layout = self.pipeline_layout, .format = format };
        const pipeline = try self.service.?.pipeline(.{ .shader = ShockwavePlugin.shader, .variant = @backingInt(format), .ctx = &args, .build = Args.build }, context);

        const recorder = context.frame.recorder;
        try recorder.copyTextureToTexture(.{ .texture = scene }, .{ .texture = view.copy }, .{ .width = view.width, .height = view.height });
        const colors = [_]gpu.ColorAttachment{try context.hdrColorAttachment()};
        try recorder.beginRenderPass(.{ .label = "shockwave distortion", .color_attachments = &colors });
        try recorder.setRenderPipeline(pipeline.render);
        try recorder.setBindGroup(0, view.group, &.{});
        try recorder.draw(3, 1, 0, 0);
        try recorder.endRenderPass();
    }

    fn releaseView(raw: ?*anyopaque, view_id: prism.RenderViewId, released: *graphics.extension_resources.DeferredRelease) void {
        const self: *Shockwave = @ptrCast(@alignCast(raw.?));
        for (&self.views) |*view| {
            if (view.id != @as(u64, @bitCast(view_id))) continue;
            released.retireScope(&view.resources);
            view.id = null;
        }
    }

    fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
        const self: *Shockwave = @ptrCast(@alignCast(raw.?));
        self.release();
    }
};

pub const ShockwavePlugin = struct {
    pub const id = "zengy.example.gallery.shockwave";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    const shader = id ++ ".wgsl";

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(Shockwave) orelse return error.MissingShockwaveState;
        state.app = app;
        state.service = app.resources.get(prism.PrismService) orelse return error.PrismNotRegistered;
        try prism.registerPluginShader(app, shader, @embedFile("shockwave.wgsl"));
        try prism.registerPluginGpuPass(app, .{
            .name = id,
            .point = .before_bloom,
            .inputs = &.{"hdr_color"},
            .outputs = &.{"hdr_color"},
            .accesses = &.{.{ .resource = .scene_color, .mode = .read_write }},
            .failure = .skip_pass,
            .ctx = state,
            .execute = Shockwave.record,
        });
        try prism.registerPluginDeviceRelease(app, .{ .name = id, .ctx = state, .release = Shockwave.releaseDevice });
        try prism.registerPluginViewRelease(app, .{ .name = id, .ctx = state, .release = Shockwave.releaseView });
        try app.registerPluginCleanup(@ptrCast(state), cleanup);
    }

    fn cleanup(raw: *anyopaque, _: u64) void {
        Shockwave.releaseDevice(raw, undefined);
    }
};
