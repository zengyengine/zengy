//! Prism Modular Rendering Framework (`official.render.prism`, Stage 01 Foundation).
//!
//! Provides `PrismService` (`engine.render.prism/1`):
//! - Generational `ViewRegistry` with per-view settings, capability fallback,
//!   and temporal history invalidation.
//! - Declarative `PassGraph` with cycle detection, read-before-write checks,
//!   and deterministic topological schedule compilation.
//! - `ShaderInterfaceDesc`, `PipelineCacheKey`, and completion-aware `RetirementQueue`.
//! - Headless `RecordingBackend` for contract validation without a GPU.

const std = @import("std");
const engine = @import("engine");
const graphics = @import("graphics");

pub const types = @import("core/types.zig");
pub const pass_graph = @import("core/pass_graph.zig");
pub const render_world = @import("core/render_world.zig");
pub const coordinates = @import("core/coordinates.zig");
pub const extensions = @import("core/extensions.zig");
pub const render_resources = @import("core/render_resources.zig");
pub const extract = @import("core/extract.zig");
pub const extract_schedule = @import("core/extract_schedule.zig");
pub const render_graph = @import("core/render_graph.zig");
/// Built-in pass table: each renderer `PassKind` as a named `RenderGraph` pass with its render resources (A07.2).
pub const pass_kinds = @import("core/pass_kinds.zig");
pub const snapshot = @import("core/snapshot.zig");
pub const editor_api = @import("core/editor_api.zig");
pub const temporal = @import("features/temporal.zig");
pub const reflections = @import("features/reflections.zig");
pub const atmosphere = @import("features/atmosphere.zig");
pub const shadows = @import("passes/shadows.zig");
pub const photometry = @import("lighting/photometry.zig");
pub const area_lights = @import("lighting/area_lights.zig");
pub const baked_gi = @import("lighting/baked_gi.zig");
pub const manifest = @import("resources/manifest.zig");
pub const shader_catalog = @import("resources/shader_catalog.zig");
pub const recording_backend = @import("resources/recording_backend.zig");
/// Named shaders with cached pipelines, hot replacement and last-good fallback.
pub const shader_registry = @import("core/shader_registry.zig");
/// Execution of external passes in render graph order.
pub const gpu_passes = extensions.gpu_passes;
/// Render phases, draw items and batching.
pub const draw_phase = extensions.draw_phase;

/// Camera and target of the view an extension is recording.
pub const ViewData = extensions.ViewData;
/// Input of a per-tick preparation step.
pub const PrepareContext = extensions.PrepareContext;
/// Per-tick preparation step of a plugin.
pub const PrepareStep = extensions.PrepareStep;
/// Input of a draw provider.
pub const DrawQueueContext = extensions.DrawQueueContext;
/// Provider of external geometry for one render phase.
pub const DrawProvider = extensions.DrawProvider;
/// Notification that the renderer drops its GPU device.
pub const DeviceReleaseHandler = extensions.DeviceReleaseHandler;
/// Notification that a render view is gone.
pub const ViewReleaseHandler = extensions.ViewReleaseHandler;
/// Phase a draw provider records into.
pub const RenderPhase = draw_phase.RenderPhase;
/// One draw queued by a provider.
pub const DrawItem = draw_phase.DrawItem;
/// Named shader and pipeline cache.
pub const ShaderRegistry = shader_registry.ShaderRegistry;

pub const LightingMode = types.LightingMode;
pub const AntiAliasingMode = types.AntiAliasingMode;
pub const RenderViewSettings = types.RenderViewSettings;
pub const RenderViewId = types.RenderViewId;
pub const BackendCapabilities = types.BackendCapabilities;
pub const EffectiveViewConfig = types.EffectiveViewConfig;
pub const FallbackReason = types.FallbackReason;
pub const ViewRegistry = types.ViewRegistry;
pub const PassGraph = pass_graph.PassGraph;
pub const PassDesc = pass_graph.PassDesc;
pub const PassKind = pass_graph.PassKind;
pub const RenderWorld = render_world.RenderWorld;
pub const RenderInstance = render_world.RenderInstance;
pub const QueueEntry = render_world.QueueEntry;
pub const DrawBatch = render_world.DrawBatch;
pub const VisibilityStats = render_world.VisibilityStats;
pub const HiZPyramid = temporal.HiZPyramid;
pub const TemporalHistoryManager = temporal.TemporalHistoryManager;
pub const ViewTemporalState = temporal.ViewTemporalState;
pub const PipelineCacheKey = manifest.PipelineCacheKey;
pub const RetirementQueue = manifest.RetirementQueue;
/// PBR hook attachment resources available to plugins.
pub const ExtensionResource = extensions.ExtensionResource;
/// Declared read/write use of a PBR hook attachment.
pub const ExtensionResourceAccess = extensions.ExtensionResourceAccess;
/// Access mode declared for a plugin render hook.
pub const ResourceAccessMode = extensions.ResourceAccessMode;
/// Ordered insertion point within the production PBR frame.
pub const RenderHookPoint = extensions.RenderHookPoint;
/// Frame recorder and renderer attachments available during a PBR hook.
pub const RenderExtensionContext = extensions.RenderExtensionContext;
/// Owner-scoped callback registered by a render plugin.
pub const RenderExtensionHook = extensions.RenderExtensionHook;
pub const PrismBackendVTable = recording_backend.PrismBackendVTable;
pub const RecordingBackend = recording_backend.RecordingBackend;

