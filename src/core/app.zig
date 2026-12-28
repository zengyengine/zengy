//! Core Application Lifecycle Coordinator (`core/app`).
//!
//! `App` owns the root engine subsystems: `World`, `Scheduler`, `CommandBuffer`,
//! `EventBus`, `ResourceRegistry`, `ServiceRegistry`, `ModuleRegistry`, `TypeRegistry`,
//! `Diagnostics`, and the optional C ABI `PluginHost`.
//!
//! Lifecycle states:
//! `created -> configured -> initialized -> running -> stopping -> stopped`
//!
//! Responsibilities:
//! - Resolves and builds registered modules in topological order.
//! - Rolls back already-initialized modules in reverse order if startup fails.
//! - Drives the headless simulation loop (`run`, `tick`) or delegates stepping to an external loop.
//! - Stops modules before unloading dynamic native providers so borrowed services remain valid.

const std = @import("std");
const world_mod = @import("world.zig");
const scheduler_mod = @import("scheduler.zig");
const system_params_mod = @import("system_params.zig");
const schedule_inspect_mod = @import("schedule_inspect.zig");
const messages_mod = @import("messages.zig");
const commands_mod = @import("commands.zig");
const events_mod = @import("events.zig");
const observers_mod = @import("observers.zig");
const resources_mod = @import("resources.zig");
const service_mod = @import("service_registry.zig");
const module_mod = @import("module_registry.zig");
const introspection_mod = @import("introspection.zig");
const reflection_mod = @import("reflection.zig");
const diagnostics_mod = @import("diagnostics.zig");
const metrics_mod = @import("metrics.zig");
const sub_app_mod = @import("sub_app.zig");
const time_mod = @import("time.zig");
const abi_mod = @import("abi.zig");

/// Explicit lifecycle state machine for an `App` instance.
pub const AppState = enum {
    created,
    configured,
    initializing,
    initialized,
    running,
    stopping,
    stopped,
};

fn validateFrameDelta(frame_dt: f64) error{InvalidDeltaTime}!void {
    // Diagnostics store nanoseconds in u64, so reject inputs that cannot be represented before
    // initialization, clocks, or scheduler state can change.
    if (!std.math.isFinite(frame_dt) or frame_dt < 0.0 or frame_dt >= 18_446_744_073.0) return error.InvalidDeltaTime;
    if (!std.math.isFinite(@as(f32, @floatCast(frame_dt)))) return error.InvalidDeltaTime;
}

fn validateFixedDelta(fixed_dt: f64) error{InvalidFixedTimestep}!void {
    if (!std.math.isFinite(fixed_dt) or fixed_dt <= 0.0 or !std.math.isFinite(@as(f32, @floatCast(fixed_dt)))) {
        return error.InvalidFixedTimestep;
    }
}

/// Configuration parameters for `App.init`.
pub const AppConfig = struct {
    /// Fixed timestep duration in seconds for the `.fixed_update` stage.
    fixed_dt: f64 = 1.0 / 60.0,
    /// Maximum number of fixed-update steps executed per frame to prevent spiral-of-death.
    max_fixed_steps: u32 = 8,
    /// Optional frame limit for headless runs and deterministic tests (`null` = run until `quit()`).
    max_frames: ?u64 = null,
    /// Maximum number of queued events before applying `event_overflow_policy`.
    event_queue_capacity: usize = 1024,
    /// Strategy used when `EventBus` reaches `event_queue_capacity`.
    event_overflow_policy: events_mod.OverflowPolicy = .drop_newest,
    /// Maximum number of log records retained in the `Diagnostics` ring buffer.
    log_capacity: usize = 256,
    /// Minimum wall-clock duration of a `runRealtime` frame in nanoseconds. The loop sleeps for the
    /// remainder so it does not spin a CPU core; `0` disables pacing (e.g. when vsync paces frames).
    min_frame_ns: u64 = 0,
    /// Opt-in parallel scheduler execution for `.worker`/`.any` systems.
    enable_parallel: bool = false,
    /// Optional worker limit when `enable_parallel` is true (`null` uses default CPU-scaled limit).
    parallel_threads: ?usize = null,
    /// Maximum inline event-buffer storage of the systems that run at once. A batch that needs more is split into
    /// smaller parallel groups. A system needs twice `event_queue_capacity` slots, about 0.5 MiB at the default
    /// capacity; when two systems do not fit (from about 16,000 slots with the default budget) execution is serial, so
    /// raise the budget together with a very large queue. Dynamically allocated event payload bytes are excluded.
    parallel_event_buffer_budget_bytes: usize = scheduler_mod.Scheduler.default_parallel_event_buffer_budget_bytes,
    /// Decides whether a system error stops the frame; null stops it (see `scheduler.SystemErrorHandler`).
    system_error_handler: ?scheduler_mod.SystemErrorHandler = null,
    /// Test aid: runs systems that no constraint orders in a random order drawn from this seed. Null keeps registration
    /// order. See `Scheduler.setOrderSeed`.
    system_order_seed: ?u64 = null,
};

/// Options for `App.runSchedule`.
pub const ScheduleRunOptions = struct {
    /// Delta time in seconds, reported to the schedule's systems through `SystemContext.deltaSeconds`.
    /// Must be finite and non-negative.
    delta_seconds: f64 = 1.0 / 60.0,
};

const PluginCleanup = struct {
    owner_id: u64,
    context: *anyopaque,
    callback: *const fn (*anyopaque, u64) void,

    fn run(self: PluginCleanup) void {
        self.callback(self.context, self.owner_id);
    }
};

/// Work that must change the world or resources from outside the schedule, such as edits that arrived from a tool.
pub const FrameBoundaryHook = struct {
    /// The hook is removed with this owner. Zero is the application.
    owner_id: u64 = 0,
    context: *anyopaque,
    /// Runs on the app's thread at the start of `tick` and `tickFixed`, before any system. Systems are not executing,
    /// so the world may be changed directly. It must not tick or shut down the app.
    run: *const fn (context: *anyopaque, app: *App) void,
};

const PluginRegistration = struct {
    id: []const u8,
    remove_config: *const fn (*App) void,
};

const OwnedSystemDescriptor = struct {
    allocator: std.mem.Allocator,
    descriptor: scheduler_mod.SystemDescriptor,

    fn clone(allocator: std.mem.Allocator, source: scheduler_mod.SystemDescriptor) !OwnedSystemDescriptor {
        const name = try allocator.dupe(u8, source.name);
        errdefer allocator.free(name);
        const sets = try cloneStringList(allocator, source.sets);
        errdefer freeStringList(allocator, sets);
        const after_sets = try cloneStringList(allocator, source.after_sets);
        errdefer freeStringList(allocator, after_sets);
        const before_sets = try cloneStringList(allocator, source.before_sets);
        errdefer freeStringList(allocator, before_sets);
        const weak_after_sets = try cloneStringList(allocator, source.weak_after_sets);
        errdefer freeStringList(allocator, weak_after_sets);
        const weak_before_sets = try cloneStringList(allocator, source.weak_before_sets);
        errdefer freeStringList(allocator, weak_before_sets);
        const reads = try cloneStringList(allocator, source.reads);
        errdefer freeStringList(allocator, reads);
        const writes = try cloneStringList(allocator, source.writes);
        errdefer freeStringList(allocator, writes);
        const before = try cloneStringList(allocator, source.before);
        errdefer freeStringList(allocator, before);
        const after = try cloneStringList(allocator, source.after);
        var descriptor = source;
        descriptor.name = name;
        descriptor.sets = sets;
        descriptor.after_sets = after_sets;
        descriptor.before_sets = before_sets;
        descriptor.weak_after_sets = weak_after_sets;
        descriptor.weak_before_sets = weak_before_sets;
        descriptor.reads = reads;
        descriptor.writes = writes;
        descriptor.before = before;
        descriptor.after = after;
        return .{ .allocator = allocator, .descriptor = descriptor };
    }

    fn deinit(self: *OwnedSystemDescriptor) void {
        self.allocator.free(self.descriptor.name);
        freeStringList(self.allocator, self.descriptor.sets);
        freeStringList(self.allocator, self.descriptor.after_sets);
        freeStringList(self.allocator, self.descriptor.before_sets);
        freeStringList(self.allocator, self.descriptor.weak_after_sets);
        freeStringList(self.allocator, self.descriptor.weak_before_sets);
        freeStringList(self.allocator, self.descriptor.reads);
        freeStringList(self.allocator, self.descriptor.writes);
        freeStringList(self.allocator, self.descriptor.before);
        freeStringList(self.allocator, self.descriptor.after);
    }
};

const SystemOverrideOperation = union(enum) {
    disable,
    remove,
    callback: scheduler_mod.SystemFn,
    descriptor: OwnedSystemDescriptor,
};

const PendingSystemOverride = struct {
    name: []u8,
    owner_id: u64,
    operation: SystemOverrideOperation,
};

const PluginHookPhase = enum { none, build, rollback, start, stop, cleanup };

fn deinitSystemOverrideOperation(operation: SystemOverrideOperation) void {
    switch (operation) {
        .disable, .remove, .callback => {},
        .descriptor => |descriptor| {
            var owned = descriptor;
            owned.deinit();
        },
    }
}

fn deinitPendingSystemOverride(allocator: std.mem.Allocator, pending: PendingSystemOverride) void {
    allocator.free(pending.name);
    deinitSystemOverrideOperation(pending.operation);
}

fn cloneStringList(allocator: std.mem.Allocator, source: []const []const u8) ![]const []const u8 {
    if (source.len == 0) return &.{};
    const copy = try allocator.alloc([]const u8, source.len);
    var initialized: usize = 0;
    errdefer {
        for (copy[0..initialized]) |item| allocator.free(item);
        allocator.free(copy);
    }
    for (source, 0..) |item, i| {
        copy[i] = try allocator.dupe(u8, item);
        initialized += 1;
    }
    return copy;
}

fn freeStringList(allocator: std.mem.Allocator, items: []const []const u8) void {
    if (items.len == 0) return;
    for (items) |item| allocator.free(item);
    allocator.free(items);
}

/// Ends one message channel's frame; see `messages.Messages.advanceFrame`.
const MessageAdvancer = *const fn (resources: *resources_mod.ResourceRegistry) void;

