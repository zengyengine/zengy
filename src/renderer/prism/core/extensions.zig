//! Stage 10 Render Extension Hooks & Quality Presets (`src/renderer/prism/core/extensions.zig`).
//!
//! Provides versioned third-party render pass extension points (`before_opaque`,
//! `after_opaque`, `before_bloom`, `before_tonemap`, `after_tonemap`) with scoped owner revocation,
//! plus the canonical Prism quality preset matrix (`low`, `medium`, `high`, `ultra`).

const std = @import("std");
const engine = @import("engine");
const types = @import("types.zig");
const render_graph = @import("render_graph.zig");
const graphics = @import("graphics");
const extract = @import("extract.zig");
/// Callbacks of external passes executed in render graph order.
pub const gpu_passes = @import("gpu_passes.zig");
/// Render phases and draw providers for external geometry.
pub const draw_phase = @import("draw_phase.zig");
/// One warning per distinct failure of an optional extension.
pub const extension_failures = @import("extension_failures.zig");

const gpu = graphics.gpu;
const DeferredRelease = graphics.extension_resources.DeferredRelease;

/// Camera and target of the view being recorded. Matrices are column-major.
///
/// Under temporal anti-aliasing the scene is rendered with a sub-pixel jitter that the temporal resolve removes. Before
/// the resolve these matrices carry that jitter, like the scene. Opaque geometry and the transparent phase are recorded
/// there, so their items stay aligned with the jittered scene depth. After the resolve (`.before_bloom` and later) they
/// are the plain camera, because nothing would remove the jitter of an effect drawn there.
pub const ViewData = struct {
    view_matrix: [16]f32 = identity,
    proj_matrix: [16]f32 = identity,
    view_proj: [16]f32 = identity,
    /// Matrix the scene depth was rendered with. Invert this one, not `view_proj`, to rebuild positions from depth.
    /// Differs from `view_proj` by less than a pixel, and only after a temporal resolve.
    depth_view_proj: [16]f32 = identity,
    camera_position: [3]f32 = .{ 0, 0, 0 },
    /// Unit view direction.
    camera_forward: [3]f32 = .{ 0, 0, -1 },
    /// Size of the HDR and depth targets in pixels.
    width: u32 = 0,
    height: u32 = 0,

    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
};

/// Ordered hook points where external packages can inject custom render work.
pub const RenderHookPoint = enum(u8) {
    before_opaque = 0,
    after_opaque = 1,
    before_tonemap = 2,
    after_tonemap = 3,
    /// HDR effects after temporal resolve, before bloom. Appended to preserve old enum values.
    before_bloom = 4,
};

/// Semantic order of hook points (the enum's numeric values remain ABI-stable).
pub fn hookPointOrder(point: RenderHookPoint) u8 {
    return switch (point) {
        .before_opaque => 0,
        .after_opaque => 1,
        .before_bloom => 2,
        .before_tonemap => 3,
        .after_tonemap => 4,
    };
}

/// A resource the renderer exposes at a plugin hook point.
pub const ExtensionResource = enum(u8) { scene_color, depth, frame_color };

/// Access a plugin hook declares for a renderer-owned resource.
pub const ResourceAccessMode = enum(u8) { read, write, read_write };

/// Trusted extension metadata validated before a hook runs.
///
/// This declaration checks that requested resources are available and allowed at the hook point.
/// It is not a sandbox: callbacks also receive the low-level frame recorder and must obey the
/// declared access contract themselves.
pub const ExtensionResourceAccess = struct {
    resource: ExtensionResource,
    mode: ResourceAccessMode,
};

