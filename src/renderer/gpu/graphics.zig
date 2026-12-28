//! Optional Graphics Device Package (`official.graphics`).
//!
//! Provides `GraphicsDeviceService` (`engine.graphics.device/1`) as an optional
//! `engine.Module` depending on `engine.window/1`.
//!
//! Responsibilities:
//! - Manages generational `RenderTargetHandle` surfaces bound to window handles.
//! - Records `DrawCommand` lists (`clear`, `rect`, `text`) per frame and tracks `present()`.
//! - Enables `scheduler.render_extract_enabled` only while this module is active.
//! - Reports `error.DeviceUnavailable` deterministically when the device is lost.

const std = @import("std");
const engine = @import("engine");

/// Backend-neutral GPU resource, pipeline and command contract implemented by providers.
pub const gpu = @import("gpu.zig");
/// Per-plugin GPU resource scope with reverse-order destruction and explicit device loss.
pub const extension_resources = @import("extension_resources.zig");

/// Stable module owner identifier used when registering graphics services.
pub const MODULE_OWNER_ID: u64 = 2002;

/// Generational handle identifying a render target surface managed by `GraphicsDeviceService`.
pub const RenderTargetHandle = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Feature flags and optional adapter report describing the active graphics device's capabilities.
pub const DeviceCapabilities = struct {
    compute: bool = false,
    depth_texture_sampling: bool = true,
    storage_buffers: bool = false,
    timestamp_queries: bool = false,
    /// Full adapter report (features, limits, identification) when the provider exposes a `GpuDevice`.
    detected: ?gpu.Capabilities = null,
};

/// Backend-neutral 2D draw command vocabulary (defined in draw.zig).
pub const draw = @import("draw.zig");
pub const Color = draw.Color;
pub const MeshVertex2D = draw.MeshVertex2D;
pub const ClipRect = draw.ClipRect;
pub const GradientKind = draw.GradientKind;
pub const IconKind = draw.IconKind;
pub const DrawCommand = draw.DrawCommand;

/// Frame renderer extension point (defined in frame.zig).
pub const frame = @import("frame.zig");
/// PNG and baseline JPEG decoding to RGBA8 (defined in image_decode.zig).
pub const image_decode = @import("image_decode.zig");
/// Compressed and plain textures with mips, KTX2 and DDS files (defined in texture_data.zig).
pub const texture_data = @import("texture_data.zig");
/// CPU encoder and decoder for block-compressed formats.
pub const block_codec = @import("block_codec.zig");
pub const TextureData = texture_data.TextureData;
/// Asset processor that cooks PNG and JPEG images into compressed textures (defined in texture_processor.zig).
pub const texture_processor = @import("texture_processor.zig");
/// Streaming KTX2 loader that reads the index and each mip through source ranges.
pub const texture_stream = @import("texture_stream.zig");
/// PNG encoding of RGBA8 pixels (defined in image_encode.zig).
pub const image_encode = @import("image_encode.zig");
/// Capture of the presented frame to a PNG (defined in screenshot.zig).
pub const screenshot = @import("screenshot.zig");

/// Shared GPU texture store (defined in textures.zig).
pub const textures = @import("textures.zig");
pub const TextureId = textures.TextureId;

const RenderTargetSlot = struct {
    window_handle: u64,
    width: u32,
    height: u32,
    generation: u32,
    alive: bool,
    frame_open: bool,
    submitted_commands: usize,
    presented_frames: u64,
    skipped_frames: u64 = 0,
};

/// Optional backend hooks for native GPU providers (e.g., `official.graphics.wgpu`).
/// When `backend` is null, `GraphicsDeviceService` operates in headless software mode.
/// Outcome of presenting a frame. `skipped` means no frame reached the screen (for example the window is minimized
/// or the surface had no image to acquire); it is not an error and must not be counted as a presented frame.
pub const PresentResult = enum { presented, skipped };

