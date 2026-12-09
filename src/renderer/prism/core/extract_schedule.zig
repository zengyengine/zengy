//! Render extraction on a named schedule (`src/renderer/prism/core/extract_schedule.zig`, A07.1).
//!
//! `install` registers the custom schedule `render.extract` with the A04 registry. It adds one typed system,
//! `render.extract.publish`, which runs `ExtractRegistry.extractFrame` on the world of the frame, and it stores the
//! `ExtractState` resource that owns the registry. An `automatic` schedule (the default) is placed after `update` in the
//! frame plan, so it runs once per frame through the existing executor. A `manual` schedule runs only through
//! `App.runSchedule`. The schedule never runs before the App is initialized or after it is shut down.
//!
//! Ordering: the scheduler orders systems only inside one schedule, so a user system that must be ordered against
//! the extraction is added to `render.extract` too. `registerExtractor` takes the user systems an extractor must run
//! after. Each such extractor adds a no-op gate system with those edges, and the publish system runs after every gate.
//! A user system that must see the lanes of its own frame runs after `publish_system_name`. A cycle between an
//! extractor and such a system fails `App.initialize` with `DependencyCycle`, and the App logs it under `render.extract`.
//!
//! Policy: under `fail_frame` a failing extractor makes the publish system return its error. The schedule fails,
//! nothing is published, the previous frame stays current, and the diagnostics log an error that names the extractor.
//! Under `keep_previous` the frame publishes and the diagnostics log a warning with the number of stale lanes. A frame
//! without stale lanes logs nothing.
//!
//! Ownership: the `ExtractState` resource owns the registry and its lanes, and frees them when the App deinitializes.
//! Extractor callbacks and their `ctx` are borrowed from the registrant and must stay valid until the extractor is
//! removed. An extractor registered from a plugin build is removed when that plugin is unloaded. Threading: the
//! schedule runs on the App's host thread like the other stages, so the registry needs no lock.

const std = @import("std");
const engine = @import("engine");
const extract = @import("extract.zig");

const App = engine.App;
const ScheduleId = engine.ScheduleId;
const SystemContext = engine.SystemContext;
const ResMut = engine.system_params.ResMut;
const ExtractRegistry = extract.ExtractRegistry;
const ExtractDescriptor = extract.ExtractDescriptor;

/// Name of the custom schedule that runs render extraction. It is not the `render_extract` stage.
pub const schedule_name = "render.extract";
/// Name of the typed system that publishes one frame. A user system orders itself against it by this name.
pub const publish_system_name = "render.extract.publish";
/// Diagnostics subsystem of the publish system's policy messages.
pub const diagnostics_subsystem = "render.extract";
/// System set that the publish system runs after. Every ordering gate and the anchor join it.
const gate_set = "render.extract.gates";
/// Gate that always exists, so the `after_sets` of the publish system resolves before any extractor has edges.
const anchor_gate_name = "render.extract.anchor";

/// Resource of the render extraction schedule. Owns the extractors of one App and their published lanes.
pub const ExtractState = struct {
    /// Owner-scoped extractors and their lanes. Read a published lane with `registry.lane(name)` from a system ordered
    /// after `publish_system_name`, so that the lane belongs to the frame that is running.
    registry: ExtractRegistry,
    /// Id of the `render.extract` schedule.
    schedule: ScheduleId,

    /// Frees the registry and every lane. Called when the resource is replaced or removed, and at App deinit.
    pub fn deinit(self: *ExtractState) void {
        self.registry.deinit();
    }
};

/// Options of `install`.
pub const InstallOptions = struct {
    /// `automatic` places the schedule after `update` in the frame plan. `manual` runs it only through `App.runSchedule`.
    execution: engine.ScheduleExecution = .automatic,
};

/// Names of the user systems of `schedule_name` that an extractor runs after. See `registerExtractor`.
pub const ExtractOrder = []const []const u8;

/// Registers `render.extract`, its publish system and the `ExtractState` resource on `app`. Call it once, from the
/// application and outside plugin hooks, so that the schedule and the resource share the App's lifetime. Returns the
/// schedule id. Errors: `ExtractScheduleAlreadyInstalled`, the App's schedule errors (`DuplicateSchedule`,
/// `InvalidAppState`, `ScheduleMutationDuringRun`, `PluginTeardownInProgress`) and `OutOfMemory`. On error the App keeps
/// no `render.extract` schedule.
pub fn install(app: *App, options: InstallOptions) !ScheduleId {
    if (app.resources.contains(ExtractState)) return error.ExtractScheduleAlreadyInstalled;
    const id = try app.registerSchedule(.{ .name = schedule_name, .execution = options.execution });
    errdefer app.removeSchedule(id) catch {};
    try app.addTypedSystemToSchedule(id, publishExtracts, .{ .name = publish_system_name, .after_sets = &.{gate_set} });
    try app.addSystemToSchedule(id, .{ .name = anchor_gate_name, .sets = &.{gate_set}, .run = noopGate });
    try app.resources.insert(ExtractState, .{ .registry = ExtractRegistry.init(app.allocator), .schedule = id });
    // Declared after the resource so that the errdefers unwind in order: the placement edge is never left behind.
    errdefer _ = app.resources.remove(ExtractState);
    if (options.execution == .automatic) try app.insertScheduleAfter(id, engine.scheduler.stageId(.update));
    return id;
}

