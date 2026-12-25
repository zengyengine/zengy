//! Opt-in visual GPU contract proof: compute simulated energy sparks rendered
//! with instancing into the live HDR scene. No PBR internals or particle API.
const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;
const simulate_source = @embedFile("simulate.wgsl");
const render_source = @embedFile("render.wgsl");

pub const particle_count: u32 = 2048;
const particle_stride: u64 = 32;
const Parameters = extern struct {
    elapsed: f32,
    delta: f32,
    frame: u32,
    count: u32,
};

/// Persisted by the App; all GPU handles are private to the demo plugin.
pub const EnergyVfxState = struct {
    /// Borrowed only while the App and the plugin registration are alive.
    app: ?*engine.App = null,
    /// Owns every GPU handle below.
    resources: graphics.extension_resources.GpuResourceScope,
    /// Renderer device generation the handles belong to.
    generation: u64 = 0,
    format: ?gpu.TextureFormat = null,
    particles: ?gpu.BufferHandle = null,
    params: ?gpu.BufferHandle = null,
    simulation_bind: ?gpu.BindGroupHandle = null,
    drawing_bind: ?gpu.BindGroupHandle = null,
    simulation_pipeline: ?gpu.ComputePipelineHandle = null,
    drawing_pipeline: ?gpu.RenderPipelineHandle = null,
    elapsed: f32 = 0,
    frame_number: u32 = 0,
    last_simulated_epoch: u64 = 0,
    /// Simulation advances once per App.tick, not once per camera/view render.
    last_simulated_tick: ?u64 = null,

    /// `allocator` tracks the GPU handles.
    pub fn init(allocator: std.mem.Allocator) EnergyVfxState {
        return .{ .resources = graphics.extension_resources.GpuResourceScope.init(allocator) };
    }

    /// Frees the handle list. Handles still tracked are destroyed after the device goes idle.
    pub fn deinit(self: *EnergyVfxState) void {
        self.resources.deinit();
    }

    /// Hands every handle to the renderer's submission-safe release queue.
    fn retire(self: *EnergyVfxState, queue: *graphics.extension_resources.DeferredRelease) void {
        queue.retireScope(&self.resources);
        self.forget();
    }

    fn forget(self: *EnergyVfxState) void {
        self.format = null;
        self.particles = null;
        self.params = null;
        self.simulation_bind = null;
        self.drawing_bind = null;
        self.simulation_pipeline = null;
        self.drawing_pipeline = null;
        self.last_simulated_epoch = 0;
        self.last_simulated_tick = null;
        self.frame_number = 0;
    }

    fn prepare(self: *EnergyVfxState, hook: *prism.RenderExtensionContext, format: gpu.TextureFormat) !void {
        const release = hook.release orelse return error.MissingExtensionResource;
        const device = hook.frame.device;
        if (self.generation == hook.device_generation and self.format == format and self.drawing_pipeline != null) return;
        // A new format retires the old objects; they outlive frames already recorded with them.
        self.retire(release);
        if (!device.capabilities().supportsCompute()) return error.ComputeNotSupported;

        try self.resources.bind(device);
        self.generation = hook.device_generation;
        self.format = format;
        errdefer self.retire(release);
        self.particles = try self.resources.createBuffer(.{
            .label = "vfx particle state",
            .size = @as(u64, particle_count) * particle_stride,
            .usage = .{ .storage = true, .copy_dst = true },
        });
        self.params = try self.resources.createBuffer(.{
            .label = "vfx frame parameters",
            .size = @sizeOf(Parameters),
            .usage = .{ .uniform = true, .copy_dst = true },
        });
        const simulation_shader = try self.resources.createShaderModule(.{
            .label = "vfx compute shader",
            .wgsl = simulate_source,
        });
        const drawing_shader = try self.resources.createShaderModule(.{
            .label = "vfx billboard shader",
            .wgsl = render_source,
        });

        const simulation_bind_layout = try self.resources.createBindGroupLayout(.{
            .label = "vfx compute bindings",
            .entries = &.{
                .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } },
                .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            },
        });
        const drawing_bind_layout = try self.resources.createBindGroupLayout(.{
            .label = "vfx render bindings",
            .entries = &.{
                .{ .binding = 0, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .read_only_storage } } },
                .{ .binding = 1, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            },
        });
        const entries = [_]gpu.BindGroupEntry{
            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.particles.? } } },
            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = self.params.? } } },
        };
        self.simulation_bind = try self.resources.createBindGroup(.{
            .label = "vfx compute group",
            .layout = simulation_bind_layout,
            .entries = &entries,
        });
        self.drawing_bind = try self.resources.createBindGroup(.{
            .label = "vfx render group",
            .layout = drawing_bind_layout,
            .entries = &entries,
        });
        const simulation_pipeline_layout = try self.resources.createPipelineLayout(.{
            .label = "vfx compute layout",
            .bind_group_layouts = &.{simulation_bind_layout},
        });
        const drawing_pipeline_layout = try self.resources.createPipelineLayout(.{
            .label = "vfx render layout",
            .bind_group_layouts = &.{drawing_bind_layout},
        });
        self.simulation_pipeline = try self.resources.createComputePipeline(.{
            .label = "vfx compute",
            .layout = simulation_pipeline_layout,
            .shader = simulation_shader,
            .entry = "cs_main",
        });
        self.drawing_pipeline = try self.resources.createRenderPipeline(.{
            .label = "vfx glowing particles",
            .layout = drawing_pipeline_layout,
            .shader = drawing_shader,
            .color_targets = &.{.{ .format = format, .blend = gpu.BlendState.additive }},
            .cull_mode = .none,
        });
    }
};

