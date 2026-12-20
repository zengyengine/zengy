//! Focused regression coverage for plugin lifecycle audit findings.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");

fn appFromRaw(raw: *anyopaque) *engine.App {
    return @ptrCast(@alignCast(raw));
}

var schema_registration_rejected = false;
var migration_registration_rejected = false;

fn identityMigration(allocator: std.mem.Allocator, old_bytes: []const u8) anyerror![]u8 {
    return allocator.dupe(u8, old_bytes);
}

fn registerReflectionDuringCleanup(raw: *anyopaque, _: u64) void {
    const app = appFromRaw(raw);
    _ = app.registerPluginSchema("audit", "Late", 1, .blittable, &.{}) catch |err| {
        schema_registration_rejected = err == error.PluginRegistrationClosed;
    };
    app.registerPluginMigration("audit", "Late", 1, identityMigration) catch |err| {
        migration_registration_rejected = err == error.PluginRegistrationClosed;
    };
}

test "plugin reflection registrations are rejected during cleanup" {
    const ReflectionPlugin = struct {
        pub const id = "tests.audit.reflection_cleanup_guard";
        pub fn build(app: *engine.App) !void {
            _ = try app.registerPluginSchema("audit", "Existing", 1, .blittable, &.{});
            try app.registerPluginMigration("audit", "Existing", 1, identityMigration);
            try app.registerPluginCleanup(@ptrCast(app), registerReflectionDuringCleanup);
        }
    };

    schema_registration_rejected = false;
    migration_registration_rejected = false;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(ReflectionPlugin);
    try app.initialize();
    app.shutdown();
    try testing.expect(schema_registration_rejected);
    try testing.expect(migration_registration_rejected);
}

var module_stop_seen = false;
var abi_unload_seen = false;
var rollback_saw_provider_active = false;
var abi_stop_seen = false;
var module_stop_saw_provider_service = false;
var provider_stopped_after_module_stop = false;
var audit_host_api: ?*const engine.abi.AEHostApi = null;
var audit_service_value: u32 = 42;

const AuditAbiPlugin = struct {
    fn load(host_api: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
        audit_host_api = host_api;
        out_state.* = null;
        return @backingInt(engine.abi.AEStatus.ok);
    }

    fn start(_: ?*anyopaque) callconv(.c) i32 {
        const host_api = audit_host_api orelse return @backingInt(engine.abi.AEStatus.err);
        return host_api.register_service.?(
            host_api.host_context,
            engine.abi.AEStringView.fromSlice("tests.audit.native_provider"),
            1,
            0,
            &audit_service_value,
            @sizeOf(u32),
            1,
        );
    }

    fn stop(_: ?*anyopaque) callconv(.c) void {
        abi_stop_seen = true;
        provider_stopped_after_module_stop = module_stop_seen;
    }

    fn unload(_: ?*anyopaque) callconv(.c) void {
        abi_unload_seen = true;
        audit_host_api = null;
    }
};

const audit_abi_api = engine.abi.AEPluginApi{
    .struct_size = @sizeOf(engine.abi.AEPluginApi),
    .abi_major = engine.abi.ABI_MAJOR,
    .abi_minor = engine.abi.ABI_MINOR,
    .plugin_id = engine.abi.AEStringView.fromSlice("tests.lifecycle_order"),
    .load = AuditAbiPlugin.load,
    .start = AuditAbiPlugin.start,
    .stop = AuditAbiPlugin.stop,
    .unload = AuditAbiPlugin.unload,
};

fn resetAbiLifecycleProbe() void {
    module_stop_seen = false;
    abi_unload_seen = false;
    rollback_saw_provider_active = false;
    abi_stop_seen = false;
    module_stop_saw_provider_service = false;
    provider_stopped_after_module_stop = false;
    audit_host_api = null;
}

fn loadAuditAbiPlugin(app: *engine.App) !void {
    const host = try app.ensurePluginHost();
    const handle = try host.loadFromApi(&audit_abi_api, null);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));
}

fn buildAndFailAfterLoadingAbi(raw: *anyopaque) anyerror!void {
    try loadAuditAbiPlugin(appFromRaw(raw));
    return error.AuditBuildFailure;
}

fn rollbackChecksProviderIsAvailable(raw: *anyopaque) void {
    const app = appFromRaw(raw);
    rollback_saw_provider_active = providerServiceAvailable(app);
}

fn buildWithAbi(raw: *anyopaque) anyerror!void {
    try loadAuditAbiPlugin(appFromRaw(raw));
}

fn failStart(_: *anyopaque) anyerror!void {
    return error.AuditStartFailure;
}

fn stopChecksProviderIsAvailable(raw: *anyopaque) void {
    const app = appFromRaw(raw);
    module_stop_seen = true;
    module_stop_saw_provider_service = providerServiceAvailable(app);
}

fn providerServiceAvailable(app: *engine.App) bool {
    if (app.plugin_host == null) return false;
    _ = app.services.getService("tests.audit.native_provider", 1) catch return false;
    return true;
}

fn noopBuild(_: *anyopaque) anyerror!void {}