/// Result of dispatching a scheduled pass through its production recording handler.
pub const PassDispatchResult = enum { recorded, skipped, fallback_recorded };

/// Callback pair used by graph execution to record a real pass body and its optional fallback.
pub const PassExecutionHandler = struct {
    ctx: ?*anyopaque = null,
    record: *const fn (ctx: ?*anyopaque, view_id: RenderViewId, pass: PassDesc) anyerror!void,
    fallback: ?*const fn (ctx: ?*anyopaque, view_id: RenderViewId, pass: PassDesc) anyerror!void = null,
};

/// Owner ID used when registering `official.render.prism` services.
pub const MODULE_OWNER_ID: u64 = 2046;
const MAX_CACHED_SCHEDULES: usize = 16;

const ScheduleCacheEntry = struct {
    fingerprint: u64,
    schedule: pass_graph.CompiledSchedule,
};

/// Feature toggles controlling which passes are active in the default Forward+ graph.
pub const ForwardPlusGraphOptions = struct {
    enable_shadows: bool = true,
    enable_local_shadows: bool = true,
    enable_dynamic_gi: bool = false,
    enable_ssao: bool = true,
    enable_screen_transport: bool = false,
    enable_volumetric: bool = false,
    enable_taa: bool = false,
    enable_motion_blur: bool = false,
    enable_depth_of_field: bool = false,
    enable_auto_exposure: bool = true,
    enable_bloom: bool = true,
};

