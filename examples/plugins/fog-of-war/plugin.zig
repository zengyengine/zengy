//! A Prism plugin example that records a screen-space fog overlay into the real PBR frame.

const engine = @import("engine");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;
const fog_shader = @embedFile("assets/fog_of_war.wgsl");

/// Owns the GPU pipeline used by `FogOfWarPlugin` and releases it on plugin shutdown.
pub const FogOfWarState = struct {
    device: ?gpu.GpuDevice = null,
    shader: ?gpu.ShaderModuleHandle = null,
    pipeline_layout: ?gpu.PipelineLayoutHandle = null,
    pipeline: ?gpu.RenderPipelineHandle = null,
    format: ?gpu.TextureFormat = null,
    frames_recorded: u64 = 0,

    /// Releases resources created by the plugin; safe to call more than once.
    pub fn deinit(self: *FogOfWarState) void {
        self.release();
    }

    /// Releases GPU handles while their creating device is still alive.
    pub fn release(self: *FogOfWarState) void {
        if (self.device) |device| {
            if (self.pipeline) |handle| device.destroyRenderPipeline(handle);
            if (self.pipeline_layout) |handle| device.destroyPipelineLayout(handle);
            if (self.shader) |handle| device.destroyShaderModule(handle);
        }
        self.device = null;
        self.pipeline = null;
        self.pipeline_layout = null;
        self.shader = null;
        self.format = null;
    }

    fn forgetLostDeviceResources(self: *FogOfWarState) void {
        // The previous device owns and releases these handles. Calling its vtable after device loss
        // could dereference a destroyed provider context, so only discard the stale handle values.
        self.device = null;
        self.pipeline = null;
        self.pipeline_layout = null;
        self.shader = null;
        self.format = null;
    }

    fn ensurePipeline(self: *FogOfWarState, device: gpu.GpuDevice, format: gpu.TextureFormat) !gpu.RenderPipelineHandle {
        if (self.pipeline) |pipeline| {
            if (self.format == format and self.device.?.ctx == device.ctx) return pipeline;
            if (self.device.?.ctx == device.ctx) {
                self.release();
            } else {
                self.forgetLostDeviceResources();
            }
        }

        const shader = try device.createShaderModule(.{ .label = "fog of war overlay", .wgsl = fog_shader });
        errdefer device.destroyShaderModule(shader);
        const pipeline_layout = try device.createPipelineLayout(.{ .label = "fog of war layout", .bind_group_layouts = &.{} });
        errdefer device.destroyPipelineLayout(pipeline_layout);
        const pipeline = try device.createRenderPipeline(.{
            .label = "fog of war fullscreen overlay",
            .layout = pipeline_layout,
            .shader = shader,
            .color_targets = &.{.{ .format = format, .blend = gpu.BlendState.alpha_blend }},
            .cull_mode = .none,
        });
        errdefer device.destroyRenderPipeline(pipeline);

        self.device = device;
        self.shader = shader;
        self.pipeline_layout = pipeline_layout;
        self.pipeline = pipeline;
        self.format = format;
        return pipeline;
    }
};

/// Static gameplay plugin that adds an owner-scoped fog mask after PBR tonemapping.
pub const FogOfWarPlugin = struct {
    pub const id = "zengy.example.fog_of_war";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };

    /// Registers the real Prism render hook using a `FogOfWarState` resource supplied by the host.
    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(FogOfWarState) orelse return error.MissingFogOfWarState;
        try prism.registerPluginHook(app, .{
            .id = "zengy.example.fog_of_war.overlay",
            .owner_id = 0,
            .point = .after_tonemap,
            .priority = 100,
            .accesses = &.{.{ .resource = .frame_color, .mode = .write }},
            .ctx = state,
            .execute = renderFogOverlay,
        });
        try app.registerPluginCleanup(@ptrCast(state), releasePluginResources);
    }
};

fn renderFogOverlay(context: ?*anyopaque, hook: *prism.RenderExtensionContext) anyerror!void {
    const state: *FogOfWarState = @ptrCast(@alignCast(context.?));
    const device = hook.frame.device;
    const pipeline = try state.ensurePipeline(device, hook.frame.target.color_format);
    const attachments = [_]gpu.ColorAttachment{hook.frame.colorAttachment()};
    const recorder = hook.frame.recorder;
    try recorder.beginRenderPass(.{ .label = "fog of war overlay", .color_attachments = &attachments });
    try recorder.setRenderPipeline(pipeline);
    try recorder.setViewport(0, 0, @floatFromInt(hook.frame.target.width), @floatFromInt(hook.frame.target.height));
    try recorder.setScissor(0, 0, hook.frame.target.width, hook.frame.target.height);
    try recorder.draw(3, 1, 0, 0);
    try recorder.endRenderPass();
    state.frames_recorded += 1;
}

fn releasePluginResources(context: *anyopaque, _: u64) void {
    const state: *FogOfWarState = @ptrCast(@alignCast(context));
    state.release();
}
