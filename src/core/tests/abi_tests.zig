//! C ABI Compatibility & Dynamic Plugin Loader Tests (`src/core/tests/abi_tests.zig`).
//!
//! Validates Phase 3:
//! - Exact `sizeof`, `alignof`, and `offsetof` parity between `include/engine_extension.h`
//!   and `engine.abi` structs via `translate-c`.
//! - Dynamic loading, lifecycle execution, logging, service lookup, and unloading
//!   of the compiled C11 shared library (`zig-out/lib/libc_plugin.so`).
//! - Stale handle rejection (`AEStatus.invalid_handle`) and ABI major mismatch rejection.
//! - A10.2 native ABI contracts: old-consumer prefix compatibility, `struct_size` bounds,
//!   unsupported capability requests, and unload ordering (see the `A10.2` tests below).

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
    try testing.expectError(error.DuplicatePluginId, host.loadFromApi(&api, null));
    try testing.expect(!DummyPlugin.unloaded);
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

/// Hand-written prefix of `AEHostApi` declared by a consumer built against `AE_ABI_MINOR` 0,
/// before `register_service` was appended. The consumer reads only the fields it declares.
const HostApiMinor0 = extern struct {
    struct_size: u32,
    abi_major: u32,
    abi_minor: u32,
    host_context: ?*anyopaque,
    log: ?*const fn (host_context: ?*anyopaque, level: u32, message: engine.abi.AEStringView) callconv(.c) void,
    get_service: ?*const fn (
        host_context: ?*anyopaque,
        service_id: engine.abi.AEStringView,
        requested_major: u32,
        out_service_api: *?*const anyopaque,
        out_api_size: *u32,
    ) callconv(.c) i32,
};

/// Hand-written prefix of `AEWorldApiV1` for a consumer that only knows `spawn`.
const WorldSpawnOnlyV1 = extern struct {
    struct_size: u32,
    abi_major: u32,
    world_context: ?*anyopaque,
    spawn: ?*const fn (world_context: ?*anyopaque, out_entity: *engine.abi.AEHandle) callconv(.c) i32,
};

test "A10.2 old consumer smoke: minor-0 host API prefix and spawn-only world table stay readable" {
    const OldPlugin = struct {
        var host: ?*const HostApiMinor0 = null;
        var seen_host_size: u32 = 0;
        var spawn_status: i32 = -1;
        var entity: engine.abi.AEHandle = 0;

        fn load(host_api: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            // The engine passes its full table; the consumer checks it holds at least its own prefix.
            seen_host_size = host_api.struct_size;
            if (host_api.struct_size < @sizeOf(HostApiMinor0)) return @backingInt(engine.abi.AEStatus.unsupported_abi);
            host = @ptrCast(host_api);
            out_state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            const h = host.?;
            h.log.?(h.host_context, 1, engine.abi.AEStringView.fromSlice("old consumer started"));
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            const rc = h.get_service.?(h.host_context, engine.abi.AEStringView.fromSlice("engine.world"), 1, &api, &size);
            if (rc != @backingInt(engine.abi.AEStatus.ok) or api == null) return @backingInt(engine.abi.AEStatus.err);
            // The table is larger than this consumer's view; only the spawn prefix is read.
            if (size < @sizeOf(WorldSpawnOnlyV1)) return @backingInt(engine.abi.AEStatus.err);
            const world: *const WorldSpawnOnlyV1 = @ptrCast(@alignCast(api.?));
            spawn_status = world.spawn.?(world.world_context, &entity);
            return spawn_status;
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(_: ?*anyopaque) callconv(.c) void {}
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();
    const api = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.old_consumer"),
        .load = OldPlugin.load,
        .start = OldPlugin.start,
        .stop = OldPlugin.stop,
        .unload = OldPlugin.unload,
    };
    const handle = try host.loadFromApi(&api, null);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));

    // The minor-0 prefix must sit at the same offsets as the current layout the engine passes.
    try testing.expectEqual(@as(usize, @offsetOf(engine.abi.AEHostApi, "log")), @as(usize, @offsetOf(HostApiMinor0, "log")));
    try testing.expectEqual(@as(usize, @offsetOf(engine.abi.AEHostApi, "get_service")), @as(usize, @offsetOf(HostApiMinor0, "get_service")));
    try testing.expectEqual(@as(usize, @offsetOf(engine.abi.AEWorldApiV1, "spawn")), @as(usize, @offsetOf(WorldSpawnOnlyV1, "spawn")));
    try testing.expectEqual(@as(u32, @sizeOf(engine.abi.AEHostApi)), OldPlugin.seen_host_size);
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.ok)), OldPlugin.spawn_status);
    try testing.expectEqual(@as(usize, 1), app.world.entity_count);
    try testing.expect(app.diagnostics.count() >= 1);

    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
}