/// Orchestrates Prism views, frame epochs, resource retirement, and pass execution (`engine.render.prism/1`).
pub const PrismService = struct {
    allocator: std.mem.Allocator,
    views: ViewRegistry,
    world: RenderWorld,
    history: TemporalHistoryManager,
    extensions: extensions.ExtensionRegistry,
    retirement: RetirementQueue,
    schedule_cache: std.ArrayList(ScheduleCacheEntry) = .empty,
    schedule_cache_hits: u64 = 0,
    schedule_cache_misses: u64 = 0,
    backend: ?PrismBackendVTable = null,
    frame_epoch: u64 = 0,
    completed_epoch: u64 = 0,
    /// App that owns the service; source of the clock and the extraction lanes. Null when constructed directly.
    app: ?*engine.App = null,
    /// Shaders registered by plugins.
    shaders: shader_registry.ShaderRegistry,
    /// Submission-safe destruction queue of extension GPU resources.
    release: graphics.extension_resources.DeferredRelease,
    /// Generation of the renderer's GPU device; see `releaseDevice`.
    device_generation: u64 = 1,
    collector: draw_phase.DrawCollector,
    /// Counts of the last recorded phase, per `RenderPhase`.
    phase_stats: [2]draw_phase.PhaseStats = @splat(.{}),
    prepared_tick: ?u64 = null,
    prepared_generation: u64 = 0,
    prepared_elapsed: f64 = 0,
    /// A preparation was recorded and the outcome of its frame is not known yet.
    prepared_pending: bool = false,
    /// The last prepared frame never reached the GPU, so its tick must be prepared again.
    prepared_lost: bool = false,
    /// Elapsed time of the last preparation that reached the GPU.
    landed_elapsed: f64 = 0,

    /// Opens a graph execution whose individual pass calls are issued immediately before recording each pass.
    pub fn beginGraphForView(self: *PrismService, view_id: RenderViewId, graph: *const PassGraph) !GraphExecution {
        self.frame_epoch +%= 1;
        if (self.frame_epoch == 0) self.frame_epoch = 1;
        return self.beginGraphForViewAtEpoch(view_id, graph, self.frame_epoch);
    }

    /// Opens graph execution using an epoch already allocated by an extension-owned frame.
    pub fn beginGraphForViewAtEpoch(self: *PrismService, view_id: RenderViewId, graph: *const PassGraph, epoch: u64) !GraphExecution {
        if (self.views.getView(view_id) == null) return error.InvalidRenderView;
        const schedule = try self.cachedSchedule(graph);
        if (epoch > self.frame_epoch) self.frame_epoch = epoch;
        if (self.backend) |backend| try backend.begin_frame(backend.ctx, epoch);
        return .{
            .service = self,
            .view_id = view_id,
            .graph = graph,
            .schedule = schedule,
            .epoch = epoch,
        };
    }

    fn cachedSchedule(self: *PrismService, graph: *const PassGraph) !pass_graph.CompiledSchedule {
        const fingerprint = graph.fingerprint();
        for (self.schedule_cache.items) |entry| {
            if (entry.fingerprint == fingerprint) {
                self.schedule_cache_hits +|= 1;
                return .{ .allocator = self.allocator, .order = entry.schedule.order, .owns_order = false };
            }
        }

        self.schedule_cache_misses +|= 1;
        var compiled = try graph.compile(self.allocator);
        errdefer compiled.deinit();
        // If every cache slot is occupied, keep the temporary schedule owned by this execution instead of
        // evicting an entry that another in-flight view may currently be borrowing.
        if (self.schedule_cache.items.len == MAX_CACHED_SCHEDULES) return compiled;
        try self.schedule_cache.append(self.allocator, .{ .fingerprint = fingerprint, .schedule = compiled });
        compiled.owns_order = false;
        const cached = self.schedule_cache.items[self.schedule_cache.items.len - 1].schedule;
        return .{ .allocator = self.allocator, .order = cached.order, .owns_order = false };
    }

    /// Initializes `PrismService`.
    pub fn init(allocator: std.mem.Allocator) PrismService {
        return .{
            .allocator = allocator,
            .views = ViewRegistry.init(allocator),
            .world = RenderWorld.init(allocator),
            .history = TemporalHistoryManager.init(allocator),
            .extensions = extensions.ExtensionRegistry.init(allocator),
            .retirement = RetirementQueue.init(allocator),
            .shaders = shader_registry.ShaderRegistry.init(allocator),
            .release = graphics.extension_resources.DeferredRelease.init(allocator),
            .collector = draw_phase.DrawCollector.init(allocator),
        };
    }

    /// Flushes remaining retired resources and releases service storage.
    pub fn deinit(self: *PrismService) void {
        for (self.schedule_cache.items) |*entry| entry.schedule.deinit();
        self.schedule_cache.deinit(self.allocator);
        _ = self.retirement.flushAll();
        self.retirement.deinit();
        self.collector.deinit();
        self.shaders.deinit();
        // The renderer flushes while its device is alive; anything left belongs to a device we cannot reach.
        self.release.abandon();
        self.release.deinit();
        self.extensions.deinit();
        self.history.deinit();
        self.world.deinit();
        self.views.deinit();
    }

    /// Attaches or detaches the active `PrismBackendVTable`.
    pub fn setBackend(self: *PrismService, backend: ?PrismBackendVTable) void {
        self.backend = backend;
    }

    /// Returns capabilities reported by the active backend (or conservative headless defaults).
    pub fn capabilities(self: *const PrismService) BackendCapabilities {
        return if (self.backend) |b| b.capabilities else .{};
    }

    /// Resolves effective view settings against active backend capabilities.
    pub fn resolveView(self: *const PrismService, id: RenderViewId) !EffectiveViewConfig {
        const v = self.views.getViewConst(id) orelse return error.InvalidRenderView;
        return types.resolveViewConfig(v.settings, self.capabilities());
    }

    /// Starts a renderer-owned extension frame and returns its shared epoch.
    pub fn beginExtensionFrame(self: *PrismService, view_id: RenderViewId, width: u32, height: u32) !u64 {
        if (!self.views.resizeView(view_id, width, height)) return error.InvalidRenderView;
        self.frame_epoch +%= 1;
        if (self.frame_epoch == 0) self.frame_epoch = 1;
        return self.frame_epoch;
    }

    /// Marks a renderer-owned extension frame complete after PBR recording succeeds.
    pub fn completeExtensionFrame(self: *PrismService, view_id: RenderViewId) !void {
        const view = self.views.getView(view_id) orelse return error.InvalidRenderView;
        view.frame_index += 1;
        view.history_valid = true;
    }

    /// Dispatches hooks through this service's extension registry for a real renderer frame.
    pub fn executeExtensions(self: *PrismService, context: *extensions.RenderExtensionContext) !usize {
        if (self.views.getView(context.view_id) == null) return error.InvalidRenderView;
        return self.extensions.executePoint(context);
    }

    /// Published lanes of the App's extraction schedule, or null before the first publication.
    pub fn publishedLanes(self: *const PrismService) ?*const extract.ExtractRegistry {
        const app = self.app orelse return null;
        const state = app.resources.get(extract_schedule.ExtractState) orelse return null;
        if (state.registry.published_epoch == 0) return null;
        return &state.registry;
    }

    /// Returns the pipeline of a registered shader for `context`; see `ShaderRegistry.pipeline`.
    pub fn pipeline(self: *PrismService, request: shader_registry.PipelineRequest, context: *const extensions.RenderExtensionContext) !shader_registry.Pipeline {
        return self.shaders.pipeline(request, context.frame.device, self.device_generation, &self.release);
    }

    /// Called by the renderer before it records the views of one presented frame.
    pub fn beginDeviceFrame(self: *PrismService, device: graphics.gpu.GpuDevice) void {
        self.release.live = true;
        self.release.poll(device);
    }

    /// Records the preparation steps when the simulation tick or the device generation changed.
    /// Without an App every call counts as a new tick of 1/60 s.
    pub fn runPrepare(self: *PrismService, device: graphics.gpu.GpuDevice, recorder: *graphics.gpu.CommandRecorder) !void {
        if (self.extensions.prepare_steps.items.items.len == 0) return;
        const time = if (self.app) |app| app.resources.get(engine.Time) else null;
        const tick: u64 = if (time) |t| t.frame_count else (self.prepared_tick orelse 0) + 1;
        const elapsed: f64 = if (time) |t| t.elapsed_s else self.prepared_elapsed + 1.0 / 60.0;
        const fresh_device = self.prepared_tick == null or self.prepared_generation != self.device_generation;
        if (!fresh_device and !self.prepared_lost and self.prepared_tick == tick) return;
        // A host that does not report frame results is assumed to have submitted the previous frame.
        if (self.prepared_pending) self.landed_elapsed = self.prepared_elapsed;
        // GPU state starts over on a new device: only the current tick counts.
        const tick_delta: f64 = if (time) |t| t.delta_s else 1.0 / 60.0;
        if (fresh_device) self.landed_elapsed = elapsed - tick_delta;
        // Elapsed time already excludes pauses and applies the time scale, and covers skipped ticks.
        const delta = @max(elapsed - self.landed_elapsed, 0);
        const cpu_delta = if (self.prepared_tick == null) tick_delta else @max(elapsed - self.prepared_elapsed, 0);
        var context = extensions.PrepareContext{
            .device = device,
            .recorder = recorder,
            .tick = tick,
            .delta_seconds = @floatCast(delta),
            .cpu_delta_seconds = @floatCast(cpu_delta),
            .elapsed_seconds = elapsed,
            .device_generation = self.device_generation,
            .release = &self.release,
            .lanes = self.publishedLanes(),
        };
        for (self.extensions.prepare_steps.items.items) |step| {
            const mark = recorder.mark();
            const failure: ?anyerror = blk: {
                step.run(step.ctx, &context) catch |err| break :blk err;
                if (recorder.open_render_pass or recorder.open_compute_pass) break :blk error.RenderHookPassLeftOpen;
                break :blk null;
            };
            if (failure) |err| {
                recorder.rollbackTo(mark);
                if (step.failure == .abort_frame) return err;
                self.extensions.failures.report(step.owner_id, step.name, err);
            }
        }
        self.prepared_tick = tick;
        self.prepared_generation = self.device_generation;
        self.prepared_elapsed = elapsed;
        self.prepared_pending = true;
        self.prepared_lost = false;
    }

    /// Records the fence of the deferred release queue after every view was recorded.
    pub fn endDeviceFrame(self: *PrismService, device: graphics.gpu.GpuDevice, recorder: *graphics.gpu.CommandRecorder) void {
        self.release.recordFence(device, recorder);
    }

    /// Reports whether the recorded frame reached the GPU. A lost preparation is recorded again, and its time is part of
    /// the next `PrepareContext.delta_seconds`.
    pub fn deviceFrameResult(self: *PrismService, submitted: bool) void {
        self.release.frameResult(submitted);
        if (self.prepared_pending) {
            if (submitted) self.landed_elapsed = self.prepared_elapsed else self.prepared_lost = true;
        }
        self.prepared_pending = false;
    }

    /// Records the draw items of `phase` into the scene attachments of `context`. Records nothing when
    /// no provider queued an item.
    pub fn recordPhase(self: *PrismService, phase: draw_phase.RenderPhase, context: *extensions.RenderExtensionContext) !void {
        self.phase_stats[@backingInt(phase)] = .{};
        if (self.extensions.draw_providers.items.items.len == 0) return;
        try self.extensions.collectDraws(phase, context, &self.collector);
        if (self.collector.count() == 0) return;
        try self.recordCollected(phase, context, 0, self.collector.count());
    }

    /// Collects and sorts transparent plugin items without recording them.
    /// The sorted collector stays valid until the next collect or `recordPhase`.
    pub fn prepareTransparent(self: *PrismService, context: *extensions.RenderExtensionContext) !usize {
        self.phase_stats[@backingInt(draw_phase.RenderPhase.transparent)] = .{};
        if (self.extensions.draw_providers.items.items.len == 0) {
            self.collector.reset();
            return 0;
        }
        try self.extensions.collectDraws(.transparent, context, &self.collector);
        return self.collector.count();
    }

    /// Camera-forward depth of the prepared transparent item at `index`.
    pub fn transparentDepth(self: *const PrismService, index: usize, context: *const extensions.RenderExtensionContext) f32 {
        return self.collector.sortedDepth(index, context.view.camera_position, context.view.camera_forward);
    }

    /// Records prepared transparent items in `[start, end)` in their own pass.
    pub fn recordTransparentSlice(self: *PrismService, context: *extensions.RenderExtensionContext, start: usize, end: usize) !void {
        if (end <= start) return;
        try self.recordCollected(.transparent, context, start, end);
    }

    fn recordCollected(self: *PrismService, phase: draw_phase.RenderPhase, context: *extensions.RenderExtensionContext, start: usize, end: usize) !void {
        const recorder = context.frame.recorder;
        const colors = [_]graphics.gpu.ColorAttachment{try context.hdrColorAttachment()};
        var depth: graphics.gpu.DepthAttachment = .{ .view = context.depth orelse return error.MissingExtensionResource, .depth_load = .load };
        depth.read_only = phase == .transparent;
        try recorder.beginRenderPass(.{ .label = if (phase == .transparent) "extension transparent" else "extension opaque", .color_attachments = &colors, .depth = depth });
        const stats = try self.collector.recordRange(recorder, start, end);
        const slot = &self.phase_stats[@backingInt(phase)];
        slot.items += stats.items;
        slot.draws += stats.draws;
        slot.pipeline_binds += stats.pipeline_binds;
        try recorder.endRenderPass();
    }

    /// Drops everything tied to `device` while it is still valid, then starts a new device generation.
    /// Called by the renderer when the device is replaced or the renderer is torn down.
    pub fn releaseDevice(self: *PrismService, device: graphics.gpu.GpuDevice) void {
        device.poll(true);
        for (self.extensions.device_release_handlers.items.items) |handler| handler.release(handler.ctx, device);
        self.shaders.releaseDevice(&self.release);
        self.release.flush();
        self.release.live = false;
        self.device_generation += 1;
    }

    /// Destroys `view_id` with its temporal history and tells every plugin to release what it kept for the view.
    /// Returns false when the view does not exist.
    pub fn destroyView(self: *PrismService, view_id: RenderViewId) bool {
        if (self.views.getView(view_id) == null) return false;
        for (self.extensions.view_release_handlers.items.items) |handler| handler.release(handler.ctx, view_id, &self.release);
        self.history.removeView(view_id);
        return self.views.destroyView(view_id);
    }

    /// Compiles `graph` and executes its schedule for `view_id` through the active backend.
    pub fn executeGraphForView(self: *PrismService, view_id: RenderViewId, graph: *const PassGraph) !void {
        var execution = try self.beginGraphForView(view_id, graph);
        defer execution.deinit();
        for (execution.schedule.order) |pass_idx| {
            try execution.executePass(graph.passes.items[pass_idx].kind);
        }
        try execution.finish();
    }

    /// Marks `completed_epoch` as finished on the GPU and reclaims eligible retired resources.
    pub fn notifyFrameCompleted(self: *PrismService, completed_epoch: u64) usize {
        if (completed_epoch > self.completed_epoch) {
            self.completed_epoch = completed_epoch;
        }
        return self.retirement.reclaim(self.completed_epoch);
    }
};

