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
        };
    }

    /// Flushes remaining retired resources and releases service storage.
    pub fn deinit(self: *PrismService) void {
        for (self.schedule_cache.items) |*entry| entry.schedule.deinit();
        self.schedule_cache.deinit(self.allocator);
        _ = self.retirement.flushAll();
        self.retirement.deinit();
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
    errdefer _ = service.extensions.unregisterByOwner(owner_id);
    // The App is the context, so the cleanup can find the service and log through the app diagnostics.
    try app.registerPluginCleanup(app, cleanupPluginHooks);
}

/// One plugin-controlled GPU pass with both a *logical* RenderGraph descriptor
/// and a real command-recording callback. The stage supplies a built-in ordering
/// boundary and the registered hook handles live GPU execution.
///
/// The logical graph currently validates resources/order and owns the pass;
/// the GPU backend executes via the Prism hook at \`point\`. This adapter does
/// not claim arbitrary insertion inside a built-in PBR pass.
pub const PluginGpuPassDescriptor = struct {
    name: []const u8,
    point: RenderHookPoint,
    priority: i32 = 0,
    /// Earlier extension passes, registered through \`registerPluginGpuPass\`.
    after: []const []const u8 = &.{},
    /// Named render graph resource dependencies, including imported resources.
    inputs: []const []const u8 = &.{},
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

fn noGpuGraphCallback(_: ?*anyopaque, _: *const extract.ExtractRegistry) anyerror!void {}

/// Adds a GPU pass to the owner-scoped logical graph and the real PBR hook
/// recorder. Hook registration is performed first so plugin rollback removes
/// both registrations if graph validation fails. This API must be invoked
/// during a Zig plugin's build hook (not outside the App plugin lifecycle).
pub fn registerPluginGpuPass(app: *engine.App, desc: PluginGpuPassDescriptor) !void {
    const owner_id = try app.requirePluginRegistrationOwner();
    const service = app.resources.get(PrismService) orelse return error.PrismNotRegistered;
    if (service.extensions.passes == null) return error.PassGraphNotAttached;

    const anchors = anchorsForGpuPass(desc.point);
    const after = try app.allocator.alloc([]const u8, desc.after.len + 1);
    defer app.allocator.free(after);
    after[0] = anchors.after;
    @memcpy(after[1..], desc.after);
    const before_entry = [_][]const u8{anchors.before orelse ""};
    const before: []const []const u8 = if (anchors.before != null) &before_entry else &.{};

    // Register the hook first, then validate the graph. An error on either
    // path must leave this individual compound operation unchanged, even
    // when a caller catches the error and continues building their plugin.
    try registerPluginHook(app, .{
        .id = desc.name,
        .owner_id = owner_id,
        .point = desc.point,
        .priority = desc.priority,
        .after = desc.after,
        .accesses = desc.accesses,
        .failure = desc.failure,
        .ctx = desc.ctx,
        .execute = desc.execute,
    });
    errdefer _ = service.extensions.unregisterHook(desc.name);
    try service.extensions.registerPass(.{
        .name = desc.name,
        .owner_id = owner_id,
        .scope = .view,
        .after = after,
        .before = before,
        .inputs = desc.inputs,
        .outputs = desc.outputs,
        .failure = if (desc.failure == .skip_pass) .skip_pass else .abort_frame,
        .execute = noGpuGraphCallback,
    });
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