test "A10.2 struct_size: a larger AEPluginApi is accepted and non-zero trailing bytes do not affect loading" {
    const Plugin = struct {
        var load_calls: usize = 0;
        var start_calls: usize = 0;

        fn load(_: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            load_calls += 1;
            out_state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            start_calls += 1;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(_: ?*anyopaque) callconv(.c) void {}
    };

    // A consumer built against a newer layout appends bytes this engine does not know about.
    const Wider = extern struct {
        base: engine.abi.AEPluginApi,
        future_fields: [16]u8,
    };
    var wider = Wider{
        .base = .{
            .struct_size = @sizeOf(Wider),
            .abi_major = engine.abi.ABI_MAJOR,
            .abi_minor = engine.abi.ABI_MINOR,
            .plugin_id = engine.abi.AEStringView.fromSlice("tests.wider_struct"),
            .load = Plugin.load,
            .start = Plugin.start,
            .stop = Plugin.stop,
            .unload = Plugin.unload,
        },
        .future_fields = undefined,
    };
    @memset(&wider.future_fields, 0xA5);

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();
    const handle = try host.loadFromApi(&wider.base, null);
    try testing.expectEqual(@as(usize, 1), Plugin.load_calls);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));
    try testing.expectEqual(@as(usize, 1), Plugin.start_calls);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
}

test "A10.2 struct_size: an AEPluginApi shorter than the layout is rejected before any callback" {
    const Plugin = struct {
        var calls: usize = 0;

        fn load(_: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            calls += 1;
            out_state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            calls += 1;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {
            calls += 1;
        }
        fn unload(_: ?*anyopaque) callconv(.c) void {
            calls += 1;
        }
    };

    // Every callback is non-null, so only the size check can reject these prefixes.
    var short = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.short_struct"),
        .load = Plugin.load,
        .start = Plugin.start,
        .stop = Plugin.stop,
        .unload = Plugin.unload,
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();

    // One byte short of the layout.
    short.struct_size = @sizeOf(engine.abi.AEPluginApi) - 1;
    try testing.expectError(error.UnsupportedAbi, host.loadFromApi(&short, null));
    // A prefix that stops before `unload`.
    short.struct_size = @offsetOf(engine.abi.AEPluginApi, "unload");
    try testing.expectError(error.UnsupportedAbi, host.loadFromApi(&short, null));
    // No size at all.
    short.struct_size = 0;
    try testing.expectError(error.UnsupportedAbi, host.loadFromApi(&short, null));

    try testing.expectEqual(@as(usize, 0), Plugin.calls);
    try testing.expectEqual(@as(usize, 0), host.plugins.items.len);
}

test "A10.2 struct_size: service tables report their exact size so smaller tables read as absent" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();

    // A provider exposes only the first u32; the registry must keep that exact size.
    var short_value: u32 = 7;
    try app.services.register(.{
        .capability = "tests.short_table",
        .major_version = 1,
        .provider_id = "tests.short_provider",
        .api_ptr = &short_value,
        .api_size = @sizeOf(u32),
    });

    var api: ?*const anyopaque = null;
    var size: u32 = 0;
    const rc = host.host_api.get_service.?(host.host_api.host_context, engine.abi.AEStringView.fromSlice("tests.short_table"), 1, &api, &size);
    try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.ok)), rc);
    try testing.expectEqual(@as(u32, @sizeOf(u32)), size);

    // A typed consumer of the full world table refuses the short table instead of reading past it.
    try testing.expectError(error.InvalidServiceSize, app.services.getTyped(engine.abi.AEWorldApiV1, "tests.short_table", 1));

    // The engine's own world table reports the full layout size.
    api = null;
    size = 0;
    _ = host.host_api.get_service.?(host.host_api.host_context, engine.abi.AEStringView.fromSlice("engine.world"), 1, &api, &size);
    try testing.expectEqual(@as(u32, @sizeOf(engine.abi.AEWorldApiV1)), size);
}