/// A compiled pass schedule consumed in order while a renderer records the corresponding GPU commands.
pub const GraphExecution = struct {
    service: *PrismService,
    view_id: RenderViewId,
    graph: *const PassGraph,
    schedule: pass_graph.CompiledSchedule,
    epoch: u64,
    next_pass: usize = 0,
    finished: bool = false,

    /// Dispatches a backend event without a renderer handler. Use `dispatchPass` for GPU command recording.
    pub fn executePass(self: *GraphExecution, kind: PassKind) !void {
        _ = try self.dispatchPass(kind, .{ .record = noopPassHandler });
    }

    /// Returns the next scheduled pass kind, or null after the compiled schedule has been consumed.
    pub fn nextPassKind(self: *const GraphExecution) ?PassKind {
        if (self.finished or self.next_pass >= self.schedule.order.len) return null;
        return self.graph.passes.items[self.schedule.order[self.next_pass]].kind;
    }

    /// Dispatches the next compiled pass without requiring the caller to choose its kind.
    pub fn dispatchNext(self: *GraphExecution, handler: PassExecutionHandler) !PassDispatchResult {
        const kind = self.nextPassKind() orelse return error.GraphScheduleExhausted;
        return self.dispatchPass(kind, handler);
    }

    /// Records the next scheduled pass with its handler, applying the pass failure policy if recording fails.
    pub fn dispatchPass(self: *GraphExecution, kind: PassKind, handler: PassExecutionHandler) !PassDispatchResult {
        if (self.finished) return error.GraphAlreadyFinished;
        if (self.next_pass >= self.schedule.order.len) return error.GraphScheduleExhausted;
        const pass = self.graph.passes.items[self.schedule.order[self.next_pass]];
        if (pass.kind != kind) return error.UnexpectedPassKind;

        var result: PassDispatchResult = .recorded;
        handler.record(handler.ctx, self.view_id, pass) catch |record_error| {
            switch (pass.failure_policy) {
                .abort_frame => return record_error,
                .skip_pass => result = .skipped,
                .fallback => {
                    const fallback = handler.fallback orelse return error.MissingPassFallbackHandler;
                    try fallback(handler.ctx, self.view_id, pass);
                    result = .fallback_recorded;
                },
            }
        };

        if (result != .skipped) {
            if (self.service.backend) |backend| try backend.execute_pass(backend.ctx, self.view_id, pass);
        }
        self.next_pass += 1;
        return result;
    }

    /// Completes the schedule and commits the view's temporal frame state.
    pub fn finish(self: *GraphExecution) !void {
        if (self.finished) return error.GraphAlreadyFinished;
        if (self.next_pass != self.schedule.order.len) return error.IncompleteGraphSchedule;
        if (self.service.backend) |backend| try backend.end_frame(backend.ctx, self.epoch);
        const view = self.service.views.getView(self.view_id) orelse return error.InvalidRenderView;
        view.frame_index += 1;
        view.history_valid = true;
        self.finished = true;
    }

    /// Releases schedule storage and invalidates view history if execution was abandoned.
    pub fn deinit(self: *GraphExecution) void {
        if (!self.finished) {
            if (self.service.backend) |backend| backend.end_frame(backend.ctx, self.epoch) catch {};
            if (self.service.views.getView(self.view_id)) |view| view.history_valid = false;
            self.finished = true;
        }
        self.schedule.deinit();
    }
};