/// Frame and attachment access supplied while PBR records the real GPU command stream.
pub const RenderExtensionContext = struct {
    point: RenderHookPoint,
    view_id: types.RenderViewId,
    frame_epoch: u64,
    frame: *graphics.frame.FrameInput,
    /// Current HDR scene attachment at scene hook points; absent after tonemapping.
    scene_color: ?gpu.TextureViewHandle = null,
    /// Actual HDR format supplied by the renderer; no need to hardcode it in plugins.
    scene_color_format: ?gpu.TextureFormat = null,
    /// Current depth attachment where PBR has made it available.
    depth: ?gpu.TextureViewHandle = null,
    depth_format: ?gpu.TextureFormat = null,
    /// Texture behind `scene_color`, for passes that must copy the scene before writing it (distortion,
    /// refraction). Copy it; do not sample and render into it in one pass.
    scene_color_texture: ?gpu.TextureHandle = null,
    /// Camera of this view.
    view: ViewData = .{},
    /// Changes when the renderer drops its GPU device. Handles created under another generation are stale.
    device_generation: u64 = 0,
    /// Submission-safe destruction queue. Retire handles here instead of destroying them in a frame.
    release: ?*DeferredRelease = null,
    /// Lanes published by the last `render.extract` run, or null when there is none.
    lanes: ?*const extract.ExtractRegistry = null,
    /// Where a skipped extension is reported. Supplied by the renderer.
    failures: ?*extension_failures.FailureLog = null,

    /// Attach a plugin draw directly to the live HDR scene, without clearing it.
    /// Use only at scene hook points; late overlays must use frame.colorAttachment().
    pub fn hdrColorAttachment(self: *const @This()) !gpu.ColorAttachment {
        const view = self.scene_color orelse return error.MissingExtensionResource;
        return .{ .target = .{ .view = view }, .load = .load };
    }

    /// Preserve the scene depth buffer while depth-testing custom geometry.
    pub fn readOnlyDepthAttachment(self: *const @This()) !gpu.DepthAttachment {
        const view = self.depth orelse return error.MissingExtensionResource;
        return .{ .view = view, .depth_load = .load, .read_only = true };
    }
};

/// The host can discard commands from a failed optional extension without discarding
/// the rest of the frame. `abort_frame` retains the existing strict behavior.
pub const RenderHookFailurePolicy = enum(u8) { abort_frame, skip_pass };

/// Callback invoked at a real PBR command-recording hook point.
pub const RenderHookFn = *const fn (ctx: ?*anyopaque, frame: *RenderExtensionContext) anyerror!void;

/// Descriptor for a third-party render extension hook.
pub const RenderExtensionHook = struct {
    id: []const u8,
    owner_id: u64,
    point: RenderHookPoint,
    priority: i32 = 0,
    accesses: []const ExtensionResourceAccess = &.{},
    ctx: ?*anyopaque = null,
    execute: RenderHookFn,
    /// IDs that must have recorded before this hook. The dependency must already be
    /// registered and target the same or an earlier hook point. All names are owned
    /// by the registry after registration, not borrowed from the caller.
    after: []const []const u8 = &.{},
    failure: RenderHookFailurePolicy = .abort_frame,
    /// Last frame epoch this hook completed successfully. Owned by the registry,
    /// not accepted as state supplied by plugins during registration.
    last_success_epoch: u64 = 0,
};

/// Input of a per-tick preparation step. Valid only during the call.
pub const PrepareContext = struct {
    device: gpu.GpuDevice,
    recorder: *gpu.CommandRecorder,
    /// Simulation tick (`App.Time.frame_count`).
    tick: u64,
    /// Scaled seconds since the last preparation whose frame reached the GPU. Use it to advance state that lives on the
    /// GPU: the time of lost frames is included again. Zero while the game is paused.
    delta_seconds: f32,
    /// Scaled seconds since the steps last ran, whether or not that frame reached the GPU. Use it to advance state kept
    /// in CPU memory. Zero when a lost frame is prepared again in the same tick.
    cpu_delta_seconds: f32,
    /// Scaled elapsed simulation time.
    elapsed_seconds: f64,
    device_generation: u64,
    release: *DeferredRelease,
    lanes: ?*const extract.ExtractRegistry = null,
};