pub const EnergyVfxPlugin = struct {
    pub const id = "zengy.example.energy_vfx";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };

    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(EnergyVfxState) orelse return error.MissingEnergyVfxState;
        state.app = app;
        // Logical graph dependency matches the GPU storage buffer written by
        // the compute pass and read by the instanced draw.
        try prism.registerPluginRenderResource(app, .{
            .name = "zengy.example.energy_vfx.particle_state",
        });
        try prism.registerPluginGpuPass(app, .{
            .name = "zengy.example.energy_vfx.simulate",
            .point = .before_bloom,
            .failure = .skip_pass,
            .outputs = &.{"zengy.example.energy_vfx.particle_state"},
            .ctx = state,
            .execute = simulate,
        });
        try prism.registerPluginGpuPass(app, .{
            .name = "zengy.example.energy_vfx.draw",
            .point = .before_bloom,
            .after = &.{"zengy.example.energy_vfx.simulate"},
            .inputs = &.{ "zengy.example.energy_vfx.particle_state", "hdr_color" },
            .outputs = &.{"hdr_color"},
            .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
            .ctx = state,
            .execute = render,
        });
        try prism.registerPluginDeviceRelease(app, .{
            .name = "zengy.example.energy_vfx.device",
            .ctx = state,
            .release = releaseDevice,
        });
        try app.registerPluginCleanup(@ptrCast(state), releaseOwnedResources);
    }
};

fn simulate(raw: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    const app = state.app orelse return error.MissingEnergyVfxApp;
    // Time is installed by App.initialize after plugin build. The renderer
    // never owns the simulation clock; the ECS runtime does.
    const time = app.resources.get(engine.Time);
    const tick: u64 = if (time) |t| t.frame_count else hook.frame_epoch;
    const device = hook.frame.device;
    const format = hook.scene_color_format orelse return error.MissingExtensionResource;
    if (state.generation == hook.device_generation and state.format == format and state.last_simulated_tick != null and
        state.last_simulated_tick.? == tick and state.drawing_pipeline != null)
    {
        // Another camera of the same game frame still gets its own HDR draw.
        state.last_simulated_epoch = hook.frame_epoch;
        return;
    }
    if (!device.capabilities().supportsCompute()) return error.ComputeNotSupported;
    try state.prepare(hook, format);
    const delta: f32 = if (time) |t|
        @min(@max(t.delta_s, 0), 0.05)
    else
        1.0 / 60.0;
    const parameters = Parameters{
        .elapsed = state.elapsed,
        .delta = delta,
        .frame = state.frame_number,
        .count = particle_count,
    };
    try device.writeBuffer(state.params.?, 0, std.mem.asBytes(&parameters));
    const rec = hook.frame.recorder;
    try rec.beginComputePass(.{ .label = "vfx simulation" });
    try rec.setComputePipeline(state.simulation_pipeline.?);
    try rec.setBindGroup(0, state.simulation_bind.?, &.{});
    try rec.dispatch((particle_count + 63) / 64, 1, 1);
    try rec.endComputePass();
    state.last_simulated_tick = tick;
    state.last_simulated_epoch = hook.frame_epoch;
    state.frame_number +%= 1;
    state.elapsed += delta;
}

fn render(raw: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    if (state.drawing_pipeline == null or state.last_simulated_epoch != hook.frame_epoch) return;
    const rec = hook.frame.recorder;
    const colors = [_]gpu.ColorAttachment{try hook.hdrColorAttachment()};
    try rec.beginRenderPass(.{ .label = "vfx additive HDR sparks", .color_attachments = &colors });
    try rec.setRenderPipeline(state.drawing_pipeline.?);
    try rec.setBindGroup(0, state.drawing_bind.?, &.{});
    try rec.draw(6, particle_count, 0, 0);
    try rec.endRenderPass();
}

/// The device is idle and about to go away.
fn releaseDevice(raw: ?*anyopaque, _: gpu.GpuDevice) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw.?));
    state.resources.release();
    state.forget();
}

fn releaseOwnedResources(raw: *anyopaque, _: u64) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw));
    const app = state.app orelse return;
    // The queue destroys at once when no renderer is attached, otherwise after the GPU is done.
    if (app.resources.get(prism.PrismService)) |service| {
        state.retire(&service.release);
    } else {
        state.resources.releaseWhenIdle();
        state.forget();
    }
    state.app = null;
}