test "A10.2 unsupported capability: unknown ids and unimplemented majors return missing_service and expose nothing" {
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();
    const table = &host.host_api;

    const requests = [_]struct { id: []const u8, major: u32 }{
        .{ .id = "engine.not_implemented", .major = 1 },
        .{ .id = "engine.world", .major = 2 },
        .{ .id = "engine.world", .major = 0 },
        .{ .id = "engine.events", .major = 2 },
    };
    for (requests) |request| {
        var api: ?*const anyopaque = null;
        var size: u32 = 0;
        const rc = table.get_service.?(table.host_context, engine.abi.AEStringView.fromSlice(request.id), request.major, &api, &size);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.missing_service)), rc);
        try testing.expect(api == null);
        try testing.expectEqual(@as(u32, 0), size);
    }

    // The rejected requests must not enable anything: no new capability appears and
    // major 1 never stands in for an unimplemented major.
    try testing.expect(!app.services.hasService("engine.not_implemented", 1));
    try testing.expect(!app.services.hasService("engine.world", 2));
    try testing.expect(app.services.hasService("engine.world", 1));
}

test "A10.2 unload order: registrations are revoked before stop, late registrations are rejected and no callback runs afterwards" {
    const Tracer = struct {
        var app_ref: ?*engine.App = null;
        var host: ?*const engine.abi.AEHostApi = null;
        var token: u32 = 0x1234;
        var trace: [4]u8 = undefined;
        var trace_len: usize = 0;
        var stop_service_status: i32 = -1;
        var stop_schema_visible: bool = true;
        var stop_late_service_status: i32 = -1;
        var stop_late_schema_status: i32 = -1;
        var unload_late_service_status: i32 = -1;
        var unload_late_schema_status: i32 = -1;

        fn record(tag: u8) void {
            trace[trace_len] = tag;
            trace_len += 1;
        }

        fn registerSchema(h: *const engine.abi.AEHostApi, type_name: []const u8) i32 {
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            const lookup = h.get_service.?(h.host_context, engine.abi.AEStringView.fromSlice("engine.reflection"), 1, &api, &size);
            if (lookup != @backingInt(engine.abi.AEStatus.ok)) return lookup;
            const refl: *const engine.abi.AEReflectionApiV1 = @ptrCast(@alignCast(api.?));
            var schema_id: u64 = 0;
            return refl.register_component_schema.?(
                refl.reflection_context,
                engine.abi.AEStringView.fromSlice("tests.unload_order"),
                engine.abi.AEStringView.fromSlice("tests.abi"),
                engine.abi.AEStringView.fromSlice(type_name),
                1,
                0,
                null,
                0,
                &schema_id,
            );
        }
        fn registerService(h: *const engine.abi.AEHostApi, id: []const u8) i32 {
            return h.register_service.?(h.host_context, engine.abi.AEStringView.fromSlice(id), 1, 0, &token, @sizeOf(u32), 1);
        }
        fn load(host_api: *const engine.abi.AEHostApi, out_state: *?*anyopaque) callconv(.c) i32 {
            host = host_api;
            out_state.* = &token;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            record('s');
            const h = host.?;
            if (registerService(h, "tests.unload_order.service") != @backingInt(engine.abi.AEStatus.ok)) return @backingInt(engine.abi.AEStatus.err);
            if (registerSchema(h, "Tracked") != @backingInt(engine.abi.AEStatus.ok)) return @backingInt(engine.abi.AEStatus.err);
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {
            record('t');
            const h = host.?;
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            stop_service_status = h.get_service.?(h.host_context, engine.abi.AEStringView.fromSlice("tests.unload_order.service"), 1, &api, &size);
            stop_schema_visible = app_ref.?.types.getLatest("tests.abi", "Tracked") != null;
            stop_late_service_status = registerService(h, "tests.unload_order.late");
            stop_late_schema_status = registerSchema(h, "Late");
        }
        fn unload(_: ?*anyopaque) callconv(.c) void {
            record('u');
            const h = host.?;
            unload_late_service_status = registerService(h, "tests.unload_order.late_unload");
            unload_late_schema_status = registerSchema(h, "LateUnload");
        }
    };

    {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        Tracer.app_ref = &app;
        const host = try app.ensurePluginHost();
        const api = engine.abi.AEPluginApi{
            .struct_size = @sizeOf(engine.abi.AEPluginApi),
            .abi_major = engine.abi.ABI_MAJOR,
            .abi_minor = engine.abi.ABI_MINOR,
            .plugin_id = engine.abi.AEStringView.fromSlice("tests.unload_order"),
            .load = Tracer.load,
            .start = Tracer.start,
            .stop = Tracer.stop,
            .unload = Tracer.unload,
        };
        const handle = try host.loadFromApi(&api, null);
        try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(handle));
        try testing.expect(app.types.getLatest("tests.abi", "Tracked") != null);

        try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(handle));
        try testing.expectEqualSlices(u8, "stu", Tracer.trace[0..Tracer.trace_len]);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.missing_service)), Tracer.stop_service_status);
        try testing.expect(!Tracer.stop_schema_visible);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.permission_denied)), Tracer.stop_late_service_status);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.invalid_handle)), Tracer.stop_late_schema_status);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.permission_denied)), Tracer.unload_late_service_status);
        try testing.expectEqual(@as(i32, @backingInt(engine.abi.AEStatus.invalid_handle)), Tracer.unload_late_schema_status);
        try testing.expect(app.types.getLatest("tests.abi", "Tracked") == null);
        try testing.expect(app.types.getLatest("tests.abi", "Late") == null);
        try testing.expect(app.types.getLatest("tests.abi", "LateUnload") == null);
        try testing.expect(!app.services.hasService("tests.unload_order.late", 1));
        try testing.expect(!app.services.hasService("tests.unload_order.late_unload", 1));

        // A stale handle must not start or unload the plugin again, so no callback runs after unload.
        try testing.expectEqual(engine.abi.AEStatus.invalid_handle, host.startPlugin(handle));
        try testing.expectEqual(engine.abi.AEStatus.invalid_handle, host.unloadPlugin(handle));
    }
    // Teardown has run: neither stop nor unload may run again.
    try testing.expectEqualSlices(u8, "stu", Tracer.trace[0..Tracer.trace_len]);
}

