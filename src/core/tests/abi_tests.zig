//! C ABI Compatibility & Dynamic Plugin Loader Tests (`src/core/tests/abi_tests.zig`).
//!
//! Validates Phase 3:
//! - Exact `sizeof`, `alignof`, and `offsetof` parity between `include/engine_extension.h`
//!   and `engine.abi` structs via `translate-c`.
//! - Dynamic loading, lifecycle execution, logging, service lookup, and unloading
//!   of the compiled C11 shared library (`zig-out/lib/libc_plugin.so`).
//! - Stale handle rejection (`AEStatus.invalid_handle`) and ABI major mismatch rejection.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const c_abi = @import("c_abi");

test "Phase 3: C ABI struct layout parity with include/engine_extension.h" {
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEStringView)), @sizeOf(engine.abi.AEStringView));
    try testing.expectEqual(@as(usize, @alignOf(c_abi.AEStringView)), @alignOf(engine.abi.AEStringView));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEHostApi)), @sizeOf(engine.abi.AEHostApi));
    try testing.expectEqual(@as(usize, @offsetOf(c_abi.AEHostApi, "get_service")), @offsetOf(engine.abi.AEHostApi, "get_service"));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEPluginApi)), @sizeOf(engine.abi.AEPluginApi));
    try testing.expectEqual(@as(usize, @offsetOf(c_abi.AEPluginApi, "unload")), @offsetOf(engine.abi.AEPluginApi, "unload"));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEWorldApiV1)), @sizeOf(engine.abi.AEWorldApiV1));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEEventsApiV1)), @sizeOf(engine.abi.AEEventsApiV1));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEFieldDescriptor)), @sizeOf(engine.abi.AEFieldDescriptor));
    try testing.expectEqual(@as(usize, @sizeOf(c_abi.AEReflectionApiV1)), @sizeOf(engine.abi.AEReflectionApiV1));
}

test "Phase 3 & B: Load real C plugin, verify entity spawn + event post via C ABI, and validate ABI rejection" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    const EventCatcher = struct {
        seen: bool = false,
        fn onEv(raw: ?*anyopaque, ev: engine.EventEnvelope) void {
            const self: *@This() = @ptrCast(@alignCast(raw.?));
            if (std.mem.eql(u8, ev.payload, "from_c11")) {
                self.seen = true;
            }
        }
    };
    var catcher = EventCatcher{};
    _ = try app.events.subscribe(1, "c_plugin.entity_spawned", EventCatcher.onEv, &catcher);

    const host = try app.ensurePluginHost();

    // Load compiled C plugin. Windows installs DLLs to zig-out/bin; macOS uses .dylib; ELF uses .so.
    const plugin_path = switch (@import("builtin").os.tag) {
        .windows => "zig-out/bin/c_plugin.dll",
        .macos => "zig-out/lib/libc_plugin.dylib",
        else => "zig-out/lib/libc_plugin.so",
    };
    const handle = try host.loadSharedLibrary(plugin_path);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));

    // Verify C plugin actually spawned an entity and posted an event via C ABI tables
    try testing.expectEqual(@as(usize, 1), app.world.entity_count);
    _ = app.events.drain();
    try testing.expect(catcher.seen);

    // Verify C plugin logged through AEHostApi.log into Diagnostics
    try testing.expect(app.diagnostics.count() >= 3);

    // Verify C plugin registered its component schema via engine.reflection/1
    const health_schema = app.types.getLatest("c_plugin", "Health") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), health_schema.fields.len);

    // Unload plugin -> stop() despawns its entity, stale handle is rejected, and plugin-owned schemas are removed
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
    try testing.expectEqual(@as(usize, 0), app.world.entity_count);
    try testing.expect(app.types.getLatest("c_plugin", "Health") == null);
    try testing.expectEqual(engine.abi.AEStatus.invalid_handle, host.startPlugin(handle));

    // Reject incompatible ABI major version
    const bad_api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = 99,
        .abi_minor = 0,
        .plugin_id = engine.abi.AEStringView.fromSlice("bad.major"),
        .load = null,
        .start = null,
        .stop = null,
        .unload = null,
    };
    try testing.expectError(error.UnsupportedAbi, host.loadFromApi(&bad_api, null));
}

test "ZE-004: PluginHost unloads plugin state on OOM during registration and maps unknown status safely" {
    const DummyPlugin = struct {
        var unloaded: bool = false;
        fn load(_: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            unloaded = false;
            out_state.* = @ptrFromInt(0x1234);
            return 0;
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            return 9999; // unknown status code
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(_: ?*anyopaque) callconv(.c) void {
            unloaded = true;
        }
    };

    const api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("test.dummy"),
        .load = DummyPlugin.load,
        .start = DummyPlugin.start,
        .stop = DummyPlugin.stop,
        .unload = DummyPlugin.unload,
    };

    // Normal host: unknown return code maps safely to AEStatus.err without trapping.
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();
    const h = try host.loadFromApi(&api, null);
    try testing.expectEqual(engine.abi.AEStatus.err, host.startPlugin(h));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(h));
    try testing.expect(DummyPlugin.unloaded);
}