/// Work recorded once per simulation tick before any view renders: uploads and simulation dispatches.
/// Drawing belongs in graph passes or draw providers, which run for every view.
pub const PrepareStep = struct {
    name: []const u8,
    owner_id: u64 = 0,
    failure: RenderHookFailurePolicy = .abort_frame,
    ctx: ?*anyopaque = null,
    run: *const fn (ctx: ?*anyopaque, prepare: *PrepareContext) anyerror!void,
};

/// Input of a draw provider for one view.
pub const DrawQueueContext = struct {
    frame: *const RenderExtensionContext,
    phase: draw_phase.RenderPhase,
    /// Color target format pipelines must use.
    color_format: gpu.TextureFormat,
    /// Depth target format pipelines must use.
    depth_format: gpu.TextureFormat,
    collector: *draw_phase.DrawCollector,
};

/// Provider of external geometry for one render phase. It only queues items; it records nothing.
pub const DrawProvider = struct {
    name: []const u8,
    owner_id: u64 = 0,
    phase: draw_phase.RenderPhase = .transparent,
    failure: RenderHookFailurePolicy = .abort_frame,
    ctx: ?*anyopaque = null,
    queue: *const fn (ctx: ?*anyopaque, draws: *DrawQueueContext) anyerror!void,
};

/// Notification that the renderer is about to drop its GPU device. The device is still valid during
/// the call, and submitted work has finished; destroy or forget every handle created on it.
pub const DeviceReleaseHandler = struct {
    name: []const u8,
    owner_id: u64 = 0,
    ctx: ?*anyopaque = null,
    release: *const fn (ctx: ?*anyopaque, device: gpu.GpuDevice) void,
};

/// Notification that a render view is gone, for example because its camera was closed. View ids are never
/// reused, so per-view objects that are not released here are kept until the device is dropped.
pub const ViewReleaseHandler = struct {
    name: []const u8,
    owner_id: u64 = 0,
    ctx: ?*anyopaque = null,
    /// Frames that used the objects may still be in flight: hand them to `queue` instead of destroying them.
    release: *const fn (ctx: ?*anyopaque, view_id: types.RenderViewId, queue: *DeferredRelease) void,
};

fn NamedList(comptime T: type) type {
    return struct {
        items: std.ArrayList(T) = .empty,

        fn add(self: *@This(), allocator: std.mem.Allocator, value: T) !void {
            if (value.name.len == 0) return error.InvalidRenderHookId;
            var index: usize = self.items.items.len;
            for (self.items.items, 0..) |existing, i| {
                if (std.mem.eql(u8, existing.name, value.name)) return error.DuplicateRenderHook;
                // Name order keeps execution independent of registration order.
                if (index == self.items.items.len and std.mem.lessThan(u8, value.name, existing.name)) index = i;
            }
            var owned = value;
            owned.name = try allocator.dupe(u8, value.name);
            errdefer allocator.free(owned.name);
            try self.items.insert(allocator, index, owned);
        }

        fn removeOwner(self: *@This(), allocator: std.mem.Allocator, owner_id: u64) void {
            var i: usize = 0;
            while (i < self.items.items.len) {
                if (self.items.items[i].owner_id == owner_id) {
                    allocator.free(self.items.orderedRemove(i).name);
                } else i += 1;
            }
        }

        fn deinit(self: *@This(), allocator: std.mem.Allocator) void {
            for (self.items.items) |item| allocator.free(item.name);
            self.items.deinit(allocator);
        }
    };
}

/// Errors returned by `ExtensionRegistry.registerPass`.
pub const ExtensionPassError = render_graph.RenderGraphError || error{PassGraphNotAttached};

/// Counts returned by `ExtensionRegistry.unloadOwner`.
pub const ExtensionUnloadReport = struct {
    /// Render hooks removed for the owner.
    hooks: usize = 0,
    /// Passes, extractors and resources removed from the attached pass graph.
    passes: render_graph.UnloadReport = .{},
};

/// Counts returned by `ExtensionRegistry.teardownOwner`.
pub const ExtensionTeardownReport = struct {
    /// Render hooks removed for the owner.
    hooks: usize = 0,
    /// Removals and orphans of the attached pass graph. Empty when no graph is attached.
    passes: render_graph.TeardownReport = .{},
};

