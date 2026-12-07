//! Topological Module Lifecycle Registry (`core/modules`).
//!
//! Manages optional engine and application modules (`ModuleDescriptor` + `build`/`start`/`stop`).
//!
//! Guarantees:
//! - Resolves module initialization order via topological sort over `provides_capabilities`,
//!   `required_capabilities`, and `optional_capabilities` — independent of registration order.
//! - Rejects missing required capabilities (`MissingRequiredCapability`) and cycles (`DependencyCycle`).
//! - Runs a failing module's `rollback` hook, then stops prior built modules in reverse order.
//! - Rolls back all built modules in reverse order if `start()` fails.
//! - Executes `stopAll()` in exact reverse topological order on shutdown.

const std = @import("std");

/// Capability and lifecycle metadata declared by every `Module`.
pub const ModuleDescriptor = struct {
    id: []const u8,
    version: []const u8,
    provides_capabilities: []const []const u8 = &.{},
    required_capabilities: []const []const u8 = &.{},
    optional_capabilities: []const []const u8 = &.{},
};

/// Execution lifecycle state tracked for each registered module.
pub const ModuleLifecycleState = enum {
    discovered,
    resolved,
    built,
    started,
    stopped,
    failed,
};

/// Pluggable application module with lifecycle hooks (`build`, `start`, `stop`).
///
/// `build` must clean up local, uncommitted values before returning an error. If it commits
/// app state before a later fallible operation, `rollback` releases that state. `stop` is
/// reserved for modules whose `build` completed successfully.
pub const Module = struct {
    descriptor: ModuleDescriptor,
    build: *const fn (app_ctx: *anyopaque) anyerror!void,
    /// Cleans committed partial state when `build` fails. This is distinct from `stop`,
    /// which runs after a successful build during startup rollback or normal shutdown.
    rollback: ?*const fn (app_ctx: *anyopaque) void = null,
    start: ?*const fn (app_ctx: *anyopaque) anyerror!void = null,
    /// Stops a successfully built module. It is not called for a failed `build` hook.
    stop: ?*const fn (app_ctx: *anyopaque) void = null,
};

const RegisteredModule = struct {
    module: Module,
    state: ModuleLifecycleState = .discovered,
};

/// Errors emitted while registering or topologically resolving modules.
pub const ModuleError = error{
    DuplicateModule,
    RegistrationClosed,
    MissingRequiredCapability,
    AmbiguousProvider,
    SelfDependency,
    DependencyCycle,
    OutOfMemory,
};