var static_module_started = false;
var pre_start_hook_seen = false;

fn markStaticModuleStarted(_: *anyopaque) anyerror!void {
    static_module_started = true;
}

fn loadAbiBeforeStaticStart(app: *engine.App, _: *anyopaque) anyerror!void {
    pre_start_hook_seen = !static_module_started;
    try loadAuditAbiPlugin(app);
}

fn loadAbiAndFailBeforeStaticStart(app: *engine.App, _: *anyopaque) anyerror!void {
    try loadAuditAbiPlugin(app);
    return error.AuditPreStartFailure;
}

test "pre-start hook loads native providers before static module start" {
    resetAbiLifecycleProbe();
    static_module_started = false;
    pre_start_hook_seen = false;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.pre_start_order", .version = "1" },
        .build = noopBuild,
        .start = markStaticModuleStarted,
    });
    try app.initializeWithPreStart(loadAbiBeforeStaticStart, @ptrCast(&app));
    try testing.expect(pre_start_hook_seen);
    try testing.expect(static_module_started);
    try testing.expect(abi_stop_seen == false);
    app.shutdown();
    try testing.expect(abi_stop_seen);
}

test "static consumer stops while its native provider service is still active" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.native_consumer_shutdown", .version = "1" },
        .build = noopBuild,
        .stop = stopChecksProviderIsAvailable,
    });
    try app.initializeWithPreStart(loadAbiBeforeStaticStart, @ptrCast(&app));
    try testing.expect(app.services.hasService("tests.audit.native_provider", 1));

    app.shutdown();

    try testing.expect(module_stop_seen);
    try testing.expect(module_stop_saw_provider_service);
    try testing.expect(provider_stopped_after_module_stop);
    try testing.expect(abi_unload_seen);
    try testing.expect(!app.services.hasService("tests.audit.native_provider", 1));
    try testing.expect(app.plugin_host == null);
}

test "pre-start hook failure rolls back modules before unloading providers" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.pre_start_rollback", .version = "1" },
        .build = noopBuild,
        .stop = stopChecksProviderIsAvailable,
    });
    try testing.expectError(error.AuditPreStartFailure, app.initializeWithPreStart(loadAbiAndFailBeforeStaticStart, @ptrCast(&app)));
    try testing.expect(abi_unload_seen);
    try testing.expect(module_stop_seen);
    try testing.expect(module_stop_saw_provider_service);
    try testing.expect(provider_stopped_after_module_stop);
}

test "dynamic plugins unload after rollback when a module build fails" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.audit.build_provider",
            .version = "1",
            .provides_capabilities = &.{"tests.audit.build_provider/1"},
        },
        .build = noopBuild,
        .stop = stopChecksProviderIsAvailable,
    });
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.audit.build_failure",
            .version = "1",
            .required_capabilities = &.{"tests.audit.build_provider/1"},
        },
        .build = buildAndFailAfterLoadingAbi,
        .rollback = rollbackChecksProviderIsAvailable,
    });
    try testing.expectError(error.AuditBuildFailure, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(rollback_saw_provider_active);
    try testing.expect(abi_stop_seen);
    try testing.expect(provider_stopped_after_module_stop);
    try testing.expect(app.plugin_host == null);
}

test "dynamic plugins unload after module stops when a module start fails" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.start_failure", .version = "1" },
        .build = buildWithAbi,
        .start = failStart,
        .stop = stopChecksProviderIsAvailable,
    });
    try testing.expectError(error.AuditStartFailure, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(module_stop_seen);
    try testing.expect(module_stop_saw_provider_service);
    try testing.expect(provider_stopped_after_module_stop);
    try testing.expect(app.plugin_host == null);
}

test "dynamic plugins unload after module stops when a pending override fails" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.override_failure", .version = "1" },
        .build = buildWithAbi,
        .stop = stopChecksProviderIsAvailable,
    });
    try app.replaceSystemCallback("tests.missing.system", struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run);
    try testing.expectError(error.UnknownSystem, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(module_stop_seen);
    try testing.expect(module_stop_saw_provider_service);
    try testing.expect(provider_stopped_after_module_stop);
    try testing.expect(app.plugin_host == null);
}

test "applied system overrides release their owned descriptors" {
    const OverridePlugin = struct {
        pub const id = "tests.audit.pending_override_release";
        pub fn build(app: *engine.App) !void {
            try app.addSystem(.{ .name = "tests.override.release", .run = struct {
                fn run(_: *engine.SystemContext) !void {}
            }.run });
        }
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(OverridePlugin);
    try app.replaceSystem(.{
        .name = "tests.override.release",
        .writes = &.{"audit.owned.metadata"},
        .run = struct {
            fn run(_: *engine.SystemContext) !void {}
        }.run,
    });
    try testing.expect(app.pending_system_overrides.items.len == 1);
    try app.initialize();
    try testing.expectEqual(@as(usize, 0), app.pending_system_overrides.items.len);
    try testing.expectEqual(@as(usize, 0), app.pending_system_overrides.capacity);
}