/// Optional backend vtable hooks implemented by native GPU providers; when null, `GraphicsDeviceService` runs in headless software mode.
pub const BackendVTable = struct {
    on_create_surface: ?*const fn (ctx: *anyopaque, handle: RenderTargetHandle, window_handle: u64, width: u32, height: u32) anyerror!void = null,
    on_resize_surface: ?*const fn (ctx: *anyopaque, handle: RenderTargetHandle, width: u32, height: u32) void = null,
    on_destroy_surface: ?*const fn (ctx: *anyopaque, handle: RenderTargetHandle) void = null,
    on_present: ?*const fn (ctx: *anyopaque, handle: RenderTargetHandle, commands: []const DrawCommand) anyerror!PresentResult = null,
};

/// Service managing render target surfaces, per-frame 2D draw commands, registered frame renderers, and shared GPU textures.
pub const GraphicsDeviceService = struct {
    allocator: std.mem.Allocator,
    targets: std.ArrayList(RenderTargetSlot),
    last_frame_commands: std.ArrayList(DrawCommand),
    device_available: bool,
    caps: DeviceCapabilities,
    backend: ?*const BackendVTable = null,
    backend_ctx: ?*anyopaque = null,
    /// Resource and command interface of the active provider; null for the headless software service.
    gpu_device: ?gpu.GpuDevice = null,
    /// Renderers (2D, 3D, gizmos, ...) that draw into every presented frame, sorted by `frame.Order`.
    renderers: frame.RendererList = .{},
    /// Textures shared by every renderer (sprites, meshes, materials).
    textures: textures.TextureStore,

    /// Initializes a headless software `GraphicsDeviceService` with no native backend attached.
    pub fn init(allocator: std.mem.Allocator) GraphicsDeviceService {
        return .{
            .allocator = allocator,
            .targets = .empty,
            .last_frame_commands = .empty,
            .device_available = true,
            .caps = .{},
            .textures = textures.TextureStore.init(allocator),
        };
    }

    /// Initializes a `GraphicsDeviceService` backed by a native `BackendVTable`, context pointer, and reported capabilities.
    pub fn initWithBackend(
        allocator: std.mem.Allocator,
        backend: *const BackendVTable,
        backend_ctx: *anyopaque,
        caps: DeviceCapabilities,
    ) GraphicsDeviceService {
        return .{
            .allocator = allocator,
            .targets = .empty,
            .last_frame_commands = .empty,
            .device_available = true,
            .caps = caps,
            .backend = backend,
            .backend_ctx = backend_ctx,
            .textures = textures.TextureStore.init(allocator),
        };
    }

    /// Releases all registered frame renderers, shared textures, surface slots, and command buffers.
    pub fn deinit(self: *GraphicsDeviceService) void {
        // Renderers first: their bind groups reference texture views owned by the store.
        if (self.gpu_device) |device| self.renderers.releaseAll(device);
        self.renderers.deinit(self.allocator);
        self.textures.deinit(self.gpu_device);
        self.targets.deinit(self.allocator);
        self.last_frame_commands.deinit(self.allocator);
    }

    /// Returns the reported `DeviceCapabilities` for this graphics service.
    pub fn capabilities(self: *const GraphicsDeviceService) DeviceCapabilities {
        return self.caps;
    }

    /// Destroys a shared texture after telling every renderer to drop bindings that reference it.
    pub fn destroyTexture(self: *GraphicsDeviceService, id: TextureId) void {
        const device = self.gpu_device orelse return;
        self.renderers.forgetTexture(device, id);
        self.textures.destroy(device, id);
    }

    /// Registers a renderer that records GPU work into every presented frame (see `frame.zig`).
    pub fn registerRenderer(self: *GraphicsDeviceService, renderer: frame.FrameRenderer) !void {
        try self.renderers.register(self.allocator, renderer);
    }

    /// Unregisters a previously registered frame renderer by `name`; returns `true` if one was removed.
    pub fn unregisterRenderer(self: *GraphicsDeviceService, name: []const u8) bool {
        return self.renderers.unregister(name);
    }

    /// Returns the provider's GPU resource interface, or `error.GpuUnavailable` for the software service.
    pub fn gpuDevice(self: *const GraphicsDeviceService) !gpu.GpuDevice {
        return self.gpu_device orelse error.GpuUnavailable;
    }

    /// Updates whether the graphics device is available; when `false`, frame and surface operations return `error.DeviceUnavailable`.
    pub fn setDeviceAvailable(self: *GraphicsDeviceService, available: bool) void {
        self.device_available = available;
    }

    /// Creates or reuses a render surface slot bound to `window_handle` with initial pixel dimensions `width` by `height`; returns `error.DeviceUnavailable` if the device is lost.
    pub fn createSurface(self: *GraphicsDeviceService, window_handle: u64, width: u32, height: u32) !RenderTargetHandle {
        if (!self.device_available) return error.DeviceUnavailable;
        for (self.targets.items, 0..) |*slot, i| {
            if (!slot.alive) {
                const gen = if (slot.generation == 0) @as(u32, 1) else slot.generation;
                slot.* = .{
                    .window_handle = window_handle,
                    .width = width,
                    .height = height,
                    .generation = gen,
                    .alive = true,
                    .frame_open = false,
                    .submitted_commands = 0,
                    .presented_frames = 0,
                };
                const handle: RenderTargetHandle = .{ .index = @intCast(i), .generation = gen };
                if (self.backend) |vt| {
                    if (vt.on_create_surface) |cb| {
                        errdefer slot.alive = false;
                        try cb(self.backend_ctx.?, handle, window_handle, width, height);
                    }
                }
                return handle;
            }
        }
        const idx: u32 = @intCast(self.targets.items.len);
        try self.targets.append(self.allocator, .{
            .window_handle = window_handle,
            .width = width,
            .height = height,
            .generation = 1,
            .alive = true,
            .frame_open = false,
            .submitted_commands = 0,
            .presented_frames = 0,
        });
        const handle: RenderTargetHandle = .{ .index = idx, .generation = 1 };
        if (self.backend) |vt| {
            if (vt.on_create_surface) |cb| {
                errdefer self.targets.items[idx].alive = false;
                try cb(self.backend_ctx.?, handle, window_handle, width, height);
            }
        }
        return handle;
    }

    fn getSlotMut(self: *GraphicsDeviceService, handle: RenderTargetHandle) ?*RenderTargetSlot {
        if (handle.index >= self.targets.items.len) return null;
        const slot = &self.targets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot;
    }

    /// Updates the pixel dimensions of an existing render surface and notifies the backend; returns `false` if `handle` is stale or invalid.
    pub fn resizeSurface(self: *GraphicsDeviceService, handle: RenderTargetHandle, width: u32, height: u32) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        slot.width = width;
        slot.height = height;
        if (self.backend) |vt| {
            if (vt.on_resize_surface) |cb| cb(self.backend_ctx.?, handle, width, height);
        }
        return true;
    }

    /// Destroys a render surface, bumps its slot generation, and notifies the backend; returns `false` if `handle` is stale or invalid.
    pub fn destroySurface(self: *GraphicsDeviceService, handle: RenderTargetHandle) bool {
        const slot = self.getSlotMut(handle) orelse return false;
        if (self.backend) |vt| {
            if (vt.on_destroy_surface) |cb| cb(self.backend_ctx.?, handle);
        }
        slot.alive = false;
        slot.generation +%= 1;
        return true;
    }

    /// Opens a new frame for `handle` and clears the previous frame's recorded draw commands; returns `error.DeviceUnavailable` or `error.InvalidSurfaceHandle`.
    pub fn beginFrame(self: *GraphicsDeviceService, handle: RenderTargetHandle) !void {
        if (!self.device_available) return error.DeviceUnavailable;
        const slot = self.getSlotMut(handle) orelse return error.InvalidSurfaceHandle;
        slot.frame_open = true;
        slot.submitted_commands = 0;
        self.last_frame_commands.clearRetainingCapacity();
    }

    /// Appends `cmds` to the current open frame for `handle`; returns `error.DeviceUnavailable`, `error.InvalidSurfaceHandle`, or `error.FrameNotStarted`.
    pub fn submitDrawCommands(self: *GraphicsDeviceService, handle: RenderTargetHandle, cmds: []const DrawCommand) !void {
        if (!self.device_available) return error.DeviceUnavailable;
        const slot = self.getSlotMut(handle) orelse return error.InvalidSurfaceHandle;
        if (!slot.frame_open) return error.FrameNotStarted;

        try self.last_frame_commands.appendSlice(self.allocator, cmds);
        slot.submitted_commands += cmds.len;
    }

    /// Presents the open frame. Only `.presented` frames are counted by `presentedFrames`; `.skipped` ones by `skippedFrames`.
    pub fn present(self: *GraphicsDeviceService, handle: RenderTargetHandle) !PresentResult {
        if (!self.device_available) return error.DeviceUnavailable;
        const slot = self.getSlotMut(handle) orelse return error.InvalidSurfaceHandle;
        if (!slot.frame_open) return error.FrameNotStarted;
        defer slot.frame_open = false;
        var result: PresentResult = .presented;
        if (self.backend) |vt| {
            if (vt.on_present) |cb| {
                result = try cb(self.backend_ctx.?, handle, self.last_frame_commands.items);
            }
        }
        switch (result) {
            .presented => slot.presented_frames += 1,
            .skipped => slot.skipped_frames += 1,
        }
        return result;
    }

    /// Frames the provider dropped without presenting (minimized window, nothing to acquire).
    pub fn skippedFrames(self: *const GraphicsDeviceService, handle: RenderTargetHandle) ?u64 {
        if (handle.index >= self.targets.items.len) return null;
        const slot = &self.targets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.skipped_frames;
    }

    /// Returns the total number of `.presented` frames for `handle`, or `null` if the handle is invalid or destroyed.
    pub fn presentedFrames(self: *const GraphicsDeviceService, handle: RenderTargetHandle) ?u64 {
        if (handle.index >= self.targets.items.len) return null;
        const slot = &self.targets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.presented_frames;
    }

    /// Returns the underlying window handle bound to `handle`, or `null` if the handle is invalid or destroyed.
    pub fn getTargetWindowHandle(self: *const GraphicsDeviceService, handle: RenderTargetHandle) ?u64 {
        if (handle.index >= self.targets.items.len) return null;
        const slot = &self.targets.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.window_handle;
    }
};

