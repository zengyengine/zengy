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
    device: ?gpu.GpuDevice = null,
    format: ?gpu.TextureFormat = null,
    particles: ?gpu.BufferHandle = null,
    params: ?gpu.BufferHandle = null,
    simulation_shader: ?gpu.ShaderModuleHandle = null,
    drawing_shader: ?gpu.ShaderModuleHandle = null,
    simulation_bind_layout: ?gpu.BindGroupLayoutHandle = null,
    drawing_bind_layout: ?gpu.BindGroupLayoutHandle = null,
    simulation_bind: ?gpu.BindGroupHandle = null,
    drawing_bind: ?gpu.BindGroupHandle = null,
    simulation_pipeline_layout: ?gpu.PipelineLayoutHandle = null,
    drawing_pipeline_layout: ?gpu.PipelineLayoutHandle = null,
    simulation_pipeline: ?gpu.ComputePipelineHandle = null,
    drawing_pipeline: ?gpu.RenderPipelineHandle = null,
    elapsed: f32 = 0,
    frame_number: u32 = 0,
    last_simulated_epoch: u64 = 0,
    /// Simulation advances once per App.tick, not once per camera/view render.
    last_simulated_tick: ?u64 = null,

    pub fn deinit(self: *EnergyVfxState) void {
        self.release();
    }

    /// Call while the creating GpuDevice is alive and all submitted work has retired.
    pub fn release(self: *EnergyVfxState) void {
        if (self.device) |device| {
            if (self.drawing_pipeline) |handle| device.destroyRenderPipeline(handle);
            if (self.simulation_pipeline) |handle| device.destroyComputePipeline(handle);
            if (self.drawing_pipeline_layout) |handle| device.destroyPipelineLayout(handle);
            if (self.simulation_pipeline_layout) |handle| device.destroyPipelineLayout(handle);
            if (self.drawing_bind) |handle| device.destroyBindGroup(handle);
            if (self.simulation_bind) |handle| device.destroyBindGroup(handle);
            if (self.drawing_bind_layout) |handle| device.destroyBindGroupLayout(handle);
            if (self.simulation_bind_layout) |handle| device.destroyBindGroupLayout(handle);
            if (self.drawing_shader) |handle| device.destroyShaderModule(handle);
            if (self.simulation_shader) |handle| device.destroyShaderModule(handle);
            if (self.params) |handle| device.destroyBuffer(handle);
            if (self.particles) |handle| device.destroyBuffer(handle);
        }
        self.forget();
    }

    fn forget(self: *EnergyVfxState) void {
        self.device = null;
        self.format = null;
        self.particles = null;
        self.params = null;
        self.simulation_shader = null;
        self.drawing_shader = null;
        self.simulation_bind_layout = null;
        self.drawing_bind_layout = null;
        self.simulation_bind = null;
        self.drawing_bind = null;
        self.simulation_pipeline_layout = null;
        self.drawing_pipeline_layout = null;
        self.simulation_pipeline = null;
        self.drawing_pipeline = null;
        self.last_simulated_epoch = 0;
        self.last_simulated_tick = null;
        self.frame_number = 0;
    }

    fn prepare(self: *EnergyVfxState, device: gpu.GpuDevice, format: gpu.TextureFormat) !void {
        if (self.device) |prior| {
            const same_device = prior.ctx == device.ctx and prior.vtable == device.vtable;
            if (same_device and self.format == format and self.drawing_pipeline != null) return;
            // The old provider may already have been destroyed; never call its
            // vtable after a device switch. Device-lost resources are owned by
            // the provider and will be reclaimed with the old device.
            if (same_device) {
                // Changing target formats requires rebuilding pipelines. Do not
                // release resources still referenced by prior submitted frames.
                prior.poll(true);
                self.release();
            } else {
                self.forget();
            }
        }
        if (!device.capabilities().supportsCompute()) return error.ComputeNotSupported;

        self.device = device;
        self.format = format;
        errdefer self.release();
        self.particles = try device.createBuffer(.{
            .label = "vfx particle state",
            .size = @as(u64, particle_count) * particle_stride,
            .usage = .{ .storage = true, .copy_dst = true },
        });
        self.params = try device.createBuffer(.{
            .label = "vfx frame parameters",
            .size = @sizeOf(Parameters),
            .usage = .{ .uniform = true, .copy_dst = true },
        });
        self.simulation_shader = try device.createShaderModule(.{
            .label = "vfx compute shader",
            .wgsl = simulate_source,
        });
        self.drawing_shader = try device.createShaderModule(.{
            .label = "vfx billboard shader",
            .wgsl = render_source,
        });

        self.simulation_bind_layout = try device.createBindGroupLayout(.{
            .label = "vfx compute bindings",
            .entries = &.{
                .{ .binding = 0, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .storage } } },
                .{ .binding = 1, .visibility = .{ .compute = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            },
        });
        self.drawing_bind_layout = try device.createBindGroupLayout(.{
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
        self.simulation_bind = try device.createBindGroup(.{
            .label = "vfx compute group",
            .layout = self.simulation_bind_layout.?,
            .entries = &entries,
        });
        self.drawing_bind = try device.createBindGroup(.{
            .label = "vfx render group",
            .layout = self.drawing_bind_layout.?,
            .entries = &entries,
        });
        self.simulation_pipeline_layout = try device.createPipelineLayout(.{
            .label = "vfx compute layout",
            .bind_group_layouts = &.{self.simulation_bind_layout.?},
        });
        self.drawing_pipeline_layout = try device.createPipelineLayout(.{
            .label = "vfx render layout",
            .bind_group_layouts = &.{self.drawing_bind_layout.?},
        });
        self.simulation_pipeline = try device.createComputePipeline(.{
            .label = "vfx compute",
            .layout = self.simulation_pipeline_layout.?,
            .shader = self.simulation_shader.?,
            .entry = "cs_main",
        });
        self.drawing_pipeline = try device.createRenderPipeline(.{
            .label = "vfx glowing particles",
            .layout = self.drawing_pipeline_layout.?,
            .shader = self.drawing_shader.?,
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
            .priority = -10,
            .after = &.{"zengy.example.energy_vfx.simulate"},
            .inputs = &.{ "zengy.example.energy_vfx.particle_state", "hdr_color" },
            .outputs = &.{"hdr_color"},
            .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
            .ctx = state,
            .execute = render,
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
    const same_device = if (state.device) |prior|
        prior.ctx == device.ctx and prior.vtable == device.vtable
    else
        false;
    if (same_device and state.format == format and state.last_simulated_tick != null and
        state.last_simulated_tick.? == tick and state.drawing_pipeline != null)
    {
        // Another camera of the same game frame still gets its own HDR draw.
        state.last_simulated_epoch = hook.frame_epoch;
        return;
    }
    if (!device.capabilities().supportsCompute()) return error.ComputeNotSupported;
    try state.prepare(device, format);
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

fn releaseOwnedResources(raw: *anyopaque, _: u64) void {
    const state: *EnergyVfxState = @ptrCast(@alignCast(raw));
    // Plugin cleanup occurs after the App has stopped scheduling frames. Wait
    // for work already submitted before destroying provider-owned handles.
    // Unload must not occur inside a frame whose commands are unsubmitted.
    if (state.device) |device| device.poll(true);
    state.release();
    state.app = null;
}