fn noopPassHandler(_: ?*anyopaque, _: RenderViewId, _: PassDesc) anyerror!void {}

/// Registers a render hook under the stable ID of the plugin currently building in `app`.
/// The owner cleanup is attached to the app lifecycle, so the hook is revoked on rollback or stop, together with the
/// passes and extractors the plugin registered in the attached graph.
pub fn registerPluginHook(app: *engine.App, hook: RenderExtensionHook) !void {
    const owner_id = try app.requirePluginRegistrationOwner();
    const service = app.resources.get(PrismService) orelse return error.PrismNotRegistered;
    var owned = hook;
    owned.owner_id = owner_id;
    try service.extensions.registerHook(owned);
    errdefer _ = service.extensions.unregisterHook(hook.id);
    // The App is the context, so the cleanup can find the service and log through the app diagnostics.
    try app.registerPluginCleanup(app, cleanupPluginHooks);
}

/// One plugin GPU pass: a `RenderGraph` node plus the callback that records it. The graph's compiled
/// order, including `after`, `before` and resource reads and writes, is the order of execution in the frame.
pub const PluginGpuPassDescriptor = struct {
    name: []const u8,
    /// Shorthand placement between the built-in passes around one stage. Null places the pass only by
    /// `after`, `before` and its resources.
    point: ?RenderHookPoint = null,
    /// Passes that must run first: built-in names (for example "Forward+") or earlier plugin passes.
    after: []const []const u8 = &.{},
    /// Passes that must run later.
    before: []const []const u8 = &.{},
    /// Named render graph resources this pass reads.
    inputs: []const []const u8 = &.{},
    /// Named render graph resources this pass writes.
    outputs: []const []const u8 = &.{},
    accesses: []const ExtensionResourceAccess = &.{},
    failure: extensions.RenderHookFailurePolicy = .abort_frame,
    ctx: ?*anyopaque = null,
    execute: extensions.RenderHookFn,
};