/// Registry of versioned third-party render hooks with deterministic ordering and owner revocation, and the owner of the
/// extension passes. `registerPass`, `unloadOwner` and `teardownOwner` route to the pass graph attached with
/// `attachPasses`, so one registry revokes everything an owner contributed to the hooks and the graph.
///
/// Owner rule. Owner 0 is the renderer. Its passes and resources are the built-in table of `pass_kinds`. They are
/// registered on the graph once, when `prism` starts, and they stay for the life of the App. No operation removes or
/// orphans owner 0: `registerPass`, `unloadOwner` and `teardownOwner` refuse it with `InvalidOwner`, and a plugin
/// teardown only receives the plugin's own nonzero owner id. A plugin pass is validated against the built-in graph like
/// any other pass. It may read or write a built-in resource by name and be ordered by `after` / `before` against a
/// built-in pass name. An unknown name fails with `UnknownResource` or `UnknownPass`, a write to a host resource fails
/// with `ProtectedResourceWrite`, and a read without a producer fails with `ReadBeforeWrite`.
pub const ExtensionRegistry = struct {
    allocator: std.mem.Allocator,
    hooks: std.ArrayList(RenderExtensionHook),
    /// Pass graph that receives the extension passes. Borrowed: the attaching owner keeps it alive until `attachPasses`
    /// is called again with another graph or the registry is destroyed. Null until attached.
    passes: ?*render_graph.RenderGraph = null,
    /// GPU callbacks of graph passes, executed in the graph's compiled order.
    gpu: gpu_passes.Registry = .{},
    prepare_steps: NamedList(PrepareStep) = .{},
    draw_providers: NamedList(DrawProvider) = .{},
    device_release_handlers: NamedList(DeviceReleaseHandler) = .{},
    view_release_handlers: NamedList(ViewReleaseHandler) = .{},
    /// Optional extensions that failed and were skipped.
    failures: extension_failures.FailureLog,

    /// Adds a per-tick preparation step. Errors: `DuplicateRenderHook`, `InvalidRenderHookId`, `OutOfMemory`.
    pub fn addPrepareStep(self: *ExtensionRegistry, step: PrepareStep) !void {
        try self.prepare_steps.add(self.allocator, step);
    }

    /// Adds a draw provider. Errors as `addPrepareStep`.
    pub fn addDrawProvider(self: *ExtensionRegistry, provider: DrawProvider) !void {
        try self.draw_providers.add(self.allocator, provider);
    }

    /// Adds a device release handler. Errors as `addPrepareStep`.
    pub fn addDeviceReleaseHandler(self: *ExtensionRegistry, handler: DeviceReleaseHandler) !void {
        try self.device_release_handlers.add(self.allocator, handler);
    }

    /// Adds a view release handler. Errors as `addPrepareStep`.
    pub fn addViewReleaseHandler(self: *ExtensionRegistry, handler: ViewReleaseHandler) !void {
        try self.view_release_handlers.add(self.allocator, handler);
    }

    /// Fills `collector` with the items of every provider of `phase` in name order, sorted for the view.
    /// A failing `skip_pass` provider contributes nothing.
    pub fn collectDraws(self: *const ExtensionRegistry, phase: draw_phase.RenderPhase, context: *const RenderExtensionContext, collector: *draw_phase.DrawCollector) !void {
        collector.reset();
        for (self.draw_providers.items.items) |provider| {
            if (provider.phase != phase) continue;
            var draws = DrawQueueContext{
                .frame = context,
                .phase = phase,
                .color_format = context.scene_color_format orelse return error.MissingExtensionResource,
                .depth_format = context.depth_format orelse return error.MissingExtensionResource,
                .collector = collector,
            };
            const mark = collector.count();
            provider.queue(provider.ctx, &draws) catch |err| {
                collector.truncate(mark);
                if (provider.failure == .abort_frame) return err;
                if (context.failures) |failures| failures.report(provider.owner_id, provider.name, err);
            };
        }
        collector.sort(phase, context.view.camera_position, context.view.camera_forward);
    }

    /// Initializes an empty `ExtensionRegistry` with no pass graph attached.
    pub fn init(allocator: std.mem.Allocator) ExtensionRegistry {
        return .{
            .allocator = allocator,
            .hooks = .empty,
            .failures = .{ .allocator = allocator },
        };
    }

    /// Routes `registerPass` and `unloadOwner` to `graph`. The graph must outlive this registry. Never fails.
    pub fn attachPasses(self: *ExtensionRegistry, graph: *render_graph.RenderGraph) void {
        self.passes = graph;
    }

    /// Registers a pass of an extension in the attached graph, with the owner in `desc.owner_id`. The graph validates the
    /// pass exactly as `RenderGraph.registerPass` does. Errors: `InvalidOwner` for owner 0 (the host registers its passes
    /// on the graph directly), `PassGraphNotAttached`, and every error of `RenderGraph.registerPass`. On error the graph
    /// is unchanged.
    pub fn registerPass(self: *ExtensionRegistry, desc: render_graph.PassDescriptor) ExtensionPassError!void {
        if (desc.owner_id == 0) return error.InvalidOwner;
        const graph = self.passes orelse return error.PassGraphNotAttached;
        try graph.registerPass(desc);
    }

    /// Removes every pass, extractor and resource of `owner_id` from the attached graph, then every render hook of that
    /// owner. Refused with `OwnerInUse` when another pass depends on them; then nothing is removed. Errors: `InvalidOwner`
    /// for owner 0, `OwnerInUse`, `OutOfMemory`.
    pub fn unloadOwner(self: *ExtensionRegistry, owner_id: u64) ExtensionPassError!ExtensionUnloadReport {
        if (owner_id == 0) return error.InvalidOwner;
        var report = ExtensionUnloadReport{};
        if (self.passes) |graph| report.passes = try graph.unloadOwner(owner_id);
        report.hooks = self.unregisterByOwner(owner_id);
        return report;
    }

    /// Tears down everything `owner_id` contributed: its render hooks, and its passes and extractors in the attached graph.
    /// It never refuses. A pass or extractor that another node still needs is kept as an orphan and reported in the
    /// result; see `RenderGraph.teardownOwner`. Hooks are removed first. If the graph teardown fails, the owner's graph
    /// nodes are marked orphaned, so that no callback of the owner runs again, and the error is returned. Errors:
    /// `InvalidOwner` for owner 0, `OutOfMemory`. Calling it again for the same owner changes nothing.
    pub fn teardownOwner(self: *ExtensionRegistry, owner_id: u64) ExtensionPassError!ExtensionTeardownReport {
        if (owner_id == 0) return error.InvalidOwner;
        var report = ExtensionTeardownReport{};
        report.hooks = self.unregisterByOwner(owner_id);
        const graph = self.passes orelse return report;
        report.passes = graph.teardownOwner(owner_id) catch |err| {
            graph.orphanOwner(owner_id);
            return err;
        };
        return report;
    }

    /// Releases owned hook ID copies and storage.
    pub fn deinit(self: *ExtensionRegistry) void {
        for (self.hooks.items) |h| {
            self.allocator.free(h.id);
            self.allocator.free(h.accesses);
            for (h.after) |name| self.allocator.free(name);
            self.allocator.free(h.after);
        }
        self.hooks.deinit(self.allocator);
        self.gpu.deinit(self.allocator);
        self.prepare_steps.deinit(self.allocator);
        self.draw_providers.deinit(self.allocator);
        self.device_release_handlers.deinit(self.allocator);
        self.view_release_handlers.deinit(self.allocator);
        self.failures.deinit();
    }

    /// Registers a hook with deterministic, validated dependencies. Forward and
    /// cross-stage reverse dependencies are rejected before allocating or mutating
    /// the registry. Hooks are ordered topologically within each point.
    pub fn registerHook(self: *ExtensionRegistry, hook: RenderExtensionHook) !void {
        if (hook.id.len == 0) return error.InvalidRenderHookId;
        try validateHook(hook);
        for (self.hooks.items) |existing| {
            if (std.mem.eql(u8, existing.id, hook.id)) return error.DuplicateRenderHook;
        }
        for (hook.after, 0..) |dependency, i| {
            if (dependency.len == 0 or std.mem.eql(u8, dependency, hook.id))
                return error.InvalidRenderHookDependency;
            for (hook.after[0..i]) |previous| {
                if (std.mem.eql(u8, previous, dependency)) return error.DuplicateRenderHookDependency;
            }
            const earlier = self.findHook(dependency) orelse return error.UnknownRenderHookDependency;
            if (hookPointOrder(earlier.point) > hookPointOrder(hook.point))
                return error.InvalidRenderHookDependencyOrder;
        }

        const id_copy = try self.allocator.dupe(u8, hook.id);
        errdefer self.allocator.free(id_copy);
        const accesses_copy = try self.allocator.dupe(ExtensionResourceAccess, hook.accesses);
        errdefer self.allocator.free(accesses_copy);

        const dependencies = try self.allocator.alloc([]const u8, hook.after.len);
        var copied: usize = 0;
        errdefer {
            for (dependencies[0..copied]) |name| self.allocator.free(name);
            self.allocator.free(dependencies);
        }
        for (hook.after) |dependency| {
            dependencies[copied] = try self.allocator.dupe(u8, dependency);
            copied += 1;
        }

        var owned = hook;
        owned.id = id_copy;
        owned.accesses = accesses_copy;
        owned.after = dependencies;
        owned.last_success_epoch = 0;
        try self.hooks.append(self.allocator, owned);
        self.sortHooks();
    }

    fn findHook(self: *const ExtensionRegistry, name: []const u8) ?RenderExtensionHook {
        for (self.hooks.items) |hook| {
            if (std.mem.eql(u8, hook.id, name)) return hook;
        }
        return null;
    }

    /// Stable topological ordering: priority and ID break ties among ready hooks.
    /// Cycles cannot be registered because dependencies must exist before their
    /// dependents, but this also preserves order after a different plugin unloads.
    fn sortHooks(self: *ExtensionRegistry) void {
        std.mem.sort(RenderExtensionHook, self.hooks.items, {}, lessThan);
        var next: usize = 0;
        while (next < self.hooks.items.len) : (next += 1) {
            var selected: ?usize = null;
            for (self.hooks.items[next..], next..) |candidate, i| {
                var ready = true;
                for (candidate.after) |dependency| {
                    var found = false;
                    for (self.hooks.items[0..next]) |earlier| {
                        if (std.mem.eql(u8, earlier.id, dependency)) {
                            found = true;
                            break;
                        }
                    }
                    if (!found) {
                        // After unloading an owner, a dependent may remain in the
                        // registry. Missing dependencies are skipped on execution.
                        if (self.findHook(dependency) != null) ready = false;
                    }
                }
                if (ready) {
                    selected = i;
                    break;
                }
            }
            const index = selected orelse unreachable;
            const entry = self.hooks.items[index];
            var i = index;
            while (i > next) : (i -= 1) self.hooks.items[i] = self.hooks.items[i - 1];
            self.hooks.items[next] = entry;
        }
    }

    /// Removes exactly one registered hook by ID. Used to roll back a failed
    /// compound registration without touching unrelated hooks of the same owner.
    /// The caller must ensure that no successfully registered dependent requires it.
    pub fn unregisterHook(self: *ExtensionRegistry, id: []const u8) bool {
        for (self.hooks.items, 0..) |hook, index| {
            if (!std.mem.eql(u8, hook.id, id)) continue;
            const removed = self.hooks.orderedRemove(index);
            self.allocator.free(removed.id);
            self.allocator.free(removed.accesses);
            for (removed.after) |dependency| self.allocator.free(dependency);
            self.allocator.free(removed.after);
            return true;
        }
        return false;
    }

    /// Removes every callback owned by `owner_id` (used on plugin unload / module stop): hooks, graph
    /// pass callbacks, preparation steps, draw providers and release handlers. Returns the hooks removed.
    pub fn unregisterByOwner(self: *ExtensionRegistry, owner_id: u64) usize {
        _ = self.gpu.unregisterByOwner(self.allocator, owner_id);
        self.prepare_steps.removeOwner(self.allocator, owner_id);
        self.draw_providers.removeOwner(self.allocator, owner_id);
        self.device_release_handlers.removeOwner(self.allocator, owner_id);
        self.view_release_handlers.removeOwner(self.allocator, owner_id);
        self.failures.removeOwner(owner_id);
        var removed: usize = 0;
        var i: usize = 0;
        while (i < self.hooks.items.len) {
            if (self.hooks.items[i].owner_id == owner_id) {
                const h = self.hooks.orderedRemove(i);
                self.allocator.free(h.id);
                self.allocator.free(h.accesses);
                for (h.after) |name| self.allocator.free(name);
                self.allocator.free(h.after);
                removed += 1;
            } else {
                i += 1;
            }
        }
        return removed;
    }

    /// Executes real GPU command hooks in dependency order. A failed optional hook
    /// rolls back only its recorded commands and presentation-target bookkeeping.
    /// An incomplete render/compute pass is never allowed to leak into the next hook.
    pub fn executePoint(self: *ExtensionRegistry, context: *RenderExtensionContext) !usize {
        var ran: usize = 0;
        for (self.hooks.items) |*h| {
            if (h.point != context.point) continue;
            var failed_dependency = false;
            for (h.after) |dependency| {
                const prerequisite = self.findHook(dependency) orelse {
                    failed_dependency = true;
                    break;
                };
                // A named dependency must have succeeded in this *same* frame.
                // Merely being registered is not enough: a skipped compute pass
                // must not allow a later draw to consume stale GPU state.
                if (context.frame_epoch == 0 or prerequisite.last_success_epoch != context.frame_epoch) {
                    failed_dependency = true;
                    break;
                }
            }
            if (failed_dependency) continue;
            const recorder = context.frame.recorder;
            const mark = recorder.mark();
            const was_color_used = context.frame.color_target_used;
            const failure: ?anyerror = blk: {
                validateAccesses(h.accesses, context.*) catch |err| break :blk err;
                h.execute(h.ctx, context) catch |err| break :blk err;
                if (recorder.open_render_pass or recorder.open_compute_pass) break :blk error.RenderHookPassLeftOpen;
                break :blk null;
            };
            if (failure) |err| {
                recorder.rollbackTo(mark);
                context.frame.color_target_used = was_color_used;
                if (h.failure == .abort_frame) return err;
                if (context.failures) |failures| failures.report(h.owner_id, h.id, err);
                continue;
            }
            h.last_success_epoch = context.frame_epoch;
            ran += 1;
        }
        return ran;
    }

    fn lessThan(_: void, a: RenderExtensionHook, b: RenderExtensionHook) bool {
        if (a.point != b.point) return hookPointOrder(a.point) < hookPointOrder(b.point);
        if (a.priority != b.priority) return a.priority < b.priority;
        return std.mem.lessThan(u8, a.id, b.id);
    }

    fn validateHook(hook: RenderExtensionHook) !void {
        for (hook.accesses, 0..) |access, i| {
            for (hook.accesses[0..i]) |previous| {
                if (previous.resource == access.resource) return error.DuplicateExtensionResourceAccess;
            }
            const valid = switch (access.resource) {
                .scene_color => hook.point != .after_tonemap,
                .depth => (hook.point == .after_opaque or hook.point == .before_bloom or hook.point == .before_tonemap) and access.mode == .read,
                .frame_color => hook.point == .after_tonemap and access.mode != .read,
            };
            if (!valid) return error.InvalidExtensionResourceAccess;
        }
    }

    /// Returns total registered hook count.
    pub fn count(self: *const ExtensionRegistry) usize {
        return self.hooks.items.len;
    }
};