/// Typed resource published by providers that own `GraphicsDeviceService` inside provider state.
pub const GraphicsDeviceResource = struct {
    /// Provider-owned graphics service. The provider outlives renderer consumers by module order.
    service: *GraphicsDeviceService,
};

/// Returns the active typed graphics service for software and native providers.
pub fn getDeviceService(app: *engine.App) ?*GraphicsDeviceService {
    if (app.resources.get(GraphicsDeviceService)) |service| return service;
    const resource = app.resources.get(GraphicsDeviceResource) orelse return null;
    return resource.service;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));

    try app.resources.insert(GraphicsDeviceService, GraphicsDeviceService.init(app.allocator));
    const svc = app.resources.get(GraphicsDeviceService).?;

    app.scheduler.render_extract_enabled = true;

    try app.services.register(.{
        .capability = "engine.graphics.device",
        .major_version = 1,
        .provider_id = "official.graphics.software",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(GraphicsDeviceService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    app.scheduler.render_extract_enabled = false;
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(GraphicsDeviceService);
}

/// Publishes the live GPU resources of `service` as `gpu/*` metrics when the app has a `MetricsRegistry`.
/// Device providers call it from their module start and call `MetricsRegistry.unregisterByOwner(owner_id)` in stop.
pub fn attachMetrics(app: *engine.App, service: *GraphicsDeviceService, owner_id: u64) !void {
    const registry = app.resources.get(engine.MetricsRegistry) orelse return;
    try registry.addSource(.{ .context = service, .owner_id = owner_id, .min_interval_s = metrics_interval_s, .sample = sampleMetrics });
}

/// Providers count their live objects by visiting them, so `sampleMetrics` does not run each frame.
const metrics_interval_s = 0.25;

fn sampleMetrics(context: *anyopaque, registry: *engine.MetricsRegistry) void {
    const service: *GraphicsDeviceService = @ptrCast(@alignCast(context));
    const device = service.gpu_device orelse return;
    const usage = device.resourceUsage() orelse return;
    // Metrics registered at run time belong to the application, so they outlive a provider that is replaced.
    const values = .{
        .{ "gpu/buffers", .count, usage.buffers },
        .{ "gpu/buffer_memory", .bytes, usage.buffer_bytes },
        .{ "gpu/textures", .count, usage.textures },
        .{ "gpu/texture_memory", .bytes, usage.texture_bytes },
        .{ "gpu/render_pipelines", .count, usage.render_pipelines },
        .{ "gpu/compute_pipelines", .count, usage.compute_pipelines },
        .{ "gpu/bind_groups", .count, usage.bind_groups },
    };
    inline for (values) |entry| {
        if (registry.getOrRegister(.{ .name = entry[0], .unit = entry[1] })) |id| registry.recordCount(id, entry[2]) else |_| {}
    }
}

/// Returns the `official.graphics` `engine.Module` descriptor providing `"engine.graphics.device/1"`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.graphics",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.graphics.device/1"},
            .required_capabilities = &.{"engine.window/1"},
        },
        .build = buildModule,
        .stop = stopModule,
    };
}