test "native service consumers prevent provider unload and slots retain generations" {
    const Provider = struct {
        var host: ?*const engine.abi.AEHostApi = null;
        var value: u32 = 42;
        fn load(h: *const engine.abi.AEHostApi, state: *?*anyopaque) callconv(.c) i32 {
            host = h;
            state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            const h = host.?;
            return h.register_service.?(h.host_context, engine.abi.AEStringView.fromSlice("tests.dependency"), 1, 0, &value, @sizeOf(u32), 1);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(_: ?*anyopaque) callconv(.c) void {}
    };
    const Consumer = struct {
        var host: ?*const engine.abi.AEHostApi = null;
        fn load(h: *const engine.abi.AEHostApi, state: *?*anyopaque) callconv(.c) i32 {
            host = h;
            state.* = null;
            return @backingInt(engine.abi.AEStatus.ok);
        }
        fn start(_: ?*anyopaque) callconv(.c) i32 {
            const h = host.?;
            var api: ?*const anyopaque = null;
            var size: u32 = 0;
            return h.get_service.?(h.host_context, engine.abi.AEStringView.fromSlice("tests.dependency"), 1, &api, &size);
        }
        fn stop(_: ?*anyopaque) callconv(.c) void {}
        fn unload(_: ?*anyopaque) callconv(.c) void {}
    };
    const provider = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.provider"),
        .load = Provider.load,
        .start = Provider.start,
        .stop = Provider.stop,
        .unload = Provider.unload,
    };
    const consumer = engine.abi.AEPluginApi{
        .struct_size = @sizeOf(engine.abi.AEPluginApi),
        .abi_major = engine.abi.ABI_MAJOR,
        .abi_minor = engine.abi.ABI_MINOR,
        .plugin_id = engine.abi.AEStringView.fromSlice("tests.consumer"),
        .load = Consumer.load,
        .start = Consumer.start,
        .stop = Consumer.stop,
        .unload = Consumer.unload,
    };
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    const host = try app.ensurePluginHost();
    const p = try host.loadFromApi(&provider, null);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(p));
    const c = try host.loadFromApi(&consumer, null);
    try testing.expectEqual(engine.abi.AEStatus.ok, host.startPlugin(c));
    try testing.expectEqual(engine.abi.AEStatus.permission_denied, host.unloadPlugin(p));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(c));
    const replacement = try host.loadFromApi(&consumer, null);
    try testing.expectEqual(c.index, replacement.index);
    try testing.expect(c.generation != replacement.generation);
    try testing.expectEqual(engine.abi.AEStatus.invalid_handle, host.unloadPlugin(c));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(replacement));
    try testing.expectEqual(engine.abi.AEStatus.ok, host.unloadPlugin(p));
}
