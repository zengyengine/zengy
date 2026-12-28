//! Opt-in visual GPU contract proof: compute simulated energy sparks rendered
//! with instancing into the live HDR scene. No PBR internals or particle API.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;
const DeferredRelease = graphics.extension_resources.DeferredRelease;
const GpuResourceScope = graphics.extension_resources.GpuResourceScope;

pub const particle_count: u32 = 2048;
/// Cameras that can show the effect at the same time.
pub const max_views = 8;

/// `Particle` in WGSL.
const Particle = extern struct { position: [2]f32, velocity: [2]f32, age: f32, seed: f32, extra: [2]f32 };
/// `Parameters` in WGSL.
const Parameters = extern struct { elapsed: f32, delta: f32, count: u32, padding: u32 = 0 };
/// `View` in WGSL.
const ViewUniform = extern struct { view_proj: [16]f32, right: [4]f32, up: [4]f32, center_scale: [4]f32 };

/// Every particle starts at the end of its life, so the first step that reaches the GPU spawns it.
const unborn: [particle_count]Particle = @splat(.{ .position = .{ 0, 0 }, .velocity = .{ 0, 0 }, .age = 1, .seed = 0, .extra = .{ 0, 0 } });

/// Common period of the sines in `simulate.wgsl` (1.6, 1.1 and 5.0 radians per second).
const animation_period = 20.0 * std.math.pi;

const View = struct {
    id: ?u64 = null,
    resources: GpuResourceScope,
    uniform: gpu.BufferHandle = .none,
    group: gpu.BindGroupHandle = .none,
};

/// Persisted by the App; all GPU handles are private to the demo plugin.
pub const EnergyVfxState = struct {
    /// World position of the effect.
    center: [3]f32 = .{ 0, 0, 0 },
    /// World size of one simulation unit. The sparks span about one unit.
    scale: f32 = 3,
    /// Borrowed only while the plugin is registered.
    service: ?*prism.PrismService = null,
    /// Owns the handles below that do not belong to a view.
    resources: GpuResourceScope,
    /// Renderer device generation the handles belong to; 0 when there are none.
    generation: u64 = 0,
    particles: gpu.BufferHandle = .none,
    params: gpu.BufferHandle = .none,
    simulation_bind: gpu.BindGroupHandle = .none,
    simulation_layout: gpu.PipelineLayoutHandle = .none,
    drawing_bind_layout: gpu.BindGroupLayoutHandle = .none,
    drawing_layout: gpu.PipelineLayoutHandle = .none,
    views: [max_views]View,

    /// `allocator` tracks the GPU handles.
    pub fn init(allocator: std.mem.Allocator) EnergyVfxState {
        return .{ .resources = GpuResourceScope.init(allocator), .views = @splat(.{ .resources = GpuResourceScope.init(allocator) }) };
    }

    /// Frees the handle lists. Handles still tracked are destroyed after the device goes idle.
    pub fn deinit(self: *EnergyVfxState) void {
        for (&self.views) |*view| view.resources.deinit();
        self.resources.deinit();
    }

    fn release(self: *EnergyVfxState) void {
        for (&self.views) |*view| {
            view.resources.releaseWhenIdle();
            view.id = null;
        }
        self.resources.releaseWhenIdle();
        self.generation = 0;
    }

    fn ensure(self: *EnergyVfxState, device: gpu.GpuDevice, generation: u64) !void {
        if (self.generation == generation) return;
        try self.resources.bind(device);
        // Nothing recorded uses these objects yet, so a failure halfway can destroy them at once.
        errdefer self.resources.release();
        self.particles = try self.resources.createBuffer(.{
            .label = "vfx particle state",
            .size = @sizeOf(@TypeOf(unborn)),
            .usage = .{ .storage = true, .copy_dst = true },
        });
        try device.writeBuffer(self.particles, 0, std.mem.asBytes(&unborn));
        self.params = try self.resources.createBuffer(.{
            .label = "vfx step parameters",
            .size = @sizeOf(Parameters),
            .usage = .{ .uniform = true, .copy_dst = true },
        });
        const simulation_bind_layout = try self.resources.createBindGroupLayout(.{
            .label = "vfx compute bindings",
            .entries = &.{
                .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } },
                .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            },
        });
        self.drawing_bind_layout = try self.resources.createBindGroupLayout(.{
            .label = "vfx render bindings",
            .entries = &.{
                .{ .binding = 0, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .read_only_storage } } },
                .{ .binding = 1, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            },
        });
        self.simulation_bind = try self.resources.createBindGroup(.{
            .label = "vfx compute group",
            .layout = simulation_bind_layout,
            .entries = &.{
                .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.particles } } },
                .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = self.params } } },
            },
        });
        self.simulation_layout = try self.resources.createPipelineLayout(.{ .label = "vfx compute layout", .bind_group_layouts = &.{simulation_bind_layout} });
        self.drawing_layout = try self.resources.createPipelineLayout(.{ .label = "vfx render layout", .bind_group_layouts = &.{self.drawing_bind_layout} });
        self.generation = generation;
    }

    /// Objects of the view being drawn. Views cannot share a uniform buffer: all writes of a frame land before
    /// its commands execute.
    fn viewObjects(self: *EnergyVfxState, context: *prism.RenderExtensionContext) !*View {
        const id: u64 = @bitCast(context.view_id);
        const slot = blk: {
            for (&self.views) |*view| if (view.id == id) break :blk view;
            for (&self.views) |*view| if (view.id == null) break :blk view;
            return error.TooManyViews;
        };
        if (slot.id != null) return slot;
        try slot.resources.bind(context.frame.device);
        errdefer slot.resources.release();
        slot.uniform = try slot.resources.createBuffer(.{ .label = "vfx view", .size = @sizeOf(ViewUniform), .usage = .{ .uniform = true, .copy_dst = true } });
        slot.group = try slot.resources.createBindGroup(.{ .label = "vfx render group", .layout = self.drawing_bind_layout, .entries = &.{
            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.particles } } },
            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = slot.uniform } } },
        } });
        slot.id = id;
        return slot;
    }
};