/// Registers extractor `desc` in the extraction schedule of `app`. The extractor runs in the publish system of the
/// frame, after every name in `after`. Each name must be a system of `render.extract`; the edge is checked when the App
/// initializes, so an unknown name fails `initialize` with `UnknownSystemDependency`. An empty `after` keeps the
/// extractor free of system edges. The edges are checked when the schedule is next built: at `initialize`, or at the
/// next frame for an extractor registered later. An unknown name then fails with `UnknownSystemDependency`, and a
/// cycle with `DependencyCycle`. Owner: inside a plugin hook the active plugin, which replaces `desc.owner_id`, and the
/// extractor is unregistered when that plugin unloads. Outside plugin hooks `desc.owner_id` is kept. Errors: `ExtractScheduleNotInstalled`, `InvalidExtractorName`, `DuplicateExtractor`,
/// `OutOfMemory`, and `PluginRegistrationClosed` while the owning plugin is tearing down. On error nothing is registered.
pub fn registerExtractor(app: *App, desc: ExtractDescriptor, after: ExtractOrder) !void {
    const state = app.resources.get(ExtractState) orelse return error.ExtractScheduleNotInstalled;
    var owned = desc;
    if (app.requirePluginRegistrationOwner()) |plugin_owner| {
        // Inside a plugin hook the plugin owns the extractor, as with `prism.registerPluginHook`.
        owned.owner_id = plugin_owner;
        try app.registerPluginCleanup(app, unregisterPluginOwner);
    } else |err| switch (err) {
        error.NotBuildingPlugin => {},
        else => return err,
    }
    try state.registry.register(owned);
    errdefer _ = state.registry.unregisterName(owned.name);
    if (after.len == 0) return;
    const gate_name = try std.fmt.allocPrint(app.allocator, "{s}.after.{s}", .{ schedule_name, owned.name });
    defer app.allocator.free(gate_name);
    try app.addSystemToSchedule(state.schedule, .{
        .name = gate_name,
        .sets = &.{gate_set},
        .after = after,
        .owner_id = owned.owner_id,
        .run = noopGate,
    });
}

/// Typed publish system. Extracts every registered extractor from `ctx.world` and publishes the frame in one step.
/// Under `fail_frame` it returns the extractor's error after logging it; under `keep_previous` it logs the stale count.
fn publishExtracts(ctx: *SystemContext, state: ResMut(ExtractState)) anyerror!void {
    const registry = &state.get().registry;
    const report = registry.extractFrame(ctx.world) catch |err| {
        var buffer: [512]u8 = undefined;
        const message: []const u8 = if (registry.last_failure) |name|
            std.fmt.bufPrint(&buffer, "extractor '{s}' failed: {s}; frame not published", .{ name, @errorName(err) }) catch "extractor failed; frame not published"
        else
            std.fmt.bufPrint(&buffer, "frame not published: {s}", .{@errorName(err)}) catch "frame not published";
        ctx.diagnostics.log(.err, diagnostics_subsystem, message) catch {};
        return err;
    };
    if (report.stale_lanes > 0) {
        var buffer: [128]u8 = undefined;
        const message: []const u8 = std.fmt.bufPrint(&buffer, "published epoch {d} with {d} stale lane(s)", .{ report.epoch, report.stale_lanes }) catch "published with stale lanes";
        ctx.diagnostics.log(.warn, diagnostics_subsystem, message) catch {};
    }
}

/// Body of ordering gates and the anchor. It does nothing; the gate only carries its ordering edges.
fn noopGate(ctx: *SystemContext) anyerror!void {
    _ = ctx;
}

/// Plugin cleanup: unregisters the extractors of `owner_id`. `context` is the App that owns the `ExtractState`.
fn unregisterPluginOwner(context: *anyopaque, owner_id: u64) void {
    const app: *App = @ptrCast(@alignCast(context));
    const state = app.resources.get(ExtractState) orelse return;
    _ = state.registry.unregisterOwner(owner_id);
}
