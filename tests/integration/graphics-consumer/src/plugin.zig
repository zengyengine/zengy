//! This file lives in an ordinary Zig consumer package, not in renderer internals.
const engine = @import("engine");
const prism = @import("prism");
const graphics = @import("graphics");

pub const Probe = struct {
    events: [4]u8 = @splat(0),
    count: usize = 0,
    pub fn add(self: *Probe, value: u8) void {
        self.events[self.count] = value;
        self.count += 1;
    }
};

pub const ExternalRenderPlugin = struct {
    pub const id = "community.standalone_gpu_example";
    pub const required_capabilities = &.{ "engine.render.prism/1", "engine.graphics.device/1" };
    pub fn build(app: *engine.App) !void {
        const state = app.resources.get(Probe) orelse return error.MissingProbe;
        try prism.registerPluginRenderResource(app, .{
            .name = "community.simulation_data",
        });
        try prism.registerPluginGpuPass(app, .{
            .name = "community.compute",
            .point = .before_bloom,
            .outputs = &.{"community.simulation_data"},
            .ctx = state,
            .execute = recordCompute,
        });
        try prism.registerPluginGpuPass(app, .{
            .name = "community.render",
            .point = .before_bloom,
            .after = &.{"community.compute"},
            .inputs = &.{ "community.simulation_data", "hdr_color" },
            .outputs = &.{"hdr_color"},
            .accesses = &.{.{ .resource = .scene_color, .mode = .write }},
            .ctx = state,
            .execute = recordDraw,
        });

        // World-space geometry goes through a draw provider instead of a graph pass: the engine
        // sorts and batches it in its transparent phase.
        try prism.registerPluginDrawProvider(app, .{ .name = "community.draws", .ctx = state, .queue = queueDraws });
        try prism.registerPluginShader(app, "community.shader", "// compiled by a real device");

        // A failed graph validation must not leave a ghost hook behind.
        const rejected: prism.PluginGpuPassDescriptor = .{
            .name = "community.invalid.pass",
            .point = .before_bloom,
            .outputs = &.{"community.unknown_resource"},
            .ctx = state,
            .execute = recordCompute,
        };
        if (prism.registerPluginGpuPass(app, rejected)) |_| {
            return error.ExpectedGraphValidationFailure;
        } else |err| {
            if (err != error.UnknownResource) return err;
        }
    }
};

fn recordCompute(raw: ?*anyopaque, ctx: *prism.RenderExtensionContext) anyerror!void {
    const state: *Probe = @ptrCast(@alignCast(raw.?));
    state.add('c');
    try ctx.frame.recorder.beginComputePass(.{ .label = "external consumer compute" });
    try ctx.frame.recorder.dispatch(1, 1, 1);
    try ctx.frame.recorder.endComputePass();
}

fn recordDraw(raw: ?*anyopaque, ctx: *prism.RenderExtensionContext) anyerror!void {
    const state: *Probe = @ptrCast(@alignCast(raw.?));
    state.add('r');
    const color = [_]graphics.gpu.ColorAttachment{try ctx.hdrColorAttachment()};
    try ctx.frame.recorder.beginRenderPass(.{
        .label = "external consumer HDR render",
        .color_attachments = &color,
    });
    try ctx.frame.recorder.draw(6, 8, 0, 0);
    try ctx.frame.recorder.endRenderPass();
}

fn queueDraws(raw: ?*anyopaque, draws: *prism.DrawQueueContext) anyerror!void {
    const state: *Probe = @ptrCast(@alignCast(raw.?));
    state.add('q');
    try draws.collector.add(.{
        .pipeline = .{ .index = 1, .generation = 1 },
        .draw = .{ .vertices = .{ .vertex_count = 6 } },
    });
}