pub const EnergyVfxPlugin = struct {
    pub const id = "zengy.example.energy_vfx";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    const simulate_shader = id ++ ".simulate.wgsl";
    const render_shader = id ++ ".render.wgsl";

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(EnergyVfxState) orelse return error.MissingEnergyVfxState;
        state.service = app.resources.get(prism.PrismService) orelse return error.PrismNotRegistered;
        try prism.registerPluginShader(app, simulate_shader, @embedFile("simulate.wgsl"));
        try prism.registerPluginShader(app, render_shader, @embedFile("render.wgsl"));
        // The simulation belongs to the tick, not to a view, and is recorded before any view.
        try prism.registerPluginPrepare(app, .{ .name = id ++ ".simulate", .failure = .skip_pass, .ctx = state, .run = simulate });
        try prism.registerPluginGpuPass(app, .{
            .name = id ++ ".draw",
            .point = .before_bloom,
            .inputs = &.{"hdr_color"},
            .outputs = &.{"hdr_color"},
            .accesses = &.{ .{ .resource = .scene_color, .mode = .write }, .{ .resource = .depth, .mode = .read } },
            .failure = .skip_pass,
            .ctx = state,
            .execute = render,
        });
        try prism.registerPluginDeviceRelease(app, .{ .name = id, .ctx = state, .release = releaseDevice });
        try prism.registerPluginViewRelease(app, .{ .name = id, .ctx = state, .release = releaseView });
        try app.registerPluginCleanup(@ptrCast(state), cleanup);
    }
};