const GpuPassAnchors = struct {
    after: []const u8,
    before: ?[]const u8,
};

fn anchorsForGpuPass(point: RenderHookPoint) GpuPassAnchors {
    return switch (point) {
        .before_opaque => .{ .after = "Sky", .before = "Forward+" },
        .after_opaque => .{ .after = "Volumetric", .before = "Temporal Resolve" },
        .before_bloom => .{ .after = "Auto Exposure", .before = "Bloom" },
        .before_tonemap => .{ .after = "Bloom", .before = "PostFX" },
        .after_tonemap => .{ .after = "PostFX", .before = null },
    };
}

/// The graph validates and orders plugin passes; `gpu_passes.Registry` records them.
fn graphOrderOnly(_: ?*anyopaque, _: *const extract.ExtractRegistry) anyerror!void {}

/// Adds a GPU pass to the owner-scoped render graph. Call it from a plugin build hook. On error neither
/// the graph node nor the callback is kept. Errors: `PrismNotRegistered`, `PassGraphNotAttached`,
/// `DuplicateGpuPass` and every `RenderGraph.registerPass` error.
pub fn registerPluginGpuPass(app: *engine.App, desc: PluginGpuPassDescriptor) !void {
    const owner_id = try app.requirePluginRegistrationOwner();
    const service = app.resources.get(PrismService) orelse return error.PrismNotRegistered;
    if (service.extensions.passes == null) return error.PassGraphNotAttached;

    var after: std.ArrayList([]const u8) = .empty;
    defer after.deinit(app.allocator);
    var before: std.ArrayList([]const u8) = .empty;
    defer before.deinit(app.allocator);
    try after.appendSlice(app.allocator, desc.after);
    try before.appendSlice(app.allocator, desc.before);
    if (desc.point) |point| {
        const anchors = anchorsForGpuPass(point);
        try after.append(app.allocator, anchors.after);
        if (anchors.before) |name| try before.append(app.allocator, name);
    }

    try app.registerPluginCleanup(app, cleanupPluginHooks);
    try service.extensions.gpu.register(app.allocator, .{
        .name = desc.name,
        .owner_id = owner_id,
        .accesses = desc.accesses,
        .failure = desc.failure,
        .ctx = desc.ctx,
        .execute = desc.execute,
    });
    errdefer _ = service.extensions.gpu.unregister(app.allocator, desc.name);
    try service.extensions.registerPass(.{
        .name = desc.name,
        .owner_id = owner_id,
        .scope = .view,
        .after = after.items,
        .before = before.items,
        .inputs = desc.inputs,
        .outputs = desc.outputs,
        .failure = if (desc.failure == .skip_pass) .skip_pass else .abort_frame,
        .execute = graphOrderOnly,
    });
}

fn pluginService(app: *engine.App) !struct { service: *PrismService, owner_id: u64 } {
    const owner_id = try app.requirePluginRegistrationOwner();
    const service = app.resources.get(PrismService) orelse return error.PrismNotRegistered;
    try app.registerPluginCleanup(app, cleanupPluginHooks);
    return .{ .service = service, .owner_id = owner_id };
}

/// Adds a per-tick preparation step owned by the plugin being built.
pub fn registerPluginPrepare(app: *engine.App, step: PrepareStep) !void {
    const plugin = try pluginService(app);
    var owned = step;
    owned.owner_id = plugin.owner_id;
    try plugin.service.extensions.addPrepareStep(owned);
}

/// Adds a draw provider owned by the plugin being built.
pub fn registerPluginDrawProvider(app: *engine.App, provider: DrawProvider) !void {
    const plugin = try pluginService(app);
    var owned = provider;
    owned.owner_id = plugin.owner_id;
    try plugin.service.extensions.addDrawProvider(owned);
}

/// Adds a device release handler owned by the plugin being built.
pub fn registerPluginDeviceRelease(app: *engine.App, handler: DeviceReleaseHandler) !void {
    const plugin = try pluginService(app);
    var owned = handler;
    owned.owner_id = plugin.owner_id;
    try plugin.service.extensions.addDeviceReleaseHandler(owned);
}

/// Adds a view release handler owned by the plugin being built. Register one when the plugin keeps objects per view.
pub fn registerPluginViewRelease(app: *engine.App, handler: ViewReleaseHandler) !void {
    const plugin = try pluginService(app);
    var owned = handler;
    owned.owner_id = plugin.owner_id;
    try plugin.service.extensions.addViewReleaseHandler(owned);
}

/// Registers WGSL under a stable name owned by the plugin being built. Names are global; prefix them
/// with the plugin id.
pub fn registerPluginShader(app: *engine.App, name: []const u8, wgsl: []const u8) !void {
    const plugin = try pluginService(app);
    try plugin.service.shaders.register(plugin.owner_id, name, wgsl);
}

