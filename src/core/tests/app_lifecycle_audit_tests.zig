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
var abi_unloaded_before_module_stop = false;
var rollback_saw_abi_unloaded = false;
var abi_stop_seen = false;

const AuditAbiPlugin = struct {
    fn load(_: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
        out_state.* = null;
        return @backingInt(engine.abi.AEStatus.ok);
    }

    fn start(_: ?*anyopaque) callconv(.c) i32 {
        return @backingInt(engine.abi.AEStatus.ok);
    }

    fn stop(_: ?*anyopaque) callconv(.c) void {
        abi_stop_seen = true;
    }

    fn unload(_: ?*anyopaque) callconv(.c) void {
        abi_unload_seen = true;
        abi_unloaded_before_module_stop = !module_stop_seen;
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
    abi_unloaded_before_module_stop = false;
    rollback_saw_abi_unloaded = false;
    abi_stop_seen = false;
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

fn rollbackChecksAbiWasUnloaded(raw: *anyopaque) void {
    _ = appFromRaw(raw);
    rollback_saw_abi_unloaded = abi_unload_seen;
}

fn buildWithAbi(raw: *anyopaque) anyerror!void {
    try loadAuditAbiPlugin(appFromRaw(raw));
}

fn failStart(_: *anyopaque) anyerror!void {
    return error.AuditStartFailure;
}

fn stopChecksAbiWasUnloaded(raw: *anyopaque) void {
    const app = appFromRaw(raw);
    module_stop_seen = true;
    if (app.plugin_host != null or !abi_stop_seen or !abi_unload_seen or !abi_unloaded_before_module_stop) {
        module_stop_seen = false;
    }
}

fn noopBuild(_: *anyopaque) anyerror!void {}

test "dynamic plugins unload before rollback when a module build fails" {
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
        .stop = stopChecksAbiWasUnloaded,
    });
    try app.registerModule(.{
        .descriptor = .{
            .id = "tests.audit.build_failure",
            .version = "1",
            .required_capabilities = &.{"tests.audit.build_provider/1"},
        },
        .build = buildAndFailAfterLoadingAbi,
        .rollback = rollbackChecksAbiWasUnloaded,
    });
    try testing.expectError(error.AuditBuildFailure, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(rollback_saw_abi_unloaded);
    try testing.expect(abi_stop_seen);
    try testing.expect(module_stop_seen);
    try testing.expect(abi_unloaded_before_module_stop);
    try testing.expect(app.plugin_host == null);
}

test "dynamic plugins unload before module stops when a module start fails" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.start_failure", .version = "1" },
        .build = buildWithAbi,
        .start = failStart,
        .stop = stopChecksAbiWasUnloaded,
    });
    try testing.expectError(error.AuditStartFailure, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(abi_unloaded_before_module_stop);
    try testing.expect(module_stop_seen);
    try testing.expect(app.plugin_host == null);
}

test "dynamic plugins unload before module stops when a pending override fails" {
    resetAbiLifecycleProbe();
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(.{
        .descriptor = .{ .id = "tests.audit.override_failure", .version = "1" },
        .build = buildWithAbi,
        .stop = stopChecksAbiWasUnloaded,
    });
    try app.replaceSystemCallback("tests.missing.system", struct {
        fn run(_: *engine.SystemContext) !void {}
    }.run);
    try testing.expectError(error.UnknownSystem, app.initialize());
    try testing.expect(abi_unload_seen);
    try testing.expect(abi_unloaded_before_module_stop);
    try testing.expect(module_stop_seen);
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