/// Builds the advancer for channel `T`. A missing channel is a no-op, so removing one is harmless.
fn advanceMessageChannel(comptime T: type) MessageAdvancer {
    const Advance = struct {
        fn run(resources: *resources_mod.ResourceRegistry) void {
            if (resources.get(messages_mod.Messages(T))) |channel| channel.advanceFrame();
        }
    };
    return &Advance.run;
}

/// Root application container composing all core subsystems.
pub const App = struct {
    allocator: std.mem.Allocator,
    config: AppConfig,
    state: AppState,
    world: world_mod.World,
    scheduler: scheduler_mod.Scheduler,
    commands: commands_mod.CommandBuffer,
    events: events_mod.EventBus,
    observers: observers_mod.ObserverRegistry,
    resources: resources_mod.ResourceRegistry,
    services: service_mod.ServiceRegistry,
    modules: module_mod.ModuleRegistry,
    types: reflection_mod.TypeRegistry,
    /// Reflected components and resources by name, for tools. See `core/introspection.zig`.
    introspection: introspection_mod.Registry,
    /// Child containers created with `createSubApp`. Destroyed first in `deinit`.
    sub_apps: sub_app_mod.Registry,
    /// Read-only metadata blobs that children may attach. Freed after `sub_apps` in `deinit`.
    shared_metadata: sub_app_mod.SharedMetadataRegistry,
    diagnostics: diagnostics_mod.Diagnostics,
    plugin_host: ?*abi_mod.PluginHost,
    active_plugin_owner_id: u64 = 0,
    active_plugin_hook_phase: PluginHookPhase = .none,
    plugin_cleanups: std.ArrayList(PluginCleanup) = .empty,
    /// Run in registration order. Change it with `addFrameBoundaryHook` and `removeFrameBoundaryHooks`.
    frame_hooks: std.ArrayList(FrameBoundaryHook) = .empty,
    /// Index of the hook that `runFrameBoundary` runs next. Removals move it along with the list.
    next_frame_hook: usize = 0,
    pending_system_overrides: std.ArrayList(PendingSystemOverride) = .empty,
    plugin_registrations: std.ArrayList(PluginRegistration) = .empty,
    /// One entry per registered message channel type, advanced after every `tick`.
    message_advancers: std.ArrayList(MessageAdvancer) = .empty,
    plugin_registration_depth: u32 = 0,
    system_registration_closed: bool = false,
    execution_boundary_active: bool = false,
    parallel_io: ?*std.Io.Threaded = null,
    should_quit: bool,

    /// Initializes a new headless `App` without allocating any optional UI, GPU, or VM resources.
    pub fn init(allocator: std.mem.Allocator, config: AppConfig) App {
        var sched = scheduler_mod.Scheduler.init(allocator);
        sched.fixed_dt = config.fixed_dt;
        sched.max_fixed_steps = config.max_fixed_steps;
        sched.parallel_event_buffer_budget_bytes = config.parallel_event_buffer_budget_bytes;
        sched.error_handler = config.system_error_handler;
        sched.order_seed = config.system_order_seed;

        return .{
            .allocator = allocator,
            .config = config,
            .state = .created,
            .world = world_mod.World.init(allocator, .{ .index = 0, .generation = 1 }),
            .scheduler = sched,
            .commands = commands_mod.CommandBuffer.init(allocator),
            .events = events_mod.EventBus.init(allocator, config.event_queue_capacity, config.event_overflow_policy),
            .observers = observers_mod.ObserverRegistry.init(allocator),
            .resources = resources_mod.ResourceRegistry.init(allocator),
            .services = service_mod.ServiceRegistry.init(allocator),
            .modules = module_mod.ModuleRegistry.init(allocator),
            .types = reflection_mod.TypeRegistry.init(allocator),
            .introspection = introspection_mod.Registry.init(allocator),
            .sub_apps = sub_app_mod.Registry.init(allocator),
            .shared_metadata = sub_app_mod.SharedMetadataRegistry.init(allocator),
            .diagnostics = diagnostics_mod.Diagnostics.init(allocator, config.log_capacity),
            .plugin_host = null,
            .should_quit = false,
        };
    }

    /// Shuts down the application if still active and releases all owned subsystems. If called from
    /// an executing callback, logs the refusal and leaves the App intact; call `deinit` again after it returns.
    pub fn deinit(self: *App) void {
        if (self.scheduler.isExecuting() or self.sub_apps.anyBusy(self.scheduler.in_fixed_loop) or self.execution_boundary_active or self.events.isDraining()) {
            std.log.warn("App.deinit refused while app or child execution is active", .{});
            return;
        }
        if (self.state == .initialized or self.state == .running) {
            self.shutdownInternal(true);
        }
        // Children created before initialization are still alive here; they go before the world and host.
        // Their metadata views are released with them, so the blobs can be freed right after.
        self.sub_apps.deinit();
        self.shared_metadata.deinit();
        self.world.destroyEntities();
        // Unload external C ABI plugins if shutdown() was not called (e.g. failed startup).
        self.deinitPluginHost();
        self.modules.deinit();
        self.plugin_cleanups.deinit(self.allocator);
        self.frame_hooks.deinit(self.allocator);
        self.clearPendingSystemOverrides();
        self.pending_system_overrides.deinit(self.allocator);
        self.plugin_registrations.deinit(self.allocator);
        self.message_advancers.deinit(self.allocator);
        self.services.deinit();
        self.types.deinit();
        self.introspection.deinit();
        self.observers.deinit();
        self.resources.deinit();
        self.events.deinit();
        self.commands.deinit();
        self.scheduler.deinit();
        if (self.parallel_io) |pio| {
            pio.deinit();
            self.allocator.destroy(pio);
            self.parallel_io = null;
        }
        self.world.deinit();
        self.diagnostics.deinit();
    }

    /// Lazily creates the C ABI `PluginHost` only when dynamic native plugins are used.
    pub fn ensurePluginHost(self: *App) !*abi_mod.PluginHost {
        if (self.plugin_host) |host| return host;
        const host = try abi_mod.PluginHost.init(
            self.allocator,
            &self.world,
            &self.diagnostics,
            &self.services,
            &self.events,
            &self.types,
        );
        self.plugin_host = host;
        return host;
    }

    fn deinitPluginHost(self: *App) void {
        if (self.plugin_host) |host| {
            host.deinit();
            self.plugin_host = null;
        }
    }

    fn destroyEntitiesBeforeModuleRollback(raw_app: *anyopaque) void {
        const app: *App = @ptrCast(@alignCast(raw_app));
        // Keep entities alive until module rollback/stop hooks have finished, while leaving
        // dynamic providers loaded for any modules that consume their services.
        app.world.destroyEntities();
    }

    fn clearPendingSystemOverrides(self: *App) void {
        for (self.pending_system_overrides.items) |pending| deinitPendingSystemOverride(self.allocator, pending);
        self.pending_system_overrides.deinit(self.allocator);
        self.pending_system_overrides = .empty;
    }

    /// Registers an optional `Module` to participate in topological resolution.
    pub fn registerModule(self: *App, module: module_mod.Module) !void {
        if (self.modules.registration_closed) return error.PluginCompositionClosed;
        if (self.state != .created and self.state != .configured) return error.InvalidAppState;
        try self.modules.register(module);
        self.state = .configured;
    }

    /// Registers a statically known Zig plugin through the module lifecycle adapter.
    /// Plugins declare a stable `id` and `build(app) !void`; configurable plugins may
    /// also declare `Config` and accept it as the second `build` argument.
    pub fn addPlugin(self: *App, comptime Plugin: type) !void {
        if (@hasDecl(Plugin, "Config")) {
            try self.addPluginWithConfig(Plugin, Plugin.Config{});
        } else {
            try self.addPluginWithConfig(Plugin, {});
        }
    }

    /// Registers a plugin with its typed configuration. Config values are copied by value;
    /// any slices, pointers, or handles inside them remain borrowed and must outlive the plugin.
    /// Re-registering the same ID with an equivalent configuration is idempotent.
    pub fn addPluginWithConfig(
        self: *App,
        comptime Plugin: type,
        config: if (@hasDecl(Plugin, "Config")) Plugin.Config else void,
    ) !void {
        const outermost_registration = self.plugin_registration_depth == 0;
        const registration_checkpoint = self.plugin_registrations.items.len;
        self.plugin_registration_depth += 1;
        defer self.plugin_registration_depth -= 1;
        errdefer if (outermost_registration) self.rollbackPluginRegistrations(registration_checkpoint);

        if (!@hasDecl(Plugin, "id")) @compileError("Zig plugins must declare pub const id");
        if (!@hasDecl(Plugin, "build")) @compileError("Zig plugins must declare pub fn build");
        if (@hasDecl(Plugin, "Config")) {
            if (!@hasDecl(Plugin.Config, "eql")) @compileError("plugin Config must declare pub fn eql(a: Config, b: Config) bool");
        } else if (@TypeOf(config) != void) {
            @compileError("plugin without Config must use addPlugin or pass void");
        }

        const plugin_id = Plugin.id;
        if (plugin_id.len == 0) @compileError("plugin id must not be empty");
        const ConfigRecord = PluginConfig(Plugin);
        const IdentityRecord = PluginIdentity(Plugin);
        if (self.modules.getState(plugin_id) != null) {
            const existing = self.resources.get(ConfigRecord) orelse return error.DuplicateModule;
            if (comptime @hasDecl(Plugin, "Config")) {
                if (Plugin.Config.eql(existing.value, config)) return;
            } else {
                return;
            }
            return error.PluginConfigurationConflict;
        }
        if (self.modules.registration_closed) return error.PluginCompositionClosed;
        if (self.state != .created and self.state != .configured) return error.InvalidAppState;
        try self.resources.insert(ConfigRecord, .{ .value = config });
        errdefer _ = self.resources.remove(ConfigRecord);
        try self.resources.insert(IdentityRecord, .{});
        errdefer _ = self.resources.remove(IdentityRecord);
        errdefer {
            _ = self.modules.unregisterDiscovered(plugin_id);
            _ = self.resources.remove(ConfigRecord);
            _ = self.resources.remove(IdentityRecord);
        }
        try self.registerModule(PluginModule(Plugin).module());
        try self.plugin_registrations.append(self.allocator, .{
            .id = plugin_id,
            .remove_config = removePluginConfig(Plugin),
        });
        if (@hasDecl(Plugin, "dependencies")) {
            inline for (Plugin.dependencies) |Dependency| try self.ensurePlugin(Dependency);
        }
        if (outermost_registration) self.plugin_registrations.items.len = registration_checkpoint;
    }

    fn removePluginConfig(comptime Plugin: type) *const fn (*App) void {
        const ConfigRecord = PluginConfig(Plugin);
        const IdentityRecord = PluginIdentity(Plugin);
        const Callback = struct {
            fn remove(app: *App) void {
                _ = app.resources.remove(ConfigRecord);
                _ = app.resources.remove(IdentityRecord);
            }
        };
        return Callback.remove;
    }

    fn rollbackPluginRegistrations(self: *App, checkpoint: usize) void {
        while (self.plugin_registrations.items.len > checkpoint) {
            const registration = self.plugin_registrations.pop().?;
            _ = self.modules.unregisterDiscovered(registration.id);
            registration.remove_config(self);
        }
    }

    /// Ensures a typed plugin dependency is registered, preserving any configuration
    /// already selected by the application or another framework.
    pub fn ensurePlugin(self: *App, comptime Plugin: type) !void {
        if (!@hasDecl(Plugin, "id")) @compileError("Zig plugins must declare pub const id");
        if (self.modules.getState(Plugin.id) != null) {
            if (!self.resources.contains(PluginIdentity(Plugin))) return error.PluginIdentityConflict;
            return;
        }
        try self.addPlugin(Plugin);
    }

    /// Returns whether a plugin with the type's stable ID has been registered.
    pub fn hasPlugin(self: *const App, comptime Plugin: type) bool {
        if (!@hasDecl(Plugin, "id")) @compileError("Zig plugins must declare pub const id");
        return self.modules.getState(Plugin.id) != null and self.resources.contains(PluginIdentity(Plugin));
    }

    /// Returns whether the exact plugin type has completed its start hook, if it has one.
    pub fn isPluginActive(self: *const App, comptime Plugin: type) bool {
        if (!self.hasPlugin(Plugin)) return false;
        return self.modules.getState(Plugin.id) == .started;
    }

    /// Returns the lifecycle state of a registered plugin by its stable ID.
    pub fn pluginState(self: *const App, id: []const u8) ?module_mod.ModuleLifecycleState {
        return self.modules.getState(id);
    }

    fn PluginConfig(comptime Plugin: type) type {
        return struct { value: if (@hasDecl(Plugin, "Config")) Plugin.Config else void };
    }

    fn PluginIdentity(comptime Plugin: type) type {
        return struct { plugin_type: ?*Plugin = null };
    }

    fn PluginModule(comptime Plugin: type) type {
        return struct {
            const adapter = @This();
            const plugin_id = Plugin.id;
            const plugin_capability = "zengy.plugin/" ++ Plugin.id;
            const provided_capabilities = [_][]const u8{plugin_capability};
            const required_capabilities = pluginRequiredCapabilities(Plugin);
            const ConfigRecord = PluginConfig(Plugin);

            fn appFrom(raw_app: *anyopaque) *App {
                return @ptrCast(@alignCast(raw_app));
            }

            fn build(raw_app: *anyopaque) anyerror!void {
                const app = appFrom(raw_app);
                const config = app.resources.get(ConfigRecord).?.value;
                const previous_owner = app.active_plugin_owner_id;
                const previous_phase = app.active_plugin_hook_phase;
                app.active_plugin_owner_id = pluginOwnerId(Plugin.id);
                app.active_plugin_hook_phase = .build;
                defer app.active_plugin_owner_id = previous_owner;
                defer app.active_plugin_hook_phase = previous_phase;
                if (comptime @hasDecl(Plugin, "Config")) {
                    try Plugin.build(app, config);
                } else {
                    try Plugin.build(app);
                }
            }

            fn rollback(raw_app: *anyopaque) void {
                const app = appFrom(raw_app);
                const previous_owner = app.active_plugin_owner_id;
                const previous_phase = app.active_plugin_hook_phase;
                app.active_plugin_owner_id = pluginOwnerId(Plugin.id);
                app.active_plugin_hook_phase = .rollback;
                defer app.active_plugin_owner_id = previous_owner;
                defer app.active_plugin_hook_phase = previous_phase;
                if (@hasDecl(Plugin, "rollback")) Plugin.rollback(app);
                app.cleanupPluginOwnedRegistrations(app.active_plugin_owner_id);
                _ = app.resources.remove(ConfigRecord);
            }

            fn start(raw_app: *anyopaque) anyerror!void {
                const app = appFrom(raw_app);
                const previous_owner = app.active_plugin_owner_id;
                const previous_phase = app.active_plugin_hook_phase;
                app.active_plugin_owner_id = pluginOwnerId(Plugin.id);
                app.active_plugin_hook_phase = .start;
                defer app.active_plugin_owner_id = previous_owner;
                defer app.active_plugin_hook_phase = previous_phase;
                if (@hasDecl(Plugin, "start")) try Plugin.start(app);
            }

            fn stop(raw_app: *anyopaque) void {
                const app = appFrom(raw_app);
                const previous_owner = app.active_plugin_owner_id;
                const previous_phase = app.active_plugin_hook_phase;
                app.active_plugin_owner_id = pluginOwnerId(Plugin.id);
                app.active_plugin_hook_phase = .stop;
                defer app.active_plugin_owner_id = previous_owner;
                defer app.active_plugin_hook_phase = previous_phase;
                if (@hasDecl(Plugin, "stop")) Plugin.stop(app);
                app.cleanupPluginOwnedRegistrations(app.active_plugin_owner_id);
                _ = app.resources.remove(ConfigRecord);
            }

            fn module() module_mod.Module {
                return .{
                    .descriptor = .{
                        .id = plugin_id,
                        .version = if (@hasDecl(Plugin, "version")) Plugin.version else "0.1.0",
                        .provides_capabilities = &provided_capabilities,
                        .required_capabilities = &required_capabilities,
                    },
                    .build = adapter.build,
                    .rollback = adapter.rollback,
                    .start = if (@hasDecl(Plugin, "start")) adapter.start else null,
                    .stop = adapter.stop,
                };
            }
        };
    }

    fn pluginRequiredCapabilities(comptime Plugin: type) [
        (if (@hasDecl(Plugin, "dependencies")) Plugin.dependencies.len else 0) +
            (if (@hasDecl(Plugin, "required_capabilities")) Plugin.required_capabilities.len else 0)
    ][]const u8 {
        const dependency_count = if (@hasDecl(Plugin, "dependencies")) Plugin.dependencies.len else 0;
        const declared_count = if (@hasDecl(Plugin, "required_capabilities")) Plugin.required_capabilities.len else 0;
        const count = dependency_count + declared_count;
        var capabilities: [count][]const u8 = undefined;
        if (@hasDecl(Plugin, "dependencies")) {
            inline for (Plugin.dependencies, 0..) |Dependency, index| {
                capabilities[index] = "zengy.plugin/" ++ Dependency.id;
            }
        }
        if (@hasDecl(Plugin, "required_capabilities")) {
            inline for (Plugin.required_capabilities, 0..) |capability, index| {
                capabilities[dependency_count + index] = capability;
            }
        }
        return capabilities;
    }

    fn pluginOwnerId(plugin_id: []const u8) u64 {
        const value = std.hash.Wyhash.hash(0x7a656e6779706c75, plugin_id);
        return if (value == 0) 1 else value;
    }

    fn cleanupPluginOwnedRegistrations(self: *App, owner_id: u64) void {
        _ = self.scheduler.removeSystemsByOwner(owner_id);
        // This path runs inside plugin stop/rollback, which cannot return an error, so it cannot refuse. The unload
        // entry points refuse first (`tryShutdown`, `initializeWithPreStart`). If a child of this owner is still
        // running or inside the parent's fixed loop, the children are marked instead of destroyed: they take no more
        // ticks and are removed when the tick ends (`Registry.flushDeferredRemovals`). Never destroyed while busy.
        if (self.sub_apps.removeOwnedBy(owner_id, self.scheduler.in_fixed_loop)) |_| {} else |err| switch (err) {
            error.SubAppBusy => {
                const marked = self.sub_apps.deferOwnedRemoval(owner_id);
                var buffer: [160]u8 = undefined;
                const message = std.fmt.bufPrint(&buffer, "plugin unload deferred: {d} owned sub app(s) are running or inside the parent's fixed loop", .{marked}) catch "plugin unload deferred: owned sub apps are running or inside the parent's fixed loop";
                self.diagnostics.log(.warn, "sub_app", message) catch {};
            },
        }
        if (self.scheduler.removeSchedulesByOwner(owner_id)) |removal| {
            if (removal.foreign_edges > 0) {
                self.diagnostics.log(.warn, "schedule", "placement edges of another owner were dropped with a removed schedule") catch {};
            }
        } else |err| {
            self.reportScheduleError(null, err);
        }
        _ = self.events.unsubscribeByOwner(owner_id);
        _ = self.observers.unsubscribeByOwner(owner_id);
        _ = self.types.unregisterByOwner(owner_id);
        _ = self.introspection.unregisterByOwner(owner_id);
        _ = self.removeFrameBoundaryHooks(owner_id);
        if (self.resources.get(metrics_mod.MetricsRegistry)) |registry| _ = registry.unregisterByOwner(owner_id);
        var i = self.plugin_cleanups.items.len;
        while (i > 0) {
            i -= 1;
            const cleanup = self.plugin_cleanups.items[i];
            if (cleanup.owner_id != owner_id) continue;
            _ = self.plugin_cleanups.orderedRemove(i);
            const previous_phase = self.active_plugin_hook_phase;
            self.active_plugin_hook_phase = .cleanup;
            cleanup.run();
            self.active_plugin_hook_phase = previous_phase;
        }
        // Cleanup callbacks above may still read the plugin's relations, so they are removed last. The unchecked unload
        // is sound here: every entity is destroyed before a plugin's stop or rollback runs (see `unloadOwnerUnchecked`).
        // Removals are frozen only inside a transactional sub-app tick, which already refuses shutdown and initialization.
        if (self.world.relations.unloadOwnerUnchecked(owner_id)) |_| {} else |_| {
            self.diagnostics.log(.err, "relation", "plugin relations were not removed: relation removals are frozen") catch {};
        }
    }

    /// Returns the active plugin owner when extension registrations are still permitted.
    pub fn requirePluginRegistrationOwner(self: *const App) !u64 {
        const owner_id = self.currentPluginOwnerId() orelse return error.NotBuildingPlugin;
        return switch (self.active_plugin_hook_phase) {
            .build, .start => owner_id,
            .none, .rollback, .stop, .cleanup => error.PluginRegistrationClosed,
        };
    }

    /// Registers a cleanup for the currently building plugin. Callbacks run in reverse registration
    /// order during rollback or stop; their contexts must stay valid until the callback runs.
    pub fn registerPluginCleanup(self: *App, context: *anyopaque, callback: *const fn (*anyopaque, u64) void) !void {
        const owner_id = try self.requirePluginRegistrationOwner();
        try self.plugin_cleanups.append(self.allocator, .{
            .owner_id = owner_id,
            .context = context,
            .callback = callback,
        });
    }

    /// Adds a hook that runs before every frame. `hook.context` must stay valid until the hook is removed. Without an
    /// owner, a hook added while a plugin is built or started belongs to that plugin.
    pub fn addFrameBoundaryHook(self: *App, hook: FrameBoundaryHook) !void {
        var owned = hook;
        if (owned.owner_id == 0) owned.owner_id = self.active_plugin_owner_id;
        try self.frame_hooks.append(self.allocator, owned);
    }

    /// Removes the hooks of one owner and returns how many there were. Zero is ignored.
    pub fn removeFrameBoundaryHooks(self: *App, owner_id: u64) usize {
        if (owner_id == 0) return 0;
        const before = self.frame_hooks.items.len;
        var i = before;
        while (i > 0) {
            i -= 1;
            if (self.frame_hooks.items[i].owner_id != owner_id) continue;
            _ = self.frame_hooks.orderedRemove(i);
            if (i < self.next_frame_hook) self.next_frame_hook -= 1;
        }
        return before - self.frame_hooks.items.len;
    }

    fn runFrameBoundary(self: *App) void {
        _ = self.introspection.applyQueued(self);
        // By index: a hook may add or remove hooks.
        self.next_frame_hook = 0;
        defer self.next_frame_hook = 0;
        while (self.next_frame_hook < self.frame_hooks.items.len) {
            const hook = self.frame_hooks.items[self.next_frame_hook];
            self.next_frame_hook += 1;
            hook.run(hook.context, self);
        }
    }

    /// Returns the application's `MetricsRegistry` resource, inserting an empty one when there is none. The registry
    /// only stores what is recorded into it; the `observability` module adds the engine's own metrics.
    pub fn ensureMetrics(self: *App) !*metrics_mod.MetricsRegistry {
        if (self.resources.get(metrics_mod.MetricsRegistry)) |registry| return registry;
        try self.resources.insert(metrics_mod.MetricsRegistry, metrics_mod.MetricsRegistry.init(self.allocator));
        return self.resources.get(metrics_mod.MetricsRegistry).?;
    }

    /// Registers a metric owned by the plugin being built or started, creating the registry when needed.
    /// `desc.owner_id` is ignored. The metric is removed with the plugin.
    pub fn registerPluginMetric(self: *App, desc: metrics_mod.MetricDescriptor) !metrics_mod.MetricId {
        const owner_id = try self.requirePluginRegistrationOwner();
        const registry = try self.ensureMetrics();
        var owned = desc;
        owned.owner_id = owner_id;
        return registry.register(owned);
    }

    /// Adds a metric source owned by the plugin being built or started, creating the registry when needed.
    /// `source.owner_id` is ignored. The source is removed right after the plugin's `stop` hook.
    pub fn registerPluginMetricSource(self: *App, source: metrics_mod.MetricSource) !void {
        const owner_id = try self.requirePluginRegistrationOwner();
        const registry = try self.ensureMetrics();
        var owned = source;
        owned.owner_id = owner_id;
        try registry.addSource(owned);
    }

    /// Pre-registers a Zig component type in the `World`.
    pub fn registerComponent(self: *App, comptime T: type) !world_mod.ComponentTypeId {
        return self.world.registerComponent(T);
    }

    /// Registers a native component declaring `reflection` metadata in both the `World` and the
    /// reflection registry, deriving the flat schema from the Zig declaration (`reflection.native`).
    /// The schema is owned by the plugin currently being built, so its shutdown or rollback removes it.
    /// Shutdown and module rollback destroy the world's entities before plugin stop hooks run, so the
    /// removal never leaves a live component without its schema.
    /// Outside plugin hooks the schema is owned by the core (owner 0) and lives until `TypeRegistry.deinit`.
    /// The type is also added to `introspection`, so tools can read and patch it by name.
    /// The registration is transactional: when the World rejects the component, the schema this call
    /// created (with its owner association) is removed again and the World error is returned. An identical
    /// schema that was already registered is left in place, because this call did not create it.
    pub fn registerReflectedComponent(self: *App, comptime T: type) !world_mod.ComponentTypeId {
        const identity = comptime reflection_mod.native.identityOf(T);
        const existed = self.types.getVersion(identity.stable_id, identity.version) != null;
        const schema = try reflection_mod.native.registerFlatSchema(&self.types, self.currentPluginOwnerId() orelse 0, T);
        errdefer if (!existed) {
            _ = self.types.unregisterSchema(schema.schema_id);
        };
        const type_id = try self.world.registerComponent(T);
        try self.introspection.register(T, .component, self.currentPluginOwnerId() orelse 0);
        return type_id;
    }

    /// Registers a native component declaring `reflection` metadata in the `World` and in `introspection`, without a
    /// flat schema. Use it for components with nested structs, optionals, unions or arrays, which
    /// `registerReflectedComponent` rejects: tools can read and patch them, but world snapshots do not store them.
    /// Ownership is the same as for `registerReflectedComponent`.
    pub fn registerInspectableComponent(self: *App, comptime T: type) !world_mod.ComponentTypeId {
        const type_id = try self.world.registerComponent(T);
        try self.introspection.register(T, .component, self.currentPluginOwnerId() orelse 0);
        return type_id;
    }

    /// Makes the resource type `T`, which declares `reflection` metadata, readable and patchable by name through
    /// `introspection`. The resource may be inserted before or after. Ownership is the same as for
    /// `registerReflectedComponent`.
    pub fn registerReflectedResource(self: *App, comptime T: type) !void {
        comptime requireReflectedResource(T);
        try self.introspection.register(T, .resource, self.currentPluginOwnerId() orelse 0);
    }

    /// Saves the resource `T` with the versioned reflection codec. Only types that declare `reflection`
    /// can be saved: other resources fail to compile, because they may hold memory or handles that
    /// must not be persisted. The caller owns the returned bytes.
    pub fn encodeResource(self: *App, allocator: std.mem.Allocator, comptime T: type, limits: reflection_mod.codec.Limits) ![]u8 {
        comptime requireReflectedResource(T);
        const value = self.resources.getConst(T) orelse return error.ResourceNotFound;
        return reflection_mod.codec.encodeTyped(T, allocator, value.*, limits);
    }

    /// Replaces the resource `T` with the value stored in `bytes`, upgrading older versions with
    /// `migrations`. The value is decoded and validated before it replaces the current one, so a
    /// failed restore keeps the resource that was there before.
    pub fn restoreResource(
        self: *App,
        allocator: std.mem.Allocator,
        comptime T: type,
        bytes: []const u8,
        limits: reflection_mod.codec.Limits,
        migrations: []const reflection_mod.codec.Migration,
    ) !void {
        comptime requireReflectedResource(T);
        const value = try reflection_mod.codec.decodeMigrated(T, allocator, bytes, limits, migrations);
        try self.resources.insert(T, value);
    }

    fn requireReflectedResource(comptime T: type) void {
        const declared = switch (@typeInfo(T)) {
            .@"struct", .@"enum", .@"union", .@"opaque" => @hasDecl(T, "reflection"),
            else => false,
        };
        if (!declared) {
            @compileError("resource " ++ @typeName(T) ++ " is not reflected; declare pub const reflection to save it");
        }
    }

    /// Registers a system descriptor in the `Scheduler`.
    pub fn addSystem(self: *App, desc: scheduler_mod.SystemDescriptor) !void {
        try self.validateSystemConfigurationPhase();
        var owned_desc = desc;
        if (owned_desc.owner_id == 0) owned_desc.owner_id = self.active_plugin_owner_id;
        try self.scheduler.addSystem(owned_desc);
    }

    /// Registers a typed system (see `core/system_params.zig`). Its `reads`/`writes` come from the
    /// signature; `options` supplies only scheduling metadata. Owned like `addSystem`.
    pub fn addTypedSystem(self: *App, options: system_params_mod.Options, comptime func: anytype) !void {
        try self.addSystem(system_params_mod.descriptor(func, options));
    }

    /// Copies the schedule of `stage` (serial order, parallel batches, declared access, ordering edges,
    /// owner ids and counters) into a snapshot owned by the caller; free it with its `deinit`. Read-only:
    /// it does not build or change the scheduler, and it fails with the scheduler's graph errors when
    /// the stage's constraints are invalid. See `core/schedule_inspect.zig`.
    pub fn scheduleSnapshot(
        self: *const App,
        allocator: std.mem.Allocator,
        stage: scheduler_mod.Stage,
    ) !schedule_inspect_mod.ScheduleSnapshot {
        return schedule_inspect_mod.capture(allocator, &self.scheduler, stage);
    }

    /// Copies custom schedule `id` (serial order, parallel batches, declared access, edges, owners and counters)
    /// into a snapshot owned by the caller; free it with its `deinit`. Read-only. Fails with `UnknownSchedule` or
    /// `StaleScheduleId` for an id that is not live. See `core/schedule_inspect.zig`.
    pub fn customScheduleSnapshot(
        self: *const App,
        allocator: std.mem.Allocator,
        id: scheduler_mod.ScheduleId,
    ) !schedule_inspect_mod.ScheduleSnapshot {
        return schedule_inspect_mod.captureCustom(allocator, &self.scheduler, id);
    }

    /// Registers a custom schedule (`scheduler.ScheduleDescriptor`) owned by the active plugin lifecycle hook, or by
    /// the application when no hook is active. A `manual` schedule runs only through `runSchedule`. An `automatic`
    /// schedule runs from `tick` or `tickFixed` once it is placed with `insertScheduleBefore` or `insertScheduleAfter`.
    /// The name must be unique among live schedules and must not equal a `Stage` name. Fails with `DuplicateSchedule`,
    /// `ScheduleIdCollision`, `ReservedScheduleName`, `InvalidScheduleName`, `InvalidScheduleDescriptor`,
    /// `InvalidAppState` after shutdown, `PluginTeardownInProgress`, or `ScheduleMutationDuringRun` during a run.
    pub fn registerSchedule(self: *App, desc: scheduler_mod.ScheduleDescriptor) !scheduler_mod.ScheduleId {
        try self.validateScheduleMutation();
        return self.scheduler.registerSchedule(desc, self.active_plugin_owner_id) catch |err| {
            self.reportScheduleError(null, err);
            return err;
        };
    }

    /// Adds the system described by `desc` to custom schedule `id`. Names are unique across every schedule, and the
    /// owner defaults to the active plugin, as for `addSystem`. The `stage` field is ignored. Systems in a custom
    /// schedule take the same `sets`, `before`/`after`, `run_if`, `Local` state and parallel batching as stage systems.
    pub fn addSystemToSchedule(self: *App, id: scheduler_mod.ScheduleId, desc: scheduler_mod.SystemDescriptor) !void {
        try self.validateScheduleMutation();
        var owned_desc = desc;
        if (owned_desc.owner_id == 0) owned_desc.owner_id = self.active_plugin_owner_id;
        self.scheduler.addSystemToSchedule(id, owned_desc) catch |err| {
            self.reportScheduleError(id, err);
            return err;
        };
    }

    /// Adds a typed system (see `core/system_params.zig`) to custom schedule `id`, as `addTypedSystem` does for stages.
    pub fn addTypedSystemToSchedule(
        self: *App,
        id: scheduler_mod.ScheduleId,
        comptime func: anytype,
        options: system_params_mod.Options,
    ) !void {
        try self.addSystemToSchedule(id, system_params_mod.descriptor(func, options));
    }

    /// Removes custom schedule `id` with its systems. Fails with `ScheduleInUse` while an ordering edge still names it;
    /// remove those edges first with `removeScheduleEdge`.
    pub fn removeSchedule(self: *App, id: scheduler_mod.ScheduleId) !void {
        try self.validateScheduleMutation();
        self.scheduler.removeSchedule(id) catch |err| {
            self.reportScheduleError(id, err);
            return err;
        };
    }

    /// Places automatic schedule `id` before `anchor` in the frame plan, adding the edge `id -> anchor`. `anchor` is
    /// a frame stage (`scheduler.stageId(.update)`, ...) or another automatic schedule. A `fixed` schedule joins the
    /// fixed block and runs once per fixed tick. Fails with `ScheduleOrderCycle` when the edge would close a cycle; the
    /// registry is then unchanged and a diagnostic is logged. Fails with `InvalidScheduleEdge` for a manual schedule or
    /// a stage-to-stage edge, and with `DuplicateScheduleEdge` for an existing edge.
    pub fn insertScheduleBefore(self: *App, id: scheduler_mod.ScheduleId, anchor: scheduler_mod.ScheduleId) !void {
        try self.addScheduleEdge(id, id, anchor);
    }

    /// Places automatic schedule `id` after `anchor`, adding the edge `anchor -> id`. See `insertScheduleBefore`.
    pub fn insertScheduleAfter(self: *App, id: scheduler_mod.ScheduleId, anchor: scheduler_mod.ScheduleId) !void {
        try self.addScheduleEdge(id, anchor, id);
    }

    /// Removes the ordering edge `before -> after`. Fails with `UnknownScheduleEdge` when no such edge exists.
    pub fn removeScheduleEdge(self: *App, before: scheduler_mod.ScheduleId, after: scheduler_mod.ScheduleId) !void {
        try self.validateScheduleMutation();
        self.scheduler.removeScheduleEdge(before, after) catch |err| {
            self.reportScheduleError(before, err);
            return err;
        };
    }

    /// Runs manual schedule `id` once, outside the automatic frame loop, with `options.delta_seconds` as its delta.
    /// It uses the same executor as the default stages: sets, `run_if`, typed parameters, parallel batches and the
    /// command barrier. Message channels are not advanced here; they advance once per `tick`, or when
    /// a schedule-only loop calls `closeMessageFrame`. Fails with
    /// `InvalidAppState` unless the app is initialized or running, `InvalidDeltaTime` for a bad delta, `UnknownSchedule`
    /// or `StaleScheduleId` for an id that is not live, `AutomaticScheduleRunNotAllowed` for an automatic schedule, and
    /// `ReentrantScheduleRun` when called from a running system or from inside another run. Event callbacks drained
    /// after the schedule remain within the same execution boundary; lifecycle calls there fail with
    /// `AppExecutionInProgress`. Failures are logged.
    pub fn runSchedule(self: *App, id: scheduler_mod.ScheduleId, options: ScheduleRunOptions) !void {
        if (self.state != .initialized and self.state != .running) return error.InvalidAppState;
        if (!std.math.isFinite(options.delta_seconds) or options.delta_seconds < 0.0) return error.InvalidDeltaTime;
        if (self.scheduler.executing) return error.ReentrantScheduleRun;
        if (@atomicLoad(bool, &self.world.parallel_phase, .acquire)) return error.ReentrantScheduleRun;
        if (self.execution_boundary_active or self.events.isDraining()) return error.AppExecutionInProgress;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = false;
        var ctx = self.makeSystemContext(@floatCast(options.delta_seconds));
        self.scheduler.runManualSchedule(id, &ctx) catch |err| {
            self.reportScheduleError(id, err);
            return err;
        };
        _ = self.drainEvents();
    }

    /// Drains application events within the App execution boundary. Use this instead of calling
    /// `events.drain()` directly when callbacks may interact with App lifecycle methods.
    pub fn drainEvents(self: *App) usize {
        if (self.scheduler.isExecuting() or @atomicLoad(bool, &self.world.parallel_phase, .acquire)) return 0;
        const was_in_boundary = self.execution_boundary_active;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = was_in_boundary;
        return self.events.drain();
    }

    fn addScheduleEdge(self: *App, subject: scheduler_mod.ScheduleId, before: scheduler_mod.ScheduleId, after: scheduler_mod.ScheduleId) !void {
        try self.validateScheduleMutation();
        self.scheduler.addScheduleEdge(self.active_plugin_owner_id, before, after) catch |err| {
            self.reportScheduleError(subject, err);
            return err;
        };
    }

    /// Schedule mutations are closed while the app is stopping, during plugin teardown and during a parallel phase.
    /// The scheduler separately rejects mutation while any lane runs.
    fn validateScheduleMutation(self: *const App) !void {
        switch (self.state) {
            .created, .configured, .initializing, .initialized, .running => {},
            .stopping, .stopped => return error.InvalidAppState,
        }
        switch (self.active_plugin_hook_phase) {
            .rollback, .stop, .cleanup => return error.PluginTeardownInProgress,
            .none, .build, .start => {},
        }
        if (@atomicLoad(bool, &self.world.parallel_phase, .acquire)) return error.ScheduleMutationDuringRun;
    }

    /// Logs a schedule failure to the diagnostics under the `schedule` subsystem. It names the schedule when `id`
    /// is known, and otherwise the schedule that made the frame plan fail, when one was recorded.
    fn reportScheduleError(self: *App, id: ?scheduler_mod.ScheduleId, err: anyerror) void {
        var buffer: [256]u8 = undefined;
        const name: []const u8 = blk: {
            const subject = id orelse self.scheduler.plan_issue orelse break :blk "";
            const record = self.scheduler.schedules.find(subject) orelse break :blk "";
            break :blk record.name;
        };
        const message = std.fmt.bufPrint(&buffer, "schedule '{s}' failed: {s}", .{ name, @errorName(err) }) catch return;
        self.diagnostics.log(.err, "schedule", message) catch {};
    }

    /// Creates a child `SubApp` with its own world, resources, scheduler and buffers. The data it can share with
    /// the parent is read-only metadata attached with `attachSharedMetadata`, and resources leased with
    /// `leaseResourceToSubApp`. A `manual` child runs
    /// only through `tickSubApp`; a `fixed_with_parent` child is ticked once per parent fixed step, inside
    /// `tick` and `tickFixed` (see `SubAppRunMode`). A `fixed_with_parent` child created while a fixed step is
    /// executing begins stepping on the next parent fixed step. The run mode is fixed here. Errors: `TooManySubApps`,
    /// `OutOfMemory`.
    pub fn createSubApp(self: *App, options: sub_app_mod.SubAppOptions) !sub_app_mod.SubAppId {
        return self.sub_apps.create(options, self.active_plugin_owner_id);
    }

    /// Returns the live child for `id`, or null when the id is stale or was never issued.
    pub fn subApp(self: *App, id: sub_app_mod.SubAppId) ?*sub_app_mod.SubApp {
        return self.sub_apps.find(id);
    }

    /// Sets the extractor that `extractSubApp` runs for `id`.
    pub fn setSubAppExtractor(self: *App, id: sub_app_mod.SubAppId, extractor: sub_app_mod.Extractor) !void {
        const child = self.sub_apps.find(id) orelse return error.StaleSubAppId;
        if (child.busy or child.destroying) return error.SubAppBusy;
        child.extractor = extractor;
    }

    /// Runs the child's extractor against this app's world. Staged writes are applied to the child only
    /// if the extractor succeeds, so a failed extract leaves the previous child state in place. On success every
    /// lease of the child refreshes its copy from the parent. Errors: `StaleSubAppId`, `LeasedResourceMissing` (a
    /// leased resource was removed from the parent or from the child, checked before the extractor runs), and those of
    /// `SubApp.extract`.
    pub fn extractSubApp(self: *App, id: sub_app_mod.SubAppId) !void {
        const child = self.sub_apps.find(id) orelse return error.StaleSubAppId;
        if (self.sub_apps.anyBusy(false)) return error.SubAppBusy;
        try self.sub_apps.checkLeases(id, &self.resources);
        try child.extract(.{ .world = &self.world });
        try self.sub_apps.refreshLeases(id, &self.resources);
    }

    /// Advances a `manual` child by one frame of `frame_dt` seconds. Host-driven: parent frames never tick it.
    /// A child whose plugin unload was deferred while it ran is destroyed when this call returns. When the tick
    /// completes without error, the copies of the child's `handoff` leases are published to the parent.
    /// Errors: `StaleSubAppId`, `SubAppBusy` while any child is inside a tick or an extract (a nested run is refused),
    /// `SubAppRunModeMismatch` for a `fixed_with_parent` child, `LeasedResourceMissing`, and those of `SubApp.tick`.
    pub fn tickSubApp(self: *App, id: sub_app_mod.SubAppId, frame_dt: f64) !void {
        const child = self.sub_apps.find(id) orelse return error.StaleSubAppId;
        if (self.sub_apps.anyBusy(false)) return error.SubAppBusy;
        defer self.sub_apps.flushDeferredRemovals(self.scheduler.in_fixed_loop);
        try self.sub_apps.checkLeases(id, &self.resources);
        try child.tick(frame_dt);
        try self.sub_apps.publishHandoffs(id, &self.resources);
    }

    /// Destroys the child, ends its leases and retires `id`. Refused with `SubAppBusy` while the child is running or extracting,
    /// and while it is `fixed_with_parent` and this app's fixed loop runs (a system of a fixed step calls this).
    pub fn removeSubApp(self: *App, id: sub_app_mod.SubAppId) !void {
        try self.sub_apps.remove(id, self.scheduler.in_fixed_loop);
    }

    /// Leases the parent's resource `T` to child `child` under `policy` and returns the lease id. The lease is owned by
    /// this app, and the child gets its own copy of `T` under the name `T`, visible to its systems through its resources.
    /// `read_only_snapshot` copies are refreshed by `extractSubApp` and their writes are never published. `handoff`
    /// copies are refreshed the same way and published back after each successful child tick (`tickSubApp`, or the
    /// child's fixed step). The parent must not write `T` between an extract and the next tick of a `handoff` child.
    /// Shutdown is refused while the lease lives (`tryShutdown`), and so is removing `T` from this app (`removeResource`);
    /// `releaseSubAppLease` or `removeSubApp` ends it.
    /// `T` must be a plain value without `deinit`. Errors: `InvalidAppState` (the app is not initialized or running),
    /// `StaleSubAppId`, `SubAppBusy`, `SubAppLeaseAlreadyHeld`, `LeaseResourceConflict`, `LeasedResourceMissing`,
    /// `TooManySubAppLeases`, `OutOfMemory`.
    pub fn leaseResourceToSubApp(self: *App, child: sub_app_mod.SubAppId, comptime T: type, policy: sub_app_mod.SubAppSyncPolicy) !sub_app_mod.SubAppLeaseId {
        // Leases exist only in the running state: plugin rollback during initialization must never find one.
        if (self.state != .initialized and self.state != .running) return error.InvalidAppState;
        return self.sub_apps.leaseResource(&self.resources, child, T, policy);
    }

    /// Ends lease `lease`, removing the child's copy of the leased resource. Errors: `StaleSubAppLeaseId`, `SubAppBusy`
    /// (the child is running or extracting).
    pub fn releaseSubAppLease(self: *App, lease: sub_app_mod.SubAppLeaseId) !void {
        try self.sub_apps.releaseLease(lease);
    }

    /// Removes resource `T` from this app and returns whether it was present. Refused with `error.ResourceLeasedToSubApp`
    /// while any child holds a lease on `T`, since the child's copy would outlive its source: the removal goes through
    /// once every such lease ends (`releaseSubAppLease`, or `removeSubApp` of the child). This is the checked path. A raw
    /// `resources.remove` is not checked, and the holding child's next extract or tick then fails with
    /// `error.LeasedResourceMissing`.
    pub fn removeResource(self: *App, comptime T: type) !bool {
        if (self.sub_apps.leasesType(T)) return error.ResourceLeasedToSubApp;
        return self.resources.remove(T);
    }

    /// Copies `bytes` into read-only storage owned by this app, for children to attach. The blob lives until
    /// `removeSharedMetadata` or `deinit`. Errors: `OutOfMemory`, `TooManySharedMetadata`.
    pub fn createSharedMetadata(self: *App, bytes: []const u8) !sub_app_mod.SharedMetadataId {
        return self.shared_metadata.create(bytes);
    }

    /// Frees shared metadata `id`. Refused with `SharedMetadataInUse` while any child still holds a view.
    /// Errors: `StaleSharedMetadataId`, `SharedMetadataInUse`.
    pub fn removeSharedMetadata(self: *App, id: sub_app_mod.SharedMetadataId) !void {
        try self.shared_metadata.remove(id);
    }

    /// Gives child `child` a read-only view of shared metadata `id`. The child can read the bytes through
    /// `SubApp.sharedMetadata` but cannot change them. Errors: `StaleSubAppId`, `SubAppBusy`,
    /// `StaleSharedMetadataId`, `SharedMetadataAlreadyAttached`, `OutOfMemory`.
    pub fn attachSharedMetadata(self: *App, child: sub_app_mod.SubAppId, id: sub_app_mod.SharedMetadataId) !void {
        const target = self.sub_apps.find(child) orelse return error.StaleSubAppId;
        if (target.busy or target.destroying) return error.SubAppBusy;
        try self.shared_metadata.attachTo(target, id);
    }

    /// Releases the view of shared metadata `id` that child `child` holds. Errors: `StaleSubAppId`, `SubAppBusy`,
    /// `SharedMetadataNotAttached`.
    pub fn detachSharedMetadata(self: *App, child: sub_app_mod.SubAppId, id: sub_app_mod.SharedMetadataId) !void {
        const target = self.sub_apps.find(child) orelse return error.StaleSubAppId;
        if (target.busy or target.destroying) return error.SubAppBusy;
        try sub_app_mod.SharedMetadataRegistry.detachFrom(target, id);
    }

    /// Registers relationship type `T` (`pub const relationship = .{ ... }`) with this App's world's relation registry
    /// (`World.relations`), attaching its edges to the world. The owner is the plugin being built, or the core (owner 0)
    /// outside plugin hooks; a plugin's relations are unloaded with it (see `relationships.Registry.unloadOwner`). Registering
    /// the same type again for the same owner does nothing. The App must stay at this address after registration, because
    /// the sets keep a pointer to its world. Errors: `OutOfMemory`, `RelationshipOwnerConflict`.
    pub fn registerRelationship(self: *App, comptime T: type) !void {
        try self.world.relations.registerOwned(T, &self.world, self.active_plugin_owner_id);
    }

    /// Registers the message channel for `T` (see `core/messages.zig`) so that
    /// `system_params.MessageReader(T)` and `MessageWriter(T)` can be used. Channels advance once per
    /// `tick`, after all stages. `tickFixed` and `runSchedule` do not advance them, so a mixed loop
    /// keeps the two-frame window across fixed substeps. A loop that never calls `tick` closes the
    /// logical frame with `closeMessageFrame`. Calling this again does nothing.
    pub fn addMessageChannel(self: *App, comptime T: type) !void {
        const Channel = messages_mod.Messages(T);
        const advance = advanceMessageChannel(T);
        if (std.mem.indexOfScalar(MessageAdvancer, self.message_advancers.items, advance) == null) {
            try self.message_advancers.append(self.allocator, advance);
        }
        if (self.resources.contains(Channel)) return;
        try self.resources.insert(Channel, Channel.init(self.allocator));
    }

    /// Registers a typed observer owned by the active plugin lifecycle hook, if any.
    pub fn addObserver(
        self: *App,
        comptime T: type,
        callback: observers_mod.ObserverFn(T),
        user_data: ?*anyopaque,
    ) !observers_mod.ObserverId {
        if (@atomicLoad(bool, &self.world.parallel_phase, .acquire)) {
            return error.ObserverRegistryDuringParallelPhase;
        }
        return self.observers.subscribe(T, self.active_plugin_owner_id, callback, user_data);
    }

    /// Queues a system disable for initialization. Returns true when accepted; unknown IDs fail initialization.
    pub fn disableSystem(self: *App, name: []const u8) !bool {
        try self.validateSystemConfigurationPhase();
        return try self.queueSystemOverride(name, .disable);
    }

    /// Queues full removal of a system from the schedule graph before initialization.
    pub fn removeSystem(self: *App, name: []const u8) !bool {
        try self.validateSystemConfigurationPhase();
        return try self.queueSystemOverride(name, .remove);
    }

    /// Replaces the complete system descriptor before system registration closes.
    pub fn replaceSystem(self: *App, desc: scheduler_mod.SystemDescriptor) !void {
        try self.validateSystemConfigurationPhase();
        var owned_desc = desc;
        if (owned_desc.owner_id == 0) owned_desc.owner_id = self.active_plugin_owner_id;
        const owned = try OwnedSystemDescriptor.clone(self.allocator, owned_desc);
        _ = try self.queueSystemOverride(owned.descriptor.name, .{ .descriptor = owned });
    }

    /// Replaces a callback while preserving its system metadata. Overrides are applied after all
    /// module builds; game-level requests take precedence over plugin framework customizations.
    pub fn replaceSystemCallback(self: *App, name: []const u8, callback: scheduler_mod.SystemFn) !void {
        try self.validateSystemConfigurationPhase();
        _ = try self.queueSystemOverride(name, .{ .callback = callback });
    }

    fn validateSystemConfigurationPhase(self: *const App) !void {
        if (self.state != .created and self.state != .configured and self.state != .initializing) return error.InvalidAppState;
        if (self.system_registration_closed) return error.SystemRegistrationClosed;
        switch (self.active_plugin_hook_phase) {
            .start => return error.SystemRegistrationClosed,
            .rollback, .stop, .cleanup => return error.PluginTeardownInProgress,
            .none, .build => {},
        }
    }

    fn queueSystemOverride(self: *App, name: []const u8, operation: SystemOverrideOperation) !bool {
        var transferred = false;
        defer if (!transferred) deinitSystemOverrideOperation(operation);
        const owner_id = if (self.active_plugin_hook_phase == .build) self.active_plugin_owner_id else 0;
        for (self.pending_system_overrides.items) |*pending| {
            if (!std.mem.eql(u8, pending.name, name)) continue;
            if (pending.owner_id == 0 and owner_id != 0) return true;
            if (owner_id == 0) {
                pending.owner_id = 0;
                deinitSystemOverrideOperation(pending.operation);
                pending.operation = operation;
                transferred = true;
                return true;
            }
            if (pending.owner_id != owner_id) {
                if (sameSystemOverride(pending.operation, operation)) return true;
                return error.SystemOverrideConflict;
            }
            if (sameSystemOverride(pending.operation, operation)) return true;
            if (std.meta.activeTag(pending.operation) == std.meta.activeTag(operation)) {
                deinitSystemOverrideOperation(pending.operation);
                pending.operation = operation;
                transferred = true;
                return true;
            }
            return error.SystemOverrideConflict;
        }

        const name_copy = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(name_copy);
        try self.pending_system_overrides.append(self.allocator, .{
            .name = name_copy,
            .owner_id = owner_id,
            .operation = operation,
        });
        transferred = true;
        return true;
    }

    fn sameSystemOverride(a: SystemOverrideOperation, b: SystemOverrideOperation) bool {
        return switch (a) {
            .disable => b == .disable,
            .remove => b == .remove,
            .callback => |callback| switch (b) {
                .disable, .remove => false,
                .callback => |other| callback == other,
                .descriptor => false,
            },
            .descriptor => |descriptor| switch (b) {
                .disable, .remove, .callback => false,
                .descriptor => |other| sameSystemDescriptor(descriptor.descriptor, other.descriptor),
            },
        };
    }

    fn sameSystemDescriptor(a: scheduler_mod.SystemDescriptor, b: scheduler_mod.SystemDescriptor) bool {
        return std.mem.eql(u8, a.name, b.name) and
            a.run == b.run and
            a.stage == b.stage and
            a.run_if == b.run_if and
            a.exclusive == b.exclusive and
            a.thread_affinity == b.thread_affinity and
            a.owner_id == b.owner_id and
            sameStringList(a.sets, b.sets) and
            sameStringList(a.after_sets, b.after_sets) and
            sameStringList(a.before_sets, b.before_sets) and
            sameStringList(a.weak_after_sets, b.weak_after_sets) and
            sameStringList(a.weak_before_sets, b.weak_before_sets) and
            sameStringList(a.reads, b.reads) and
            sameStringList(a.writes, b.writes) and
            sameStringList(a.before, b.before) and
            sameStringList(a.after, b.after);
    }

    fn sameStringList(a: []const []const u8, b: []const []const u8) bool {
        if (a.len != b.len) return false;
        for (a, b) |left, right| {
            if (!std.mem.eql(u8, left, right)) return false;
        }
        return true;
    }

    /// Returns the stable owner ID for registrations made by the currently building plugin.
    pub fn currentPluginOwnerId(self: *const App) ?u64 {
        return if (self.active_plugin_owner_id == 0) null else self.active_plugin_owner_id;
    }

    /// Registers a stable serialized component schema owned by the plugin lifecycle hook in progress.
    pub fn registerPluginSchema(
        self: *App,
        namespace: []const u8,
        name: []const u8,
        version: u32,
        storage: reflection_mod.StoragePolicy,
        fields: []const reflection_mod.FieldDescriptor,
    ) !reflection_mod.ComponentSchema {
        const owner_id = try self.requirePluginRegistrationOwner();
        return self.types.registerSchemaWithOwner(owner_id, namespace, name, version, storage, fields);
    }

    /// Registers a version migration owned by the plugin lifecycle hook in progress.
    pub fn registerPluginMigration(
        self: *App,
        namespace: []const u8,
        name: []const u8,
        from_version: u32,
        migration: reflection_mod.MigrationFn,
    ) !void {
        const owner_id = try self.requirePluginRegistrationOwner();
        try self.types.registerMigrationWithOwner(owner_id, namespace, name, from_version, migration);
    }

    /// Constructs a `SystemContext` for the current frame delta time.
    pub fn makeSystemContext(self: *App, dt: f32) scheduler_mod.SystemContext {
        return .{
            .world = &self.world,
            .commands = &self.commands,
            .events = &self.events,
            .observers = &self.observers,
            .resources = &self.resources,
            .diagnostics = &self.diagnostics,
            .dt = dt,
            .fixed_dt = @floatCast(self.scheduler.fixed_dt),
        };
    }

    /// Resolves/builds modules, invokes an optional extension hook, then starts modules and schedules.
    /// The hook runs after module build callbacks register their services and before module start callbacks.
    pub fn initializeWithPreStart(self: *App, hook: ?*const fn (*App, *anyopaque) anyerror!void, context: ?*anyopaque) !void {
        if (self.events.isDraining()) return error.AppExecutionInProgress;
        if (self.state == .stopped or self.state == .stopping) return error.InvalidAppState;
        if (self.state == .initializing) return error.InitializationInProgress;
        if (self.state == .initialized or self.state == .running) return;

        // Module rollback below unloads plugins and their children; refuse while a child is running or in the fixed loop.
        if (self.sub_apps.anyBusy(self.scheduler.in_fixed_loop)) return error.SubAppBusy;

        const was_in_boundary = self.execution_boundary_active;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = was_in_boundary;

        // Initialization is terminal on error: module rollback may have released plugin
        // configuration and other state that cannot be reconstructed for a second attempt.
        self.state = .initializing;
        errdefer self.state = .stopped;

        // Systems registered by modules that later fail are removed again so a failed
        // initialize leaves the scheduler as it was.
        var sched_checkpoint = try self.scheduler.checkpoint();
        defer sched_checkpoint.deinit();
        errdefer self.scheduler.rollbackTo(&sched_checkpoint);

        self.modules.buildAllWithRollbackHook(self, destroyEntitiesBeforeModuleRollback) catch |err| {
            // ModuleRegistry has already rolled back built modules. Providers can now be unloaded.
            self.deinitPluginHost();
            return err;
        };
        // Register provider cleanup before module teardown so error defers run modules first.
        errdefer self.deinitPluginHost();
        // Cover failures while applying user overrides as well as later start/schedule failures.
        errdefer self.modules.stopAll(self);
        // Startup/build callbacks may have created entities. Their destruction hooks must run
        // while plugin/module services are still registered, including rollback after startup.
        errdefer self.world.destroyEntities();

        if (hook) |callback| try callback(self, context orelse return error.MissingInitializationHookContext);

        for (self.pending_system_overrides.items) |pending| {
            switch (pending.operation) {
                .disable => {
                    if (self.scheduler.isSystemEnabled(pending.name) == null) return error.UnknownSystem;
                    try self.scheduler.setSystemEnabled(pending.name, false);
                },
                .remove => if (!self.scheduler.removeSystem(pending.name)) return error.UnknownSystem,
                .callback => |callback| try self.scheduler.replaceSystemCallback(pending.name, callback),
                .descriptor => |descriptor| try self.scheduler.replaceSystem(descriptor.descriptor),
            }
        }
        self.clearPendingSystemOverrides();

        self.system_registration_closed = true;
        self.modules.startAllWithRollbackHook(self, destroyEntitiesBeforeModuleRollback) catch |err| {
            // The registry has stopped modules in reverse order; release their providers afterward.
            self.deinitPluginHost();
            return err;
        };

        if (self.config.enable_parallel and self.parallel_io == null) {
            const pio = try self.allocator.create(std.Io.Threaded);
            errdefer self.allocator.destroy(pio);
            pio.* = if (self.config.parallel_threads) |n|
                std.Io.Threaded.init(self.allocator, .{ .async_limit = .limited(n) })
            else
                std.Io.Threaded.init(self.allocator, .{});
            self.parallel_io = pio;
            self.scheduler.setParallel(pio.io());
        }

        if (!self.resources.contains(time_mod.Time)) {
            try self.resources.insert(time_mod.Time, .{
                .fixed_delta_s = @floatCast(self.scheduler.fixed_dt),
            });
        }
        if (!self.resources.contains(time_mod.ClockRegistry)) {
            try self.resources.insert(time_mod.ClockRegistry, time_mod.ClockRegistry.init(self.allocator));
        }

        self.scheduler.buildAll() catch |err| {
            self.reportScheduleError(null, err);
            return err;
        };

        var ctx = self.makeSystemContext(0.0);
        try self.scheduler.runStage(.startup, &ctx);
        _ = self.events.drain();

        self.state = .initialized;
    }

    /// Resolves and builds all modules, starts them, compiles schedules, and runs `.startup`.
    pub fn initialize(self: *App) !void {
        return self.initializeWithPreStart(null, null);
    }

    /// Advances the application by one frame of duration `frame_dt` seconds. A child whose plugin unload was deferred
    /// during the frame is destroyed when the frame ends. Refused with `error.SubAppBusy` while a child is inside a tick
    /// or an extract: a frame never nests inside another child's run (see the header of `sub_app.zig`).
    pub fn tick(self: *App, frame_dt: f64) !void {
        try validateFrameDelta(frame_dt);
        try validateFixedDelta(self.scheduler.fixed_dt);
        if (self.state == .initializing) return error.InvalidAppState;
        if (self.scheduler.isExecuting()) return error.ReentrantScheduleRun;
        if (self.sub_apps.anyBusy(false)) return error.SubAppBusy;
        if (self.execution_boundary_active or self.events.isDraining()) return error.AppExecutionInProgress;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = false;
        if (self.state == .created or self.state == .configured) {
            try self.initialize();
        }
        if (self.state == .initialized) {
            self.state = .running;
        }
        if (self.state != .running) return error.InvalidAppState;

        // Before any system, so every system of the frame sees the same values.
        self.runFrameBoundary();

        // Copied, so removing the probe during the frame cannot unbalance it. Ends after child removals are flushed.
        const frame_probe = self.scheduler.probe;
        const frame_token = if (frame_probe) |p| p.begin(p.context, .frame, "frame") else 0;
        defer if (frame_probe) |p| p.end(p.context, .frame, "frame", frame_token);

        if (self.resources.get(time_mod.Time)) |t| {
            t.advance(@floatCast(frame_dt), @floatCast(self.scheduler.fixed_dt));
        }
        if (self.resources.get(time_mod.ClockRegistry)) |clocks| {
            clocks.advance(@floatCast(frame_dt));
            clocks.setFixedDelta(@floatCast(self.scheduler.fixed_dt));
        }
        var ctx = self.makeSystemContext(@floatCast(frame_dt));
        // Runs at frame end, after the fixed loop: a child deferred by a plugin unload inside the loop goes here.
        defer self.sub_apps.flushDeferredRemovals(self.scheduler.in_fixed_loop);
        // Each fixed step ticks the `fixed_with_parent` children after that step's fixed systems and before `update`.
        var fixed_loop = self.sub_apps.fixedLoop(&self.resources);
        _ = try self.scheduler.stepFrameHooked(frame_dt, &ctx, fixed_loop.hook());
        // Advance after every stage so the window does not depend on the order of systems.
        self.advanceMessageChannels();
        try self.advanceDelayedCommands(frame_dt);
        self.diagnostics.frame_count += 1;
        if (std.math.isFinite(frame_dt) and frame_dt >= 0.0) {
            self.diagnostics.last_frame_ns = @intFromFloat(frame_dt * 1_000_000_000.0);
        }
    }

    /// Runs `.pre_update` state barriers, then advances exactly one `.fixed_update` tick. Each `.fixed_with_parent`
    /// child ticks once after that block, since this call is one parent fixed step. A child whose plugin unload was
    /// deferred during the call is destroyed when the call ends. Refused with `error.SubAppBusy` while a child is inside
    /// a tick or an extract (see `tick`).
    ///
    /// Message channels are not closed here. A mixed loop that also calls `tick` must leave closure to `tick`.
    /// A fixed-only loop calls `closeMessageFrame` after the logical frame it chooses, which may contain several
    /// `tickFixed` calls when presentation is absent. Delayed commands are not advanced here for the same reason.
    pub fn tickFixed(self: *App) !void {
        try validateFixedDelta(self.scheduler.fixed_dt);
        if (self.scheduler.isExecuting()) return error.ReentrantScheduleRun;
        if (self.sub_apps.anyBusy(false)) return error.SubAppBusy;
        if (self.execution_boundary_active or self.events.isDraining()) return error.AppExecutionInProgress;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = false;
        if (self.state == .created or self.state == .configured) {
            try self.initialize();
        }
        if (self.state == .initialized) {
            self.state = .running;
        }
        if (self.state != .running) return error.InvalidAppState;

        // Before any system, so every system of the frame sees the same values.
        self.runFrameBoundary();

        // Copied, so removing the probe during the frame cannot unbalance it. Ends after child removals are flushed.
        const frame_probe = self.scheduler.probe;
        const frame_token = if (frame_probe) |p| p.begin(p.context, .frame, "frame") else 0;
        defer if (frame_probe) |p| p.end(p.context, .frame, "frame", frame_token);

        if (self.resources.get(time_mod.Time)) |t| {
            t.advance(@floatCast(self.scheduler.fixed_dt), @floatCast(self.scheduler.fixed_dt));
        }
        if (self.resources.get(time_mod.ClockRegistry)) |clocks| {
            clocks.advance(@floatCast(self.scheduler.fixed_dt));
            clocks.setFixedDelta(@floatCast(self.scheduler.fixed_dt));
        }
        var ctx = self.makeSystemContext(@floatCast(self.scheduler.fixed_dt));
        defer self.sub_apps.flushDeferredRemovals(self.scheduler.in_fixed_loop);
        try self.scheduler.runFramePre(&ctx);
        var fixed_loop = self.sub_apps.fixedLoop(&self.resources);
        try self.scheduler.stepFixedTickWith(self.scheduler.fixed_dt, &ctx, fixed_loop.hook());
        self.diagnostics.frame_count += 1;
    }

    /// Ends the current logical message frame: drops messages older than the two-frame window and
    /// opens the next frame on every registered channel. `tick` already calls this once after all
    /// stages. Call it from a loop that uses only `tickFixed` or only `runSchedule`. Do not call it
    /// after each `tickFixed` of a mixed loop that also calls `tick`.
    pub fn closeMessageFrame(self: *App) void {
        self.advanceMessageChannels();
    }

    fn advanceMessageChannels(self: *App) void {
        for (self.message_advancers.items) |advance| advance(&self.resources);
    }

    /// Inserts the `DelayedCommands` resource if it is absent. `tick` then advances it once per
    /// visual frame. Safe to call again.
    pub fn enableDelayedCommands(self: *App) !void {
        if (self.resources.contains(commands_mod.DelayedCommands)) return;
        try self.resources.insert(commands_mod.DelayedCommands, commands_mod.DelayedCommands.init(self.allocator));
    }

    /// Advances time delays on the registered `DelayedCommands` resource by `frame_dt` seconds.
    /// Frame-count delays are left for `DelayedCommands.advance`. `tick` calls this after closing
    /// messages. `tickFixed` does not. A fixed-only loop calls this at the same boundary as
    /// `closeMessageFrame`. A paused `Time` or named clock contributes a zero delta, so time delays
    /// stay frozen. Missing resource is a no-op.
    pub fn advanceDelayedCommands(self: *App, frame_dt: f64) !void {
        const queue = self.resources.get(commands_mod.DelayedCommands) orelse return;
        const dt = self.delayDelta(queue, frame_dt);
        try queue.advanceTimed(&self.world, &self.events, dt);
    }

    fn delayDelta(self: *App, queue: *const commands_mod.DelayedCommands, frame_dt: f64) f32 {
        switch (queue.clock) {
            .frame => {
                if (self.resources.get(time_mod.Time)) |time| {
                    if (time.paused) return 0;
                }
                if (!std.math.isFinite(frame_dt) or frame_dt < 0) return 0;
                return @floatCast(frame_dt);
            },
            .fixed => {
                if (self.resources.get(time_mod.Time)) |time| {
                    if (time.paused) return 0;
                    return time.fixed_delta_s;
                }
                return @floatCast(self.scheduler.fixed_dt);
            },
            .named => {
                const clocks = self.resources.get(time_mod.ClockRegistry) orelse return 0;
                const clock = clocks.get(queue.clock_name) orelse return 0;
                if (clock.paused) return 0;
                return clock.delta_s;
            },
        }
    }

    /// Initializes the app and runs the deterministic headless loop until `quit()` or `config.max_frames` is reached.
    pub fn run(self: *App) !void {
        try self.initialize();
        self.state = .running;
        // A failing frame must still stop modules in reverse order instead of leaking them to deinit.
        errdefer self.shutdown();

        var frame: u64 = 0;
        while (!self.should_quit) {
            if (self.config.max_frames) |limit| {
                if (frame >= limit) break;
            }
            try self.tick(self.config.fixed_dt);
            frame += 1;
        }

        self.shutdown();
    }

    /// Initializes the app and runs a monotonic real-time loop using `io` clock until `quit()` or `config.max_frames`.
    pub fn runRealtime(self: *App, io: std.Io) !void {
        try self.initialize();
        self.state = .running;
        errdefer self.shutdown();

        var last = std.Io.Clock.now(.awake, io);
        var frame: u64 = 0;
        while (!self.should_quit) {
            if (self.config.max_frames) |limit| {
                if (frame >= limit) break;
            }
            const now = std.Io.Clock.now(.awake, io);
            const raw_dt = @as(f64, @floatFromInt(last.durationTo(now).nanoseconds)) / 1_000_000_000.0;
            last = now;
            const dt = @min(@max(raw_dt, 0.0), 0.25);
            try self.tick(dt);
            frame += 1;

            if (self.config.min_frame_ns > 0) {
                const spent = now.durationTo(std.Io.Clock.now(.awake, io)).nanoseconds;
                const budget: i96 = @intCast(self.config.min_frame_ns);
                if (spent < budget) {
                    // Cancelation only shortens the pause; the next frame measures real elapsed time.
                    std.Io.sleep(io, .fromNanoseconds(budget - spent), .awake) catch {};
                }
            }
        }

        self.shutdown();
    }

    /// Signals the main loop to exit after the current frame completes.
    pub fn quit(self: *App) void {
        self.should_quit = true;
    }

    /// Executes `.shutdown` systems, destroys entities, stops modules, then unloads native providers.
    /// Refused while app callbacks or a child `SubApp` are running (see `tryShutdown`): the app then keeps running
    /// and an error is logged. Call `tryShutdown` to observe the refusal as an error.
    pub fn shutdown(self: *App) void {
        self.tryShutdown() catch {
            std.log.warn("App.shutdown refused while execution is active or a child lease is held", .{});
        };
    }

    /// Like `shutdown`, but returns `error.AppExecutionInProgress` from an app callback and `error.SubAppBusy` when a
    /// child `SubApp` is running or extracting, or when a
    /// `fixed_with_parent` child is live while this app's fixed loop runs (a fixed system called this). It returns
    /// `error.SubAppLeaseHeld` while any child holds a resource lease: the leased copy would outlive its parent's
    /// plugin or resource. In those cases nothing is shut down, stopped or destroyed: stop hooks of plugins that created
    /// the child would otherwise free state the running child still uses. Children are destroyed by a successful call.
    pub fn tryShutdown(self: *App) !void {
        if (self.sub_apps.anyBusy(self.scheduler.in_fixed_loop)) return error.SubAppBusy;
        if (self.sub_apps.hasLeases()) return error.SubAppLeaseHeld;
        if (self.scheduler.isExecuting()) return error.AppExecutionInProgress;
        if (self.execution_boundary_active or self.events.isDraining()) return error.AppExecutionInProgress;
        self.shutdownInternal(true);
    }

    fn shutdownInternal(self: *App, cleanup_world: bool) void {
        if (self.state == .stopped or self.state == .stopping or self.state == .initializing) return;
        const was_in_boundary = self.execution_boundary_active;
        self.execution_boundary_active = true;
        defer self.execution_boundary_active = was_in_boundary;
        self.state = .stopping;

        var ctx = self.makeSystemContext(0.0);
        self.scheduler.runStage(.shutdown, &ctx) catch {};
        _ = self.events.drain();

        if (cleanup_world) self.world.destroyEntities();

        // Static modules may retain borrowed service pointers from native providers until stop.
        self.modules.stopAll(self);
        // Plugin cleanup above may still need the children. They go before native providers unload.
        self.sub_apps.destroyAll();
        self.deinitPluginHost();
        self.state = .stopped;
    }
};