/// Declares a named, owner-scoped logical render resource for external GPU
/// passes. Device buffers/textures are allocated separately through \`GpuDevice\`
/// or an extension resource scope; this declares only dependency ownership.
pub fn registerPluginRenderResource(app: *engine.App, descriptor: render_resources.ResourceDesc) !void {
    const owner_id = try app.requirePluginRegistrationOwner();
    if (descriptor.kind != .transient) return error.InvalidPluginResourceKind;
    const service = app.resources.get(PrismService) orelse return error.PrismNotRegistered;
    const graph = service.extensions.passes orelse return error.PassGraphNotAttached;
    var owned = descriptor;
    owned.owner_id = owner_id;
    try graph.declareResource(owned);
    errdefer _ = graph.resources.removeName(owned.name);
    try app.registerPluginCleanup(app, cleanupPluginHooks);
}

/// Plugin cleanup: removes the hooks of `owner_id`, then runs the graph teardown of the owner through
/// `extensions.teardownGraph`. It never refuses. Nodes that other passes still read stay as orphans, and the cleanup logs
/// them as a warning. The built-in passes (owner 0) are never removed. `context` is the App that owns the `PrismService`.
fn cleanupPluginHooks(context: *anyopaque, owner_id: u64) void {
    const app: *engine.App = @ptrCast(@alignCast(context));
    const service = app.resources.get(PrismService) orelse return;
    _ = service.extensions.unregisterByOwner(owner_id);
    _ = service.shaders.unregisterByOwner(owner_id, &service.release);
    const graph = service.extensions.passes orelse return;
    extensions.teardownGraph(graph, owner_id, &app.diagnostics);
}

/// Static resource-access tables for `buildDefaultForwardPlusGraph`.
const SHADOW_ACC = [_]pass_graph.PassResourceAccess{.{ .resource = 0, .usage = .write, .load_op = .clear }};
const LOCAL_SHADOW_ACC = [_]pass_graph.PassResourceAccess{.{ .resource = 7, .usage = .write, .load_op = .clear }};
const SSAO_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 1, .usage = .write, .load_op = .clear },
    .{ .resource = 2, .usage = .write, .load_op = .clear },
};
const FWD_ACC_WITH_SHADOW_SSAO = [_]pass_graph.PassResourceAccess{
    .{ .resource = 0, .usage = .read },
    .{ .resource = 7, .usage = .read },
    .{ .resource = 8, .usage = .read },
    .{ .resource = 2, .usage = .read },
    .{ .resource = 3, .usage = .read_write },
    .{ .resource = 9, .usage = .write, .load_op = .clear },
};
const FWD_ACC_NO_AUX = [_]pass_graph.PassResourceAccess{
    .{ .resource = 0, .usage = .read },
    .{ .resource = 7, .usage = .read },
    .{ .resource = 8, .usage = .read },
    .{ .resource = 3, .usage = .read_write },
    .{ .resource = 1, .usage = .write, .load_op = .clear },
    .{ .resource = 9, .usage = .write, .load_op = .clear },
};
const DYNAMIC_GI_ACC = [_]pass_graph.PassResourceAccess{.{ .resource = 8, .usage = .write, .load_op = .clear }};
const SKY_ACC = [_]pass_graph.PassResourceAccess{.{ .resource = 3, .usage = .write, .load_op = .clear }};
const VOL_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read_write },
};
const TAA_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 1, .usage = .read },
    .{ .resource = 3, .usage = .read_write },
    .{ .resource = 9, .usage = .read },
    .{ .resource = 10, .usage = .read_write },
    .{ .resource = 11, .usage = .read_write },
};
const MOTION_BLUR_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read_write },
    .{ .resource = 1, .usage = .read },
    .{ .resource = 9, .usage = .read },
};
const DEPTH_OF_FIELD_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read_write },
    .{ .resource = 1, .usage = .read },
};
const SCREEN_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read_write },
};
const EXPOSURE_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read },
    .{ .resource = 6, .usage = .write, .load_op = .clear },
};
const BLOOM_ACC = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read },
    .{ .resource = 4, .usage = .write, .load_op = .clear },
};
const POSTFX_ACC_BLOOM = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read },
    .{ .resource = 4, .usage = .read },
    .{ .resource = 6, .usage = .read },
    .{ .resource = 5, .usage = .write, .load_op = .dont_care },
};
const POSTFX_ACC_NO_BLOOM = [_]pass_graph.PassResourceAccess{
    .{ .resource = 3, .usage = .read },
    .{ .resource = 6, .usage = .read },
    .{ .resource = 5, .usage = .write, .load_op = .dont_care },
};

