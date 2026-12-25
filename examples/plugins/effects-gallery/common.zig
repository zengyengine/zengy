//! Shared GPU plumbing of the gallery effects. Everything here uses public SDK modules only.
const std = @import("std");
const graphics = @import("graphics");
const prism = @import("prism");

const gpu = graphics.gpu;

/// Camera uniform of the effect shaders (`Camera` in WGSL).
pub const Camera = extern struct {
    view_proj: [16]f32,
    /// xyz camera position, w elapsed seconds.
    position_time: [4]f32,
    right: [4]f32,
    up: [4]f32,

    pub fn from(view: prism.ViewData, elapsed: f32) Camera {
        const m = view.view_matrix;
        return .{
            .view_proj = view.view_proj,
            .position_time = .{ view.camera_position[0], view.camera_position[1], view.camera_position[2], elapsed },
            // Rows of the column-major view matrix are the camera axes in world space.
            .right = .{ m[0], m[4], m[8], 0 },
            .up = .{ m[1], m[5], m[9], 0 },
        };
    }
};

/// Views one effect can draw per frame. Each needs its own uniform buffer: all writes of a frame land
/// before its commands execute, so views sharing one buffer would all see the last camera.
pub const max_views = 8;

const View = struct {
    id: ?u64 = null,
    uniform: gpu.BufferHandle = .none,
    group: gpu.BindGroupHandle = .none,
};

/// One effect's device objects: a storage buffer of instance data and a camera uniform per view.
pub const Billboard = struct {
    resources: graphics.extension_resources.GpuResourceScope,
    generation: u64 = 0,
    data_size: u64,
    data: gpu.BufferHandle = .none,
    bind_layout: gpu.BindGroupLayoutHandle = .none,
    pipeline_layout: gpu.PipelineLayoutHandle = .none,
    views: [max_views]View = @splat(.{}),

    pub fn init(allocator: std.mem.Allocator, data_size: u64) Billboard {
        return .{ .resources = graphics.extension_resources.GpuResourceScope.init(allocator), .data_size = data_size };
    }

    pub fn deinit(self: *Billboard) void {
        self.resources.deinit();
    }

    /// Creates the objects of this device generation. Handles of an older generation are already gone.
    pub fn ensure(self: *Billboard, device: gpu.GpuDevice, generation: u64) !void {
        if (self.generation == generation) return;
        self.resources.abandonLostDevice();
        self.views = @splat(.{});
        try self.resources.bind(device);
        self.data = try self.resources.createBuffer(.{ .label = "gallery data", .size = self.data_size, .usage = .{ .storage = true, .copy_dst = true } });
        self.bind_layout = try self.resources.createBindGroupLayout(.{ .label = "gallery bindings", .entries = &.{
            .{ .binding = 0, .visibility = .{ .vertex = true, .fragment = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            .{ .binding = 1, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .read_only_storage } } },
        } });
        self.pipeline_layout = try self.resources.createPipelineLayout(.{ .label = "gallery layout", .bind_group_layouts = &.{self.bind_layout} });
        self.generation = generation;
    }

    /// Writes this view's camera and returns its bind group.
    pub fn viewGroup(self: *Billboard, device: gpu.GpuDevice, view_id: prism.RenderViewId, camera: Camera) !gpu.BindGroupHandle {
        const id: u64 = @bitCast(view_id);
        const slot = blk: {
            for (&self.views) |*view| {
                if (view.id == id) break :blk view;
            }
            for (&self.views) |*view| {
                if (view.id != null) continue;
                view.uniform = try self.resources.createBuffer(.{ .label = "gallery camera", .size = @sizeOf(Camera), .usage = .{ .uniform = true, .copy_dst = true } });
                view.group = try self.resources.createBindGroup(.{ .label = "gallery view", .layout = self.bind_layout, .entries = &.{
                    .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = view.uniform } } },
                    .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = self.data } } },
                } });
                view.id = id;
                break :blk view;
            }
            return error.TooManyViews;
        };
        try device.writeBuffer(slot.uniform, 0, std.mem.asBytes(&camera));
        return slot.group;
    }

    /// Forgets the handles after destroying them; used by release handlers and unload.
    pub fn release(self: *Billboard) void {
        self.resources.releaseWhenIdle();
        self.views = @splat(.{});
        self.generation = 0;
    }
};

const PipelineArgs = struct {
    layout: gpu.PipelineLayoutHandle,
    color: gpu.TextureFormat,
    depth: gpu.TextureFormat,
    blend: gpu.BlendState,
    topology: gpu.PrimitiveTopology,

    fn build(raw: ?*anyopaque, device: gpu.GpuDevice, module: gpu.ShaderModuleHandle) anyerror!prism.shader_registry.Pipeline {
        const self: *const PipelineArgs = @ptrCast(@alignCast(raw.?));
        return .{
            .render = try device.createRenderPipeline(.{
                .label = "gallery effect",
                .layout = self.layout,
                .shader = module,
                .topology = self.topology,
                .color_targets = &.{.{ .format = self.color, .blend = self.blend }},
                // Transparent phase: test against the scene, never write depth.
                .depth_stencil = .{ .format = self.depth, .depth_write = false, .depth_compare = .less_equal },
            }),
        };
    }
};

/// Returns the transparent-phase pipeline of the registered shader `name` for the current targets.
pub fn transparentPipeline(
    service: *prism.PrismService,
    name: []const u8,
    billboard: *const Billboard,
    draws: *const prism.DrawQueueContext,
    blend: gpu.BlendState,
    topology: gpu.PrimitiveTopology,
) !gpu.RenderPipelineHandle {
    var args = PipelineArgs{ .layout = billboard.pipeline_layout, .color = draws.color_format, .depth = draws.depth_format, .blend = blend, .topology = topology };
    const variant = (@as(u64, @backingInt(draws.color_format)) << 8) | @backingInt(draws.depth_format);
    const built = try service.pipeline(.{ .shader = name, .variant = variant, .ctx = &args, .build = PipelineArgs.build }, draws.frame);
    return built.render;
}
