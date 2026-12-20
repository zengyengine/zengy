//! Backend-neutral ownership helper for GPU resources created by an external
//! render plugin. This is a *local* scope, not a global allocator or a GPU fence.
//! All operations are performed on the render thread.
//!
//! The owner must release resources while the creating device is alive, and
//! after the last in-flight GPU work that references them has completed.
//! \`releaseWhenIdle\` provides a blocking teardown path; \`abandonLostDevice\`
//! invalidates handles without calling a dead provider after device loss.
const std = @import("std");
const gpu = @import("gpu.zig");

pub const GpuResource = union(enum) {
    buffer: gpu.BufferHandle,
    texture: gpu.TextureHandle,
    texture_view: gpu.TextureViewHandle,
    sampler: gpu.SamplerHandle,
    shader_module: gpu.ShaderModuleHandle,
    bind_group_layout: gpu.BindGroupLayoutHandle,
    bind_group: gpu.BindGroupHandle,
    pipeline_layout: gpu.PipelineLayoutHandle,
    render_pipeline: gpu.RenderPipelineHandle,
    compute_pipeline: gpu.ComputePipelineHandle,
};

/// Owns plugin-created handles and releases them in reverse creation order.
/// Not thread-safe. A scope must not mix handles from two devices.
pub const GpuResourceScope = struct {
    allocator: std.mem.Allocator,
    device: ?gpu.GpuDevice = null,
    entries: std.ArrayList(GpuResource) = .empty,

    pub fn init(allocator: std.mem.Allocator) GpuResourceScope {
        return .{ .allocator = allocator };
    }

    /// Attach a device, refusing to silently mix handles from different devices.
    pub fn bind(self: *GpuResourceScope, device: gpu.GpuDevice) !void {
        if (self.device) |old| {
            if (old.ctx != device.ctx or old.vtable != device.vtable)
                return error.DifferentGpuDevice;
            return;
        }
        self.device = device;
    }

    pub fn count(self: *const GpuResourceScope) usize {
        return self.entries.items.len;
    }

    fn requireDevice(self: *const GpuResourceScope) !gpu.GpuDevice {
        return self.device orelse error.GpuDeviceNotBound;
    }

    /// Track a handle created by this scope's device. The caller retains no
    /// destruction rights after successful tracking.
    pub fn track(self: *GpuResourceScope, resource: GpuResource) !void {
        _ = try self.requireDevice();
        try self.entries.append(self.allocator, resource);
    }

    pub fn createBuffer(self: *GpuResourceScope, desc: gpu.BufferDesc) !gpu.BufferHandle {
        const device = try self.requireDevice();
        const handle = try device.createBuffer(desc);
        errdefer device.destroyBuffer(handle);
        try self.track(.{ .buffer = handle });
        return handle;
    }

    pub fn createTexture(self: *GpuResourceScope, desc: gpu.TextureDesc) !gpu.TextureHandle {
        const device = try self.requireDevice();
        const handle = try device.createTexture(desc);
        errdefer device.destroyTexture(handle);
        try self.track(.{ .texture = handle });
        return handle;
    }

    pub fn createTextureView(self: *GpuResourceScope, desc: gpu.TextureViewDesc) !gpu.TextureViewHandle {
        const device = try self.requireDevice();
        const handle = try device.createTextureView(desc);
        errdefer device.destroyTextureView(handle);
        try self.track(.{ .texture_view = handle });
        return handle;
    }

    pub fn createSampler(self: *GpuResourceScope, desc: gpu.SamplerDesc) !gpu.SamplerHandle {
        const device = try self.requireDevice();
        const handle = try device.createSampler(desc);
        errdefer device.destroySampler(handle);
        try self.track(.{ .sampler = handle });
        return handle;
    }

    pub fn createShaderModule(self: *GpuResourceScope, desc: gpu.ShaderModuleDesc) !gpu.ShaderModuleHandle {
        const device = try self.requireDevice();
        const handle = try device.createShaderModule(desc);
        errdefer device.destroyShaderModule(handle);
        try self.track(.{ .shader_module = handle });
        return handle;
    }

    pub fn createBindGroupLayout(self: *GpuResourceScope, desc: gpu.BindGroupLayoutDesc) !gpu.BindGroupLayoutHandle {
        const device = try self.requireDevice();
        const handle = try device.createBindGroupLayout(desc);
        errdefer device.destroyBindGroupLayout(handle);
        try self.track(.{ .bind_group_layout = handle });
        return handle;
    }

    pub fn createBindGroup(self: *GpuResourceScope, desc: gpu.BindGroupDesc) !gpu.BindGroupHandle {
        const device = try self.requireDevice();
        const handle = try device.createBindGroup(desc);
        errdefer device.destroyBindGroup(handle);
        try self.track(.{ .bind_group = handle });
        return handle;
    }

    pub fn createPipelineLayout(self: *GpuResourceScope, desc: gpu.PipelineLayoutDesc) !gpu.PipelineLayoutHandle {
        const device = try self.requireDevice();
        const handle = try device.createPipelineLayout(desc);
        errdefer device.destroyPipelineLayout(handle);
        try self.track(.{ .pipeline_layout = handle });
        return handle;
    }

    pub fn createRenderPipeline(self: *GpuResourceScope, desc: gpu.RenderPipelineDesc) !gpu.RenderPipelineHandle {
        const device = try self.requireDevice();
        const handle = try device.createRenderPipeline(desc);
        errdefer device.destroyRenderPipeline(handle);
        try self.track(.{ .render_pipeline = handle });
        return handle;
    }

    pub fn createComputePipeline(self: *GpuResourceScope, desc: gpu.ComputePipelineDesc) !gpu.ComputePipelineHandle {
        const device = try self.requireDevice();
        const handle = try device.createComputePipeline(desc);
        errdefer device.destroyComputePipeline(handle);
        try self.track(.{ .compute_pipeline = handle });
        return handle;
    }

    /// Destroy after the last user of these handles has completed GPU work.
    /// This intentionally does *not* poll or synchronously stall the GPU.
    pub fn release(self: *GpuResourceScope) void {
        if (self.device) |device| {
            var remaining = self.entries.items.len;
            while (remaining > 0) {
                remaining -= 1;
                switch (self.entries.items[remaining]) {
                    .buffer => |handle| device.destroyBuffer(handle),
                    .texture => |handle| device.destroyTexture(handle),
                    .texture_view => |handle| device.destroyTextureView(handle),
                    .sampler => |handle| device.destroySampler(handle),
                    .shader_module => |handle| device.destroyShaderModule(handle),
                    .bind_group_layout => |handle| device.destroyBindGroupLayout(handle),
                    .bind_group => |handle| device.destroyBindGroup(handle),
                    .pipeline_layout => |handle| device.destroyPipelineLayout(handle),
                    .render_pipeline => |handle| device.destroyRenderPipeline(handle),
                    .compute_pipeline => |handle| device.destroyComputePipeline(handle),
                }
            }
        }
        self.entries.clearRetainingCapacity();
        self.device = null;
    }

    /// Explicit blocking cleanup suitable for shutdown, not steady-state frames.
    pub fn releaseWhenIdle(self: *GpuResourceScope) void {
        if (self.device) |device| device.poll(true);
        self.release();
    }

    /// Provider context is already invalid: release only CPU-side bookkeeping.
    /// The former provider is responsible for destroying abandoned resources.
    pub fn abandonLostDevice(self: *GpuResourceScope) void {
        self.entries.clearRetainingCapacity();
        self.device = null;
    }

    /// Shutdown teardown waits for previously submitted GPU work to finish.
    /// Call abandonLostDevice() first if the provider has already been lost.
    pub fn deinit(self: *GpuResourceScope) void {
        self.releaseWhenIdle();
        self.entries.deinit(self.allocator);
    }
};

test "resource scopes require explicit GPU attachment and allow empty teardown" {
    var scope = GpuResourceScope.init(std.testing.allocator);
    defer scope.deinit();
    try std.testing.expectEqual(@as(usize, 0), scope.count());
    try std.testing.expectError(error.GpuDeviceNotBound, scope.createBuffer(.{
        .size = 64,
        .usage = .{ .storage = true },
    }));
    try std.testing.expectError(error.GpuDeviceNotBound, scope.track(.{ .buffer = .none }));
    scope.abandonLostDevice();
    scope.releaseWhenIdle();
    try std.testing.expectEqual(@as(usize, 0), scope.count());
}
