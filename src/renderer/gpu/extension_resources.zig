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
                destroyResource(device, self.entries.items[remaining]);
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

/// Releases one handle on the device that created it.
pub fn destroyResource(device: gpu.GpuDevice, resource: GpuResource) void {
    switch (resource) {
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

/// Serial bookkeeping of deferred GPU release, without any device call.
///
/// Every retired item is tagged with the serial of the *next* submission, so that commands already
/// recorded but not yet submitted keep their resources alive. An item becomes releasable only after
/// the GPU reported completion of that serial. A frame that fails to submit does not advance the
/// serial, so its items wait for the next accepted submission.
pub const SubmissionSerials = struct {
    /// Serial of the last accepted submission.
    submitted: u64 = 0,
    /// Highest submission serial the GPU has finished.
    completed: u64 = 0,

    /// Serial an item retired now must wait for.
    pub fn retireSerial(self: SubmissionSerials) u64 {
        return self.submitted + 1;
    }

    /// Records one accepted submission and returns its serial.
    pub fn noteSubmitted(self: *SubmissionSerials) u64 {
        self.submitted += 1;
        return self.submitted;
    }

    /// Records GPU completion up to `serial`. Older reports are ignored.
    pub fn noteCompleted(self: *SubmissionSerials, serial: u64) void {
        self.completed = @max(self.completed, @min(serial, self.submitted));
    }

    /// True when an item tagged with `serial` can be destroyed.
    pub fn isComplete(self: SubmissionSerials, serial: u64) bool {
        return serial <= self.completed;
    }
};

const FenceSlot = struct {
    staging: ?gpu.BufferHandle = null,
    ticket: ?gpu.ReadbackHandle = null,
    serial: u64 = 0,
    state: enum { idle, recorded, submitted, reading } = .idle,
};

/// Deferred, submission-safe destruction of GPU resources on the render thread.
///
/// The frame owner calls `poll` before recording, `recordFence` once after all commands of the frame
/// were recorded, and `frameResult` after the submission attempt. Completion is detected with a small
/// buffer readback fence, so no frame ever waits for the GPU.
///
/// While `live` is false no frame owner will ever advance the serials, so `retire` waits for the
/// device and destroys immediately. Not thread-safe. All resources belong to one device generation;
/// call `flush` before the device is replaced, or `abandon` when it is already lost.
pub const DeferredRelease = struct {
    allocator: std.mem.Allocator,
    serials: SubmissionSerials = .{},
    /// Set by the frame owner while it records frames with this queue.
    live: bool = false,
    pending: std.ArrayList(Pending) = .empty,
    fence_source: ?gpu.BufferHandle = null,
    fences: [4]FenceSlot = @splat(.{}),
    device: ?gpu.GpuDevice = null,

    const Pending = struct { resource: GpuResource, device: gpu.GpuDevice, serial: u64 };

    /// Creates an empty queue.
    pub fn init(allocator: std.mem.Allocator) DeferredRelease {
        return .{ .allocator = allocator };
    }

    /// Number of resources waiting for GPU completion.
    pub fn pendingCount(self: *const DeferredRelease) usize {
        return self.pending.items.len;
    }

    /// Takes ownership of `resource`. Never fails: when the queue cannot grow, or no frame owner is
    /// attached, it waits for the device and destroys the resource now.
    pub fn retire(self: *DeferredRelease, device: gpu.GpuDevice, resource: GpuResource) void {
        if (self.live) {
            if (self.pending.append(self.allocator, .{ .resource = resource, .device = device, .serial = self.serials.retireSerial() })) |_| return else |_| {}
        }
        device.poll(true);
        destroyResource(device, resource);
    }

    /// Moves every handle of `scope` into the queue in reverse creation order and unbinds the scope.
    pub fn retireScope(self: *DeferredRelease, scope: *GpuResourceScope) void {
        if (scope.device) |device| {
            var remaining = scope.entries.items.len;
            while (remaining > 0) {
                remaining -= 1;
                self.retire(device, scope.entries.items[remaining]);
            }
        }
        scope.entries.clearRetainingCapacity();
        scope.device = null;
    }

    /// Destroys every resource whose submission completed. Returns the number destroyed.
    pub fn collect(self: *DeferredRelease) usize {
        var released: usize = 0;
        var kept: usize = 0;
        for (self.pending.items) |item| {
            if (self.serials.isComplete(item.serial)) {
                destroyResource(item.device, item.resource);
                released += 1;
            } else {
                self.pending.items[kept] = item;
                kept += 1;
            }
        }
        self.pending.shrinkRetainingCapacity(kept);
        return released;
    }

    /// Reads finished fences without blocking and collects what they released.
    pub fn poll(self: *DeferredRelease, device: gpu.GpuDevice) void {
        device.poll(false);
        for (&self.fences) |*slot| {
            if (slot.state == .submitted) {
                slot.ticket = device.beginReadback(slot.staging.?, 0, 4) catch {
                    slot.state = .idle;
                    continue;
                };
                slot.state = .reading;
            }
            if (slot.state != .reading) continue;
            var bytes: [4]u8 = undefined;
            const done = device.pollReadback(slot.ticket.?, &bytes) catch {
                device.cancelReadback(slot.ticket.?);
                slot.ticket = null;
                slot.state = .idle;
                continue;
            };
            if (!done) continue;
            self.serials.noteCompleted(slot.serial);
            slot.ticket = null;
            slot.state = .idle;
        }
        _ = self.collect();
    }

    /// Records the completion fence of the current frame. Skipped silently when every slot is busy or
    /// buffers cannot be created; a later fence then covers this submission too.
    pub fn recordFence(self: *DeferredRelease, device: gpu.GpuDevice, recorder: *gpu.CommandRecorder) void {
        self.device = device;
        const source = self.fence_source orelse blk: {
            self.fence_source = device.createBuffer(.{ .label = "extension release fence", .size = 4, .usage = .{ .copy_src = true, .copy_dst = true } }) catch return;
            break :blk self.fence_source.?;
        };
        for (&self.fences) |*slot| {
            if (slot.state != .idle) continue;
            if (slot.staging == null) {
                slot.staging = device.createBuffer(.{ .label = "extension release fence staging", .size = 4, .usage = .{ .map_read = true, .copy_dst = true } }) catch return;
            }
            recorder.copyBufferToBuffer(source, 0, slot.staging.?, 0, 4) catch return;
            slot.state = .recorded;
            slot.serial = self.serials.retireSerial();
            return;
        }
    }

    /// Reports whether the recorded frame was submitted to the GPU.
    pub fn frameResult(self: *DeferredRelease, submitted: bool) void {
        if (submitted) _ = self.serials.noteSubmitted();
        for (&self.fences) |*slot| {
            if (slot.state == .recorded) slot.state = if (submitted) .submitted else .idle;
        }
    }

    /// Waits for the device and destroys everything, including the fence buffers. Blocking; meant for
    /// shutdown and device replacement. Must not be called while unsubmitted commands reference the
    /// queued resources.
    pub fn flush(self: *DeferredRelease) void {
        const fence_device = self.device;
        if (fence_device) |device| device.poll(true);
        for (self.pending.items) |item| {
            item.device.poll(true);
            destroyResource(item.device, item.resource);
        }
        self.pending.clearRetainingCapacity();
        if (fence_device) |device| {
            for (&self.fences) |*slot| {
                if (slot.ticket) |ticket| device.cancelReadback(ticket);
                if (slot.staging) |buffer| device.destroyBuffer(buffer);
            }
            if (self.fence_source) |buffer| device.destroyBuffer(buffer);
        }
        self.forgetFences();
    }

    /// Drops all bookkeeping without calling the device, for a device that is already lost.
    pub fn abandon(self: *DeferredRelease) void {
        self.pending.clearRetainingCapacity();
        self.forgetFences();
    }

    fn forgetFences(self: *DeferredRelease) void {
        self.fences = @splat(.{});
        self.fence_source = null;
        self.device = null;
        self.serials.completed = self.serials.submitted;
    }

    /// Frees CPU storage. Resources still queued are abandoned: call `flush` first while the device is alive.
    pub fn deinit(self: *DeferredRelease) void {
        self.pending.deinit(self.allocator);
    }
};

test "submission serials keep unsubmitted and failed frames alive" {
    var serials: SubmissionSerials = .{};
    const retired = serials.retireSerial();
    serials.noteCompleted(100); // A completion report never runs ahead of submissions.
    try std.testing.expect(!serials.isComplete(retired));
    _ = serials.noteSubmitted();
    try std.testing.expect(!serials.isComplete(retired));
    serials.noteCompleted(retired);
    try std.testing.expect(serials.isComplete(retired));
    const after = serials.retireSerial();
    try std.testing.expect(!serials.isComplete(after));
}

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