/// Topological module registry guaranteeing ordered init, rollback on failure, and reverse teardown.
pub const ModuleRegistry = struct {
    allocator: std.mem.Allocator,
    modules: std.ArrayList(RegisteredModule),
    resolved_order: std.ArrayList(usize),
    registration_closed: bool = false,

    pub fn init(allocator: std.mem.Allocator) ModuleRegistry {
        return .{
            .allocator = allocator,
            .modules = .empty,
            .resolved_order = .empty,
        };
    }

    pub fn deinit(self: *ModuleRegistry) void {
        self.modules.deinit(self.allocator);
        self.resolved_order.deinit(self.allocator);
    }

    pub fn register(self: *ModuleRegistry, module: Module) !void {
        if (self.registration_closed) return error.RegistrationClosed;
        for (self.modules.items) |existing| {
            if (std.mem.eql(u8, existing.module.descriptor.id, module.descriptor.id)) {
                return error.DuplicateModule;
            }
        }
        try self.modules.append(self.allocator, .{ .module = module });
    }

    /// Removes a discovered module during pre-initialization registration rollback.
    /// Built/resolved modules must use the normal lifecycle shutdown path instead.
    pub fn unregisterDiscovered(self: *ModuleRegistry, module_id: []const u8) bool {
        if (self.resolved_order.items.len != 0) return false;
        for (self.modules.items, 0..) |entry, index| {
            if (!std.mem.eql(u8, entry.module.descriptor.id, module_id)) continue;
            if (entry.state != .discovered) return false;
            _ = self.modules.orderedRemove(index);
            return true;
        }
        return false;
    }

    fn findProviderModule(self: *const ModuleRegistry, capability: []const u8) ModuleError!?usize {
        var matched: ?usize = null;
        for (self.modules.items, 0..) |mod, idx| {
            for (mod.module.descriptor.provides_capabilities) |cap| {
                if (std.mem.eql(u8, cap, capability)) {
                    if (matched != null) return error.AmbiguousProvider;
                    matched = idx;
                    break;
                }
            }
        }
        return matched;
    }

    pub fn resolve(self: *ModuleRegistry) ModuleError![]const usize {
        self.registration_closed = true;
        const n = self.modules.items.len;
        self.resolved_order.clearRetainingCapacity();
        if (n == 0) return self.resolved_order.items;

        var adj = try self.allocator.alloc(std.ArrayList(usize), n);
        defer {
            for (adj) |*list| list.deinit(self.allocator);
            self.allocator.free(adj);
        }
        for (adj) |*list| list.* = .empty;

        var indegree = try self.allocator.alloc(usize, n);
        defer self.allocator.free(indegree);
        @memset(indegree, 0);

        for (self.modules.items, 0..) |mod, i| {
            for (mod.module.descriptor.required_capabilities) |req| {
                const provider_idx = (try self.findProviderModule(req)) orelse return error.MissingRequiredCapability;
                if (provider_idx == i) return error.SelfDependency;
                try adj[provider_idx].append(self.allocator, i);
                indegree[i] += 1;
            }
            for (mod.module.descriptor.optional_capabilities) |opt| {
                if (try self.findProviderModule(opt)) |provider_idx| {
                    if (provider_idx == i) return error.SelfDependency;
                    try adj[provider_idx].append(self.allocator, i);
                    indegree[i] += 1;
                }
            }
        }

        var visited = try self.allocator.alloc(bool, n);
        defer self.allocator.free(visited);
        @memset(visited, false);

        var processed: usize = 0;
        while (processed < n) {
            var picked: ?usize = null;
            for (0..n) |i| {
                if (!visited[i] and indegree[i] == 0) {
                    picked = i;
                    break;
                }
            }
            const u = picked orelse return error.DependencyCycle;
            visited[u] = true;
            self.modules.items[u].state = .resolved;
            try self.resolved_order.append(self.allocator, u);
            processed += 1;

            for (adj[u].items) |v| {
                indegree[v] -= 1;
            }
        }

        return self.resolved_order.items;
    }

    pub fn buildAll(self: *ModuleRegistry, app_ctx: *anyopaque) !void {
        return self.buildAllWithRollbackHook(app_ctx, null);
    }

    /// Builds all modules and calls `before_rollback` before module rollback hooks if building fails.
    pub fn buildAllWithRollbackHook(
        self: *ModuleRegistry,
        app_ctx: *anyopaque,
        before_rollback: ?*const fn (*anyopaque) void,
    ) !void {
        _ = try self.resolve();

        var built_count: usize = 0;
        for (self.resolved_order.items) |mod_idx| {
            const mod = &self.modules.items[mod_idx];
            mod.module.build(app_ctx) catch |err| {
                mod.state = .failed;
                if (before_rollback) |hook| hook(app_ctx);
                // A module may register an explicit cleanup for state committed before failure.
                if (mod.module.rollback) |rollback_fn| rollback_fn(app_ctx);
                // Rollback previously built modules in reverse order.
                var j = built_count;
                while (j > 0) {
                    j -= 1;
                    const prev_idx = self.resolved_order.items[j];
                    const prev_mod = &self.modules.items[prev_idx];
                    if (prev_mod.module.stop) |stop_fn| {
                        stop_fn(app_ctx);
                    }
                    prev_mod.state = .stopped;
                }
                return err;
            };
            mod.state = .built;
            built_count += 1;
        }
    }

    pub fn startAll(self: *ModuleRegistry, app_ctx: *anyopaque) !void {
        return self.startAllWithRollbackHook(app_ctx, null);
    }

    /// Starts all modules and calls `before_rollback` before stopping built modules if startup fails.
    pub fn startAllWithRollbackHook(
        self: *ModuleRegistry,
        app_ctx: *anyopaque,
        before_rollback: ?*const fn (*anyopaque) void,
    ) !void {
        for (self.resolved_order.items) |mod_idx| {
            const mod = &self.modules.items[mod_idx];
            if (mod.module.start) |start_fn| {
                start_fn(app_ctx) catch |err| {
                    mod.state = .failed;
                    if (before_rollback) |hook| hook(app_ctx);
                    // Rollback all started AND built modules in reverse topological order. The module
                    // whose `start` failed was already built, so its `stop` must release that state too.
                    mod.state = .built;
                    var j = self.resolved_order.items.len;
                    while (j > 0) {
                        j -= 1;
                        const prev_idx = self.resolved_order.items[j];
                        const prev_mod = &self.modules.items[prev_idx];
                        if (prev_mod.state == .started or prev_mod.state == .built) {
                            if (prev_mod.module.stop) |stop_fn| {
                                stop_fn(app_ctx);
                            }
                            prev_mod.state = .stopped;
                        }
                    }
                    mod.state = .failed;
                    return err;
                };
            }
            mod.state = .started;
        }
    }

    pub fn stopAll(self: *ModuleRegistry, app_ctx: *anyopaque) void {
        var i = self.resolved_order.items.len;
        while (i > 0) {
            i -= 1;
            const mod_idx = self.resolved_order.items[i];
            const mod = &self.modules.items[mod_idx];
            if (mod.state == .started or mod.state == .built) {
                if (mod.module.stop) |stop_fn| {
                    stop_fn(app_ctx);
                }
                mod.state = .stopped;
            }
        }
    }

    pub fn getState(self: *const ModuleRegistry, module_id: []const u8) ?ModuleLifecycleState {
        for (self.modules.items) |mod| {
            if (std.mem.eql(u8, mod.module.descriptor.id, module_id)) {
                return mod.state;
            }
        }
        return null;
    }
};