/// Which render target a capture request reads back. `final` is the post-processed scene frame without 2D
/// overlays; `presented` is the frame exactly as shown, overlays included. `hdr` and `ssao` need the 3D
/// renderer and are rejected by providers that cannot produce them.
pub const CaptureTarget = enum { final, hdr, ssao, presented };

/// A captured render target as float RGBA. `final` captures hold display values in `[0, 1]`; `hdr` captures
/// hold scene-linear radiance. Providers fill it; `official.testing` turns it into PNGs, statistics and diffs.
pub const CaptureImage = struct {
    width: u32,
    height: u32,
    /// `width * height * 4` floats, row-major, top row first. Owned by the image.
    rgba: []f32,

    /// Frees the owned `rgba` pixel buffer using `allocator` and invalidates `self`.
    pub fn deinit(self: *CaptureImage, allocator: std.mem.Allocator) void {
        allocator.free(self.rgba);
        self.* = undefined;
    }
};

fn serviceOf(app: *engine.App) !*GraphicsDeviceService {
    return getDeviceService(app) orelse error.MissingGraphicsDevice;
}

/// Uploads tightly packed linear RGBA8 pixels (normals, roughness, UI) with a full mip chain.
/// The returned id is valid for every renderer; 0 is reserved for the built-in white texture.
pub fn createTextureRgba8(app: *engine.App, width: u32, height: u32, pixels: []const u8) !TextureId {
    const service = try serviceOf(app);
    return service.textures.createRgba8(try service.gpuDevice(), width, height, pixels, false);
}

/// Uploads sRGB-encoded RGBA8 pixels (albedo, emissive) with a full mip chain.
pub fn createTextureSrgbRgba8(app: *engine.App, width: u32, height: u32, pixels: []const u8) !TextureId {
    const service = try serviceOf(app);
    return service.textures.createRgba8(try service.gpuDevice(), width, height, pixels, true);
}

/// Uploads the bytes of a KTX2, DDS, PNG or JPEG file. Compressed files keep their mips; PNG and JPEG get a full chain.
/// `srgb` is true for color (albedo, emissive) and false for data (normals, roughness, UI).
pub fn createTextureFromImage(app: *engine.App, bytes: []const u8, srgb: bool) !TextureId {
    const service = try serviceOf(app);
    const device = try service.gpuDevice();
    if (texture_data.isContainer(bytes)) return service.textures.createFromContainer(device, bytes, srgb);
    const image = try image_decode.decodeImage(app.allocator, bytes);
    defer image.deinit(app.allocator);
    return service.textures.createRgba8(device, image.width, image.height, image.pixels, srgb);
}

/// Destroys a texture created with one of the functions above.
pub fn destroyTexture(app: *engine.App, id: TextureId) void {
    const service = serviceOf(app) catch return;
    service.destroyTexture(id);
}