/// Fails with `MissingExtensionResource` when a declared attachment is not available in `context`.
pub fn validateAccesses(accesses: []const ExtensionResourceAccess, context: RenderExtensionContext) !void {
    for (accesses) |access| switch (access.resource) {
        .scene_color => if (context.scene_color == null) return error.MissingExtensionResource,
        .depth => if (context.depth == null) return error.MissingExtensionResource,
        .frame_color => {},
    };
}

/// Diagnostics subsystem of the messages that a plugin teardown writes.
pub const teardown_subsystem = "render.extension";

/// Plugin teardown of `owner_id` in `graph`, the one cleanup path that removes an owner's passes and extractors. The
/// `prism` hook cleanup and the `render.extract` lane cleanup both call it, so their messages match. It never refuses:
/// nodes that a remaining node still reads are kept and marked orphaned, and a warning reports them. A failure is logged
/// as an error, and then the owner's nodes are orphaned, so that no callback of the owner runs again. Owner 0 is never
/// passed here, because plugin owners are nonzero. `diagnostics` is the App diagnostics.
pub fn teardownGraph(graph: *render_graph.RenderGraph, owner_id: u64, diagnostics: *engine.Diagnostics) void {
    const report = graph.teardownOwner(owner_id) catch |err| {
        graph.orphanOwner(owner_id);
        var buffer: [160]u8 = undefined;
        const message: []const u8 = std.fmt.bufPrint(
            &buffer,
            "render extension teardown failed: {s}; the owner's nodes are orphaned",
            .{@errorName(err)},
        ) catch "render extension teardown failed";
        diagnostics.log(.err, teardown_subsystem, message) catch {};
        return;
    };
    const kept = report.orphaned_passes + report.orphaned_extractors;
    if (kept == 0) return;
    var buffer: [160]u8 = undefined;
    const message: []const u8 = std.fmt.bufPrint(
        &buffer,
        "kept {d} orphaned pass or extractor(s) that other owners still read (OwnerInUse)",
        .{kept},
    ) catch "kept orphaned passes that other owners still read (OwnerInUse)";
    diagnostics.log(.warn, teardown_subsystem, message) catch {};
}

