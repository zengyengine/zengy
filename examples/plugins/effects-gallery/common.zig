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

/// Views one effect can draw at the same time. Each needs its own uniform buffer: all writes of a frame land
/// before its commands execute, so views sharing one buffer would all see the last camera.
pub const max_views = 8;

/// Most draws one effect splits its instance data into.
pub const max_batches = 8;

/// Seconds since the last multiple of `period`, for shaders and formulas that repeat with it. Reduced in f64 because
/// an f32 clock loses whole frames after some hours.
pub fn wrapped(seconds: f64, period: f64) f32 {
    return @floatCast(@mod(seconds, period));
}

/// Warns once when `total` items exceed the fixed capacity `max`. `reported` is reset when they fit again.
pub fn reportLimit(service: *prism.PrismService, reported: *bool, id: []const u8, total: usize, max: usize) void {
    if (total <= max) {
        reported.* = false;
        return;
    }
    if (reported.*) return;
    reported.* = true;
    const app = service.app orelse return;
    var buffer: [160]u8 = undefined;
    const message = std.fmt.bufPrint(&buffer, "{d} items requested, only the first {d} are drawn", .{ total, max }) catch return;
    app.diagnostics.log(.warn, id, message) catch {};
}

/// Objects of one view. They have their own scope so that they can go away with the view.
pub const View = struct {
    id: ?u64 = null,
    resources: graphics.extension_resources.GpuResourceScope,
    uniform: gpu.BufferHandle = .none,
    /// Instance data of this view, or the shared buffer.
    data: gpu.BufferHandle = .none,
    /// One group per batch, each bound to its slice of `data`.
    groups: [max_batches]gpu.BindGroupHandle = @splat(.none),
};

pub const BillboardOptions = struct {
    /// Bytes of instance data. Each batch gets an equal slice, which must be a multiple of 256 bytes when there is
    /// more than one.
    data_size: u64,
    batches: u32 = 1,
    /// Gives every view its own instance data, for effects that sort it by camera.
    data_per_view: bool = false,
};

/// One effect's device objects: a storage buffer of instance data and a camera uniform per view.
pub const Billboard = struct {
    resources: graphics.extension_resources.GpuResourceScope,
    options: BillboardOptions,
    generation: u64 = 0,
    data: gpu.BufferHandle = .none,
    bind_layout: gpu.BindGroupLayoutHandle = .none,
    pipeline_layout: gpu.PipelineLayoutHandle = .none,
    views: [max_views]View,

    pub fn init(allocator: std.mem.Allocator, options: BillboardOptions) Billboard {
        const Scope = graphics.extension_resources.GpuResourceScope;
        return .{ .resources = Scope.init(allocator), .options = options, .views = @splat(.{ .resources = Scope.init(allocator) }) };
    }

    pub fn deinit(self: *Billboard) void {
        for (&self.views) |*view| view.resources.deinit();
        self.resources.deinit();
    }

    fn createData(self: *const Billboard, scope: *graphics.extension_resources.GpuResourceScope) !gpu.BufferHandle {
        return scope.createBuffer(.{ .label = "gallery data", .size = self.options.data_size, .usage = .{ .storage = true, .copy_dst = true } });
    }

    /// Creates the objects of this device generation. The release handler already dropped those of an older one.
    pub fn ensure(self: *Billboard, device: gpu.GpuDevice, generation: u64) !void {
        if (self.generation == generation) return;
        try self.resources.bind(device);
        // Nothing recorded uses these objects yet, so a failure halfway can destroy them at once.
        errdefer self.resources.release();
        if (!self.options.data_per_view) self.data = try self.createData(&self.resources);
        self.bind_layout = try self.resources.createBindGroupLayout(.{ .label = "gallery bindings", .entries = &.{
            .{ .binding = 0, .visibility = .{ .vertex = true, .fragment = true }, .kind = .{ .buffer = .{ .type = .uniform } } },
            .{ .binding = 1, .visibility = .{ .vertex = true }, .kind = .{ .buffer = .{ .type = .read_only_storage } } },
        } });
        self.pipeline_layout = try self.resources.createPipelineLayout(.{ .label = "gallery layout", .bind_group_layouts = &.{self.bind_layout} });
        self.generation = generation;
    }

    /// Writes this view's camera and returns its objects.
    pub fn viewObjects(self: *Billboard, device: gpu.GpuDevice, view_id: prism.RenderViewId, camera: Camera) !*View {
        const id: u64 = @bitCast(view_id);
        const slot = blk: {
            for (&self.views) |*view| if (view.id == id) break :blk view;
            for (&self.views) |*view| if (view.id == null) break :blk view;
            return error.TooManyViews;
        };
        if (slot.id == null) {
            try slot.resources.bind(device);
            errdefer slot.resources.release();
            slot.uniform = try slot.resources.createBuffer(.{ .label = "gallery camera", .size = @sizeOf(Camera), .usage = .{ .uniform = true, .copy_dst = true } });
            slot.data = if (self.options.data_per_view) try self.createData(&slot.resources) else self.data;
            const size = self.options.data_size / self.options.batches;
            for (slot.groups[0..self.options.batches], 0..) |*group, batch| {
                group.* = try slot.resources.createBindGroup(.{ .label = "gallery view", .layout = self.bind_layout, .entries = &.{
                    .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = slot.uniform } } },
                    .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = slot.data, .offset = batch * size, .size = size } } },
                } });
            }
            slot.id = id;
        }
        try device.writeBuffer(slot.uniform, 0, std.mem.asBytes(&camera));
        return slot;
    }

    /// Frees the slot of a view that no longer exists.
    pub fn releaseView(self: *Billboard, view_id: prism.RenderViewId, queue: *graphics.extension_resources.DeferredRelease) void {
        for (&self.views) |*view| {
            if (view.id != @as(u64, @bitCast(view_id))) continue;
            queue.retireScope(&view.resources);
            view.id = null;
        }
    }

    /// Forgets the handles after destroying them; used by release handlers and unload.
    pub fn release(self: *Billboard) void {
        for (&self.views) |*view| {
            view.resources.releaseWhenIdle();
            view.id = null;
        }
        self.resources.releaseWhenIdle();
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