/// Builds the canonical Prism Forward+ pass graph, with optional temporal resolve before exposure and post effects.
pub fn buildDefaultForwardPlusGraph(allocator: std.mem.Allocator, opts: ForwardPlusGraphOptions) !PassGraph {
    var g = PassGraph.init(allocator);
    errdefer g.deinit();

    _ = try g.declareResource(.{ .name = "shadow_atlas", .external_initial_state = !opts.enable_shadows });
    _ = try g.declareResource(.{ .name = "depth_prepass" });
    _ = try g.declareResource(.{ .name = "ssao_blur", .external_initial_state = !opts.enable_ssao });
    _ = try g.declareResource(.{ .name = "hdr_color" });
    _ = try g.declareResource(.{ .name = "bloom_mip0", .external_initial_state = !opts.enable_bloom });
    _ = try g.declareResource(.{ .name = "swapchain_color" });
    _ = try g.declareResource(.{ .name = "exposure", .external_initial_state = !opts.enable_auto_exposure });
    _ = try g.declareResource(.{ .name = "local_shadow_atlas", .external_initial_state = !opts.enable_local_shadows });
    _ = try g.declareResource(.{ .name = "dynamic_gi", .external_initial_state = !opts.enable_dynamic_gi });
    _ = try g.declareResource(.{ .name = "motion_vectors" });
    _ = try g.declareResource(.{ .name = "taa_color_history", .persistent = true, .external_initial_state = true });
    _ = try g.declareResource(.{ .name = "taa_depth_history", .persistent = true, .external_initial_state = true });

    _ = try g.addPass(.{ .name = "Shadow", .kind = .shadows, .scope = .light, .enabled = opts.enable_shadows, .accesses = &SHADOW_ACC });
    _ = try g.addPass(.{ .name = "Local Shadows", .kind = .local_shadows, .scope = .light, .enabled = opts.enable_local_shadows, .accesses = &LOCAL_SHADOW_ACC });
    _ = try g.addPass(.{ .name = "Dynamic GI", .kind = .dynamic_gi, .scope = .view, .enabled = opts.enable_dynamic_gi, .accesses = &DYNAMIC_GI_ACC });
    _ = try g.addPass(.{ .name = "SSAO", .kind = .depth_ssao, .scope = .view, .enabled = opts.enable_ssao, .accesses = &SSAO_ACC });
    _ = try g.addPass(.{ .name = "Sky", .kind = .sky, .scope = .view, .accesses = &SKY_ACC });
    _ = try g.addPass(.{
        .name = "Forward+",
        .kind = .opaque_lighting,
        .scope = .view,
        .enabled = true,
        .accesses = if (opts.enable_shadows or opts.enable_ssao) &FWD_ACC_WITH_SHADOW_SSAO else &FWD_ACC_NO_AUX,
    });
    _ = try g.addPass(.{
        .name = "Screen Transport",
        .kind = .screen_transport,
        .scope = .view,
        .enabled = opts.enable_screen_transport,
        .accesses = &SCREEN_ACC,
    });
    _ = try g.addPass(.{ .name = "Volumetric", .kind = .volumetric, .scope = .view, .enabled = opts.enable_volumetric, .accesses = &VOL_ACC });
    _ = try g.addPass(.{ .name = "Temporal Resolve", .kind = .temporal_resolve, .scope = .view, .enabled = opts.enable_taa, .accesses = &TAA_ACC });
    _ = try g.addPass(.{ .name = "Motion Blur", .kind = .motion_blur, .scope = .view, .enabled = opts.enable_motion_blur, .accesses = &MOTION_BLUR_ACC });
    _ = try g.addPass(.{ .name = "Depth of Field", .kind = .depth_of_field, .scope = .view, .enabled = opts.enable_depth_of_field, .accesses = &DEPTH_OF_FIELD_ACC });
    _ = try g.addPass(.{
        .name = "Auto Exposure",
        .kind = .auto_exposure,
        .scope = .view,
        .enabled = opts.enable_auto_exposure,
        .accesses = &EXPOSURE_ACC,
    });
    _ = try g.addPass(.{ .name = "Bloom", .kind = .bloom, .scope = .view, .enabled = opts.enable_bloom, .accesses = &BLOOM_ACC });
    _ = try g.addPass(.{
        .name = "PostFX",
        .kind = .post_process,
        .scope = .view,
        .enabled = true,
        .accesses = if (opts.enable_bloom) &POSTFX_ACC_BLOOM else &POSTFX_ACC_NO_BLOOM,
    });

    return g;
}

/// Starts the service: registers the built-in passes on the pass graph of the render.extract schedule and attaches that
/// graph to the extension registry. The built-ins are owner 0 and stay for the life of the App (see `ExtensionRegistry`).
fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    // The passes read the lanes that render.extract publishes. An App that installed the schedule keeps its options;
    // otherwise the service installs the default automatic schedule here, so it always has a pass graph to attach to.
    if (!app.resources.contains(extract_schedule.ExtractState)) _ = try extract_schedule.install(app, .{});
    const extract_state = app.resources.get(extract_schedule.ExtractState).?;
    try pass_kinds.registerBuiltins(&extract_state.graph);
    var service = PrismService.init(app.allocator);
    var transferred = false;
    errdefer if (!transferred) service.deinit();
    try app.resources.insert(PrismService, service);
    transferred = true;
    const svc = app.resources.get(PrismService).?;
    svc.app = app;
    svc.extensions.failures.diagnostics = &app.diagnostics;
    svc.extensions.attachPasses(&extract_state.graph);
    if (app.resources.get(RenderViewSettings)) |settings| {
        svc.views.default_settings = settings.*;
    }
    try app.services.register(.{
        .capability = "engine.render.prism",
        .major_version = 1,
        .provider_id = "official.render.prism",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(PrismService),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(PrismService);
}

/// Returns the `official.render.prism` module descriptor. Starting the service needs the `render.extract` schedule.
/// Install it with `extract_schedule.install` before `App.initialize` to choose its execution. When the App has not
/// installed it, the service installs the default automatic schedule at start, and a later `install` then fails with
/// `ExtractScheduleAlreadyInstalled`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.render.prism",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.render.prism/1"},
            .required_capabilities = &.{},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