const PipelineArgs = struct {
    state: *const EnergyVfxState,
    color: gpu.TextureFormat = .rgba16_float,
    depth: gpu.TextureFormat = .depth32_float,

    fn buildSimulation(raw: ?*anyopaque, device: gpu.GpuDevice, module: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *const PipelineArgs = @ptrCast(@alignCast(raw.?));
        return .{ .compute = try device.createComputePipeline(.{ .label = "vfx compute", .layout = self.state.simulation_layout, .shader = module, .entry = "cs_main" }) };
    }

    fn buildDrawing(raw: ?*anyopaque, device: gpu.GpuDevice, module: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *const PipelineArgs = @ptrCast(@alignCast(raw.?));
        return .{
            .render = try device.createRenderPipeline(.{
                .label = "vfx glowing particles",
                .layout = self.state.drawing_layout,
                .shader = module,
                .color_targets = &.{.{ .format = self.color, .blend = gpu.BlendState.additive }},
                // Hidden by the scene, but never hiding it.
                .depth_stencil = .{ .format = self.depth, .depth_write = false, .depth_compare = .less_equal },
                .cull_mode = .none,
            }),
        };
    }
};

/// Records one step. `delta_seconds` includes skipped ticks and lost frames, so the state on the GPU keeps up
/// with the clock without any bookkeeping here.
fn simulate(raw: ?*anyopaque, context: *prism.PrepareContext) anyerror!void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    const device = context.device;
    if (!device.capabilities().supportsCompute()) return error.ComputeNotSupported;
    try state.ensure(device, context.device_generation);
    var args: PipelineArgs = .{ .state = state };
    const pipeline = try state.service.?.shaders.pipeline(
        .{ .shader = EnergyVfxPlugin.simulate_shader, .ctx = &args, .build = PipelineArgs.buildSimulation },
        device,
        context.device_generation,
        context.release,
    );
    const parameters: Parameters = .{
        .elapsed = @floatCast(@mod(context.elapsed_seconds, animation_period)),
        .delta = context.delta_seconds,
        .count = particle_count,
    };
    try device.writeBuffer(state.params, 0, std.mem.asBytes(&parameters));
    const rec = context.recorder;
    try rec.beginComputePass(.{ .label = "vfx simulation" });
    try rec.setComputePipeline(pipeline.compute);
    try rec.setBindGroup(0, state.simulation_bind, &.{});
    try rec.dispatch((particle_count + 63) / 64, 1, 1);
    try rec.endComputePass();
}

fn render(raw: ?*anyopaque, context: *prism.RenderExtensionContext) anyerror!void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    if (state.generation != context.device_generation) return; // The simulation could not start.
    const color = context.scene_color_format orelse return error.MissingExtensionResource;
    const depth = context.depth_format orelse return error.MissingExtensionResource;
    const objects = try state.viewObjects(context);
    const m = context.view.view_matrix;
    const uniform: ViewUniform = .{
        .view_proj = context.view.view_proj,
        // Rows of the column-major view matrix are the camera axes in world space.
        .right = .{ m[0], m[4], m[8], 0 },
        .up = .{ m[1], m[5], m[9], 0 },
        .center_scale = .{ state.center[0], state.center[1], state.center[2], state.scale },
    };
    try context.frame.device.writeBuffer(objects.uniform, 0, std.mem.asBytes(&uniform));
    var args: PipelineArgs = .{ .state = state, .color = color, .depth = depth };
    const pipeline = try state.service.?.pipeline(.{
        .shader = EnergyVfxPlugin.render_shader,
        .variant = (@as(u64, @backingInt(color)) << 8) | @backingInt(depth),
        .ctx = &args,
        .build = PipelineArgs.buildDrawing,
    }, context);

    const rec = context.frame.recorder;
    const colors = [_]gpu.ColorAttachment{try context.hdrColorAttachment()};
    try rec.beginRenderPass(.{ .label = "vfx additive HDR sparks", .color_attachments = &colors, .depth = try context.readOnlyDepthAttachment() });
    try rec.setRenderPipeline(pipeline.render);
    try rec.setBindGroup(0, objects.group, &.{});
    try rec.draw(6, particle_count, 0, 0);
    try rec.endRenderPass();
}

fn releaseView(raw: ?*anyopaque, view_id: prism.RenderViewId, queue: *DeferredRelease) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    for (&state.views) |*view| {
        if (view.id != @as(u64, @bitCast(view_id))) continue;
        queue.retireScope(&view.resources);
        view.id = null;
    }
}

fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    state.release();
}

fn cleanup(raw: *anyopaque, _: u64) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw));
    state.release();
    state.service = null;
}