/// High-level Prism quality preset tier.
pub const QualityPreset = enum(u8) {
    low = 0,
    medium = 1,
    high = 2,
    ultra = 3,
};

/// Resolved feature policy for a `QualityPreset`.
pub const QualityPresetConfig = struct {
    shadow_cascades: u32,
    pcss_enabled: bool,
    ssao_enabled: bool,
    volumetric_enabled: bool,
    bloom_enabled: bool,
    anti_aliasing: types.AntiAliasingMode,
    resolution_scale: f32,
};

/// Returns the canonical Prism feature policy for `preset`.
pub fn presetConfig(preset: QualityPreset) QualityPresetConfig {
    return switch (preset) {
        .low => .{
            .shadow_cascades = 2,
            .pcss_enabled = false,
            .ssao_enabled = false,
            .volumetric_enabled = false,
            .bloom_enabled = false,
            .anti_aliasing = .fxaa,
            .resolution_scale = 0.85,
        },
        .medium => .{
            .shadow_cascades = 3,
            .pcss_enabled = false,
            .ssao_enabled = true,
            .volumetric_enabled = false,
            .bloom_enabled = true,
            .anti_aliasing = .fxaa,
            .resolution_scale = 1.0,
        },
        .high => .{
            .shadow_cascades = 4,
            .pcss_enabled = true,
            .ssao_enabled = true,
            .volumetric_enabled = true,
            .bloom_enabled = true,
            .anti_aliasing = .taa,
            .resolution_scale = 1.0,
        },
        .ultra => .{
            .shadow_cascades = 4,
            .pcss_enabled = true,
            .ssao_enabled = true,
            .volumetric_enabled = true,
            .bloom_enabled = true,
            .anti_aliasing = .taa,
            .resolution_scale = 1.0,
        },
    };
}