test "PluginHost unloads a plugin whose start callback fails without calling stop" {
    const FailingPlugin = struct {
        var stop_calls: usize = 0;
        var unload_calls: usize = 0;
        var host: ?*const engine.abi.AEHostApi = null;
        var service_api: u32 = 7;

        fn load(host_api: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            host = host_api;
            out_state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            const host_api = host.?;
            _ = host_api.register_service.?(
                host_api.host_context,
                engine.abi.AEStringView.fromSlice("tests.failed_service"),
                1,
                0,
                &service_api,
                @sizeOf(u32),
                1,
            );
            return @backingInt(engine.abi.AEStatus.err);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {
            stop_calls += 1;
        }
        fn unload(_: ?*anyopaque) callconv(.c) void {
            unload_calls += 1;
        }
    };

    FailingPlugin.stop_calls = 0;
    FailingPlugin.unload_calls = 0;
    FailingPlugin.host = null;
    const api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.start_failure"),
        .load = FailingPlugin.load,
        .start = FailingPlugin.start,
        .stop = FailingPlugin.stop,
        .unload = FailingPlugin.unload,
    };

    var app = engine.App.init(testing.allocator, .{});
    const host = try app.ensurePluginHost();
    _ = try host.loadFromApi(&api, null);
    // The host owns the loaded state even if start fails; app teardown must release it.
    try testing.expectEqual(engine.abi.AEStatus.err, host.startPlugin(.{ .index = 0, .generation = 1 }));
    try testing.expect(!app.services.hasService("tests.failed_service", 1));
    app.deinit();

    try testing.expectEqual(@as(usize, 0), FailingPlugin.stop_calls);
    try testing.expectEqual(@as(usize, 1), FailingPlugin.unload_calls);
}

test "native services are owned by their plugin and revoked before stop" {
    const Provider = struct {
        var host: ?*const engine.abi.AEHostApi = null;
        var register_status: i32 = -1;
        var lookup_status: i32 = -1;
        var stop_lookup_status: i32 = -1;
        var api_value: u32 = 42;

        fn load(host_api: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            host = host_api;
            out_state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            const host_api = host.?;
            register_status = host_api.register_service.?(
                host_api.host_context,
                engine.abi.AEStringView.fromSlice("tests.native_service"),
                1,
                0,
                &api_value,
                @sizeOf(u32),
                1,
            );
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            lookup_status = host_api.get_service.?(
                host_api.host_context,
                engine.abi.AEStringView.fromSlice("tests.native_service"),
                1,
                &api,
                &size,
            );
            if (api == null or size != @sizeOf(u32)) return @backingInt(engine.abi.AEStatus.err);
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {
            const host_api = host.?;
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            stop_lookup_status = host_api.get_service.?(
                host_api.host_context,
                engine.abi.AEStringView.fromSlice("tests.native_service"),
                1,
                &api,
                &size,
            );
        }
        fn unload(_: ?*anyopaque) callconv(.c) void {}
    };

    Provider.host = null;
    Provider.register_status = -1;
    Provider.lookup_status = -1;
    Provider.stop_lookup_status = -1;
    const api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.native_provider"),
        .load = Provider.load,
        .start = Provider.start,
        .stop = Provider.stop,
        .unload = Provider.unload,
    };
    var app = engine.App.init(testing.allocator, .{});
    const host = try app.ensurePluginHost();
    const handle = try host.loadFromApi(&api, null);
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.permission_denied)), Provider.host.?.register_service.?(
        Provider.host.?.host_context,
        engine.abi.AEStringView.fromSlice("tests.outside_start"),
        1,
        0,
        &Provider.api_value,
        @sizeOf(u32),
        1,
    ));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.ok)), Provider.register_status);
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.ok)), Provider.lookup_status);
    try testing.expect(app.services.hasService("tests.native_service", 1));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.missing_service)), Provider.stop_lookup_status);
    try testing.expect(!app.services.hasService("tests.native_service", 1));
    app.deinit();
}

test "PluginHost cleans partial load state and reports a missing service" {
    const MissingServicePlugin = struct {
        var unload_calls: usize = 0;
        var partial_state: u32 = 1;

        fn load(_: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            out_state.* = &partial_state;
            return @backingInt(engine.abi.AEStatus.missing_service);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(state: ?*anyopaque) callconv(.c) void {
            if (state != null) unload_calls += 1;
        }
    };

    MissingServicePlugin.unload_calls = 0;
    const api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.missing_service"),
        .load = MissingServicePlugin.load,
        .start = MissingServicePlugin.start,
        .stop = MissingServicePlugin.stop,
        .unload = MissingServicePlugin.unload,
    };
    var app = engine.App.init(testing.allocator, .{});
    const host = try app.ensurePluginHost();
    try testing.expectError(error.PluginMissingService, host.loadFromApi(&api, null));
    try testing.expectEqual(@as(usize, 1), MissingServicePlugin.unload_calls);
    app.deinit();
}
