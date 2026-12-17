//! C ABI Extension Host & Dynamic Plugin Loader (`core/abi`).
//!
//! Implements the host side of `include/engine_extension.h` (`AEHostApi`, `AEPluginApi`).
//!
//! Safety & ABI Rules:
//! - Validates `struct_size` and `abi_major` before invoking any plugin callback.
//! - Tracks each loaded plugin with a generational `PluginHandle` and unique `owner_id`.
//! - On `unloadPlugin()`, revokes all `EventBus` subscriptions and `ServiceRegistry`
//!   entries owned by the plugin before calling `stop() -> unload()` and closing `DynLib`.
//! - Rejects stale handles deterministically with `AEStatus.invalid_handle`.

const std = @import("std");
const builtin = @import("builtin");
const diagnostics_mod = @import("diagnostics.zig");
const service_mod = @import("service_registry.zig");
const events_mod = @import("events.zig");
const world_mod = @import("world.zig");
const reflection_mod = @import("reflection.zig");

/// Cross-platform dynamic library loader supporting Windows (kernel32) and POSIX (std.DynLib).
pub const NativeLib = if (builtin.os.tag == .windows) struct {
    handle: std.os.windows.HMODULE,

    extern "kernel32" fn LoadLibraryW(lpLibFileName: [*:0]const u16) callconv(.winapi) ?std.os.windows.HMODULE;
    extern "kernel32" fn GetProcAddress(hModule: std.os.windows.HMODULE, lpProcName: [*:0]const u8) callconv(.winapi) ?*anyopaque;
    extern "kernel32" fn FreeLibrary(hLibModule: std.os.windows.HMODULE) callconv(.winapi) std.os.windows.BOOL;

    /// Opens a dynamic library from a UTF-8 file path.
    pub fn open(path: []const u8) !NativeLib {
        var buf: [4096]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&buf, path) catch return error.InvalidUtf8;
        if (len >= buf.len) return error.NameTooLong;
        buf[len] = 0;
        const h = LoadLibraryW(@ptrCast(buf[0..len :0])) orelse return error.FileNotFound;
        return .{ .handle = h };
    }

    /// Resolves a NUL-terminated exported symbol and casts it to `T`, or returns `null` if absent.
    pub fn lookup(self: *NativeLib, comptime T: type, name: [:0]const u8) ?T {
        const sym = GetProcAddress(self.handle, name.ptr) orelse return null;
        return @ptrCast(@alignCast(sym));
    }

    /// Releases the underlying OS dynamic library handle.
    pub fn close(self: *NativeLib) void {
        _ = FreeLibrary(self.handle);
    }
} else std.DynLib;

/// Current major C ABI version; mismatched plugins are rejected before callbacks run.
pub const ABI_MAJOR: u32 = 1;
/// Current minor C ABI version for append-only backwards-compatible additions.
pub const ABI_MINOR: u32 = 1;

/// Opaque 64-bit generational handle passed across the C ABI boundary.
pub const AEHandle = u64;

/// Fixed-width status codes returned across the C ABI boundary (matches `AEStatus` in `engine_extension.h`).
pub const AEStatus = enum(i32) {
    ok = 0,
    err = 1,
    unsupported_abi = 2,
    missing_service = 3,
    invalid_handle = 4,
    permission_denied = 5,
    busy = 6,
};

/// Non-owning UTF-8 string slice passed across the C ABI; not guaranteed to be NUL-terminated.
pub const AEStringView = extern struct {
    data: ?[*]const u8,
    length: usize,

    /// Wraps a Zig byte slice as a non-owning `AEStringView`.
    pub fn fromSlice(s: []const u8) AEStringView {
        return .{ .data = s.ptr, .length = s.len };
    }

    /// Returns the viewed byte slice, or an empty slice if `data` is `null`.
    pub fn toSlice(self: AEStringView) []const u8 {
        if (self.data) |ptr| {
            return ptr[0..self.length];
        }
        return "";
    }
};

/// C ABI host capability table passed to `AEPluginApi.load` for logging and service lookup.
pub const AEHostApi = extern struct {
    struct_size: u32,
    abi_major: u32,
    abi_minor: u32,
    host_context: ?*anyopaque,
    log: ?*const fn (host_context: ?*anyopaque, level: u32, message: AEStringView) callconv(.c) void,
    get_service: ?*const fn (
        host_context: ?*anyopaque,
        service_id: AEStringView,
        requested_major: u32,
        out_service_api: *?*const anyopaque,
        out_api_size: *u32,
    ) callconv(.c) i32,
    /// Registers a plugin-owned service during `start`; the host revokes it before `stop`.
    register_service: ?*const fn (
        host_context: ?*anyopaque,
        service_id: AEStringView,
        major_version: u32,
        minor_version: u32,
        service_api: ?*const anyopaque,
        service_api_size: u32,
        exclusive: u32,
    ) callconv(.c) i32,
};

/// C ABI plugin entrypoint descriptor (`load` -> `start` -> `stop` -> `unload`).
pub const AEPluginApi = extern struct {
    struct_size: u32,
    abi_major: u32,
    abi_minor: u32,
    plugin_id: AEStringView,
    load: ?*const fn (host: *const AEHostApi, out_state: *?*anyopaque) callconv(.c) i32,
    start: ?*const fn (state: ?*anyopaque) callconv(.c) i32,
    stop: ?*const fn (state: ?*anyopaque) callconv(.c) void,
    unload: ?*const fn (state: ?*anyopaque) callconv(.c) void,
};

/// C ABI v1 function table for ECS world operations (`engine.world/1`).
pub const AEWorldApiV1 = extern struct {
    struct_size: u32,
    abi_major: u32,
    world_context: ?*anyopaque,
    spawn: ?*const fn (world_context: ?*anyopaque, out_entity: *AEHandle) callconv(.c) i32,
    despawn: ?*const fn (world_context: ?*anyopaque, entity: AEHandle) callconv(.c) i32,
    is_alive: ?*const fn (world_context: ?*anyopaque, entity: AEHandle) callconv(.c) u32,
    entity_count: ?*const fn (world_context: ?*anyopaque) callconv(.c) usize,
};

/// C ABI v1 function table for posting events to the host `EventBus` (`engine.events/1`).
pub const AEEventsApiV1 = extern struct {
    struct_size: u32,
    abi_major: u32,
    events_context: ?*anyopaque,
    post: ?*const fn (events_context: ?*anyopaque, name: AEStringView, payload: AEStringView, entity: AEHandle) callconv(.c) i32,
};

/// C ABI reflection field descriptor passed to `AEReflectionApiV1.register_component_schema`.
pub const AEFieldDescriptor = extern struct {
    name: AEStringView,
    field_type: u32,
};

/// C ABI v1 function table for plugin-owned component schema registration (`engine.reflection/1`).
pub const AEReflectionApiV1 = extern struct {
    struct_size: u32,
    abi_major: u32,
    reflection_context: ?*anyopaque,
    register_component_schema: ?*const fn (
        reflection_context: ?*anyopaque,
        owner_plugin_id: AEStringView,
        namespace_name: AEStringView,
        type_name: AEStringView,
        version: u32,
        storage_policy: u32,
        fields: ?[*]const AEFieldDescriptor,
        field_count: usize,
        out_schema_id: ?*u64,
    ) callconv(.c) i32,
};

/// Entrypoint function signature (`ae_plugin_entry`) exported by native plugins.
pub const AEPluginEntryFn = *const fn () callconv(.c) ?*const AEPluginApi;

/// Generational handle identifying a loaded plugin slot within a `PluginHost`.
pub const PluginHandle = packed struct(u64) {
    index: u32,
    generation: u32,
};

/// Host-side bookkeeping record for a loaded native or statically linked plugin.
pub const LoadedPlugin = struct {
    plugin_id: []const u8,
    owner_id: u64,
    generation: u32,
    lib: ?NativeLib,
    api: *const AEPluginApi,
    state: ?*anyopaque,
    started: bool,
    active: bool,
};

const ServiceDependency = struct { consumer: u64, provider: u64 };

/// Borrowed engine subsystems exposed to loaded C ABI plugins by `PluginHost`.
pub const HostContext = struct {
    world: *world_mod.World,
    diagnostics: *diagnostics_mod.Diagnostics,
    services: *service_mod.ServiceRegistry,
    events: *events_mod.EventBus,
    reflection: *reflection_mod.TypeRegistry,
};

/// Manages C ABI plugin lifecycles, v1 host service tables, and owner-scoped cleanup on unload.
pub const PluginHost = struct {
    allocator: std.mem.Allocator,
    host_ctx: HostContext,
    host_api: AEHostApi,
    world_api: AEWorldApiV1,
    events_api: AEEventsApiV1,
    reflection_api: AEReflectionApiV1,
    plugins: std.ArrayList(LoadedPlugin),
    dependencies: std.ArrayList(ServiceDependency) = .empty,
    active_start_owner: ?u64 = null,
    active_lookup_owner: ?u64 = null,

    /// Allocates a `PluginHost` and registers `engine.world`, `engine.events`, and `engine.reflection` v1 services.
    /// Caller owns the returned pointer and must release it with `deinit()`.
    pub fn init(
        allocator: std.mem.Allocator,
        world: *world_mod.World,
        diagnostics: *diagnostics_mod.Diagnostics,
        services: *service_mod.ServiceRegistry,
        events: *events_mod.EventBus,
        reflection: *reflection_mod.TypeRegistry,
    ) !*PluginHost {
        const self = try allocator.create(PluginHost);
        errdefer allocator.destroy(self);

        self.* = .{
            .allocator = allocator,
            .host_ctx = .{
                .world = world,
                .diagnostics = diagnostics,
                .services = services,
                .events = events,
                .reflection = reflection,
            },
            .host_api = undefined,
            .world_api = undefined,
            .events_api = undefined,
            .reflection_api = undefined,
            .plugins = .empty,
        };
        self.host_api = .{
            .struct_size = @sizeOf(AEHostApi),
            .abi_major = ABI_MAJOR,
            .abi_minor = ABI_MINOR,
            .host_context = self,
            .log = hostLogCallback,
            .get_service = hostGetServiceCallback,
            .register_service = hostRegisterServiceCallback,
        };
        self.world_api = .{
            .struct_size = @sizeOf(AEWorldApiV1),
            .abi_major = ABI_MAJOR,
            .world_context = world,
            .spawn = cWorldSpawn,
            .despawn = cWorldDespawn,
            .is_alive = cWorldIsAlive,
            .entity_count = cWorldEntityCount,
        };
        self.events_api = .{
            .struct_size = @sizeOf(AEEventsApiV1),
            .abi_major = ABI_MAJOR,
            .events_context = events,
            .post = cEventsPost,
        };
        self.reflection_api = .{
            .struct_size = @sizeOf(AEReflectionApiV1),
            .abi_major = ABI_MAJOR,
            .reflection_context = self,
            .register_component_schema = cRegisterComponentSchema,
        };

        try services.register(.{
            .capability = "engine.world",
            .major_version = 1,
            .provider_id = "core.world.c_abi_v1",
            .owner_id = 1,
            .exclusive = true,
            .api_ptr = &self.world_api,
            .api_size = @sizeOf(AEWorldApiV1),
        });
        errdefer _ = services.unregisterByOwner(1);

        try services.register(.{
            .capability = "engine.events",
            .major_version = 1,
            .provider_id = "core.events.c_abi_v1",
            .owner_id = 1,
            .exclusive = true,
            .api_ptr = &self.events_api,
            .api_size = @sizeOf(AEEventsApiV1),
        });

        try services.register(.{
            .capability = "engine.reflection",
            .major_version = 1,
            .provider_id = "core.reflection.c_abi_v1",
            .owner_id = 1,
            .exclusive = true,
            .api_ptr = &self.reflection_api,
            .api_size = @sizeOf(AEReflectionApiV1),
        });

        return self;
    }

    fn cWorldSpawn(raw_world: ?*anyopaque, out_entity: *AEHandle) callconv(.c) i32 {
        const w: *world_mod.World = @ptrCast(@alignCast(raw_world orelse return @backingInt(AEStatus.err)));
        const e = w.spawn() catch return @backingInt(AEStatus.err);
        out_entity.* = e.toU64();
        return @backingInt(AEStatus.ok);
    }

    fn cWorldDespawn(raw_world: ?*anyopaque, entity: AEHandle) callconv(.c) i32 {
        const w: *world_mod.World = @ptrCast(@alignCast(raw_world orelse return @backingInt(AEStatus.err)));
        const ok = w.despawn(world_mod.EntityHandle.fromU64(entity)) catch return @backingInt(AEStatus.err);
        return if (ok) @backingInt(AEStatus.ok) else @backingInt(AEStatus.invalid_handle);
    }

    fn cWorldIsAlive(raw_world: ?*anyopaque, entity: AEHandle) callconv(.c) u32 {
        const w: *world_mod.World = @ptrCast(@alignCast(raw_world orelse return 0));
        return if (w.isAlive(world_mod.EntityHandle.fromU64(entity))) 1 else 0;
    }

    fn cWorldEntityCount(raw_world: ?*anyopaque) callconv(.c) usize {
        const w: *world_mod.World = @ptrCast(@alignCast(raw_world orelse return 0));
        return w.entity_count;
    }

    fn cEventsPost(raw_events: ?*anyopaque, name: AEStringView, payload: AEStringView, entity: AEHandle) callconv(.c) i32 {
        const bus: *events_mod.EventBus = @ptrCast(@alignCast(raw_events orelse return @backingInt(AEStatus.err)));
        bus.post(.{
            .name = name.toSlice(),
            .payload = payload.toSlice(),
            .entity_handle = entity,
        }) catch return @backingInt(AEStatus.err);
        return @backingInt(AEStatus.ok);
    }

    fn fieldTypeFromC(raw: u32) ?reflection_mod.FieldType {
        return switch (raw) {
            0 => .bool_t,
            1 => .i32_t,
            2 => .i64_t,
            3 => .u32_t,
            4 => .u64_t,
            5 => .f32_t,
            6 => .f64_t,
            7 => .vec2_t,
            8 => .vec3_t,
            9 => .vec4_t,
            10 => .enum_u32_t,
            11 => .entity_ref_t,
            12 => .asset_ref_t,
            13 => .fixed_str64_t,
            else => null,
        };
    }

    fn storagePolicyFromC(raw: u32) ?reflection_mod.StoragePolicy {
        return switch (raw) {
            0 => .blittable,
            1 => .managed_handle,
            2 => .blob,
            else => null,
        };
    }

    fn cRegisterComponentSchema(
        raw_ctx: ?*anyopaque,
        owner_plugin_id: AEStringView,
        namespace_name: AEStringView,
        type_name: AEStringView,
        version: u32,
        storage_policy: u32,
        fields: ?[*]const AEFieldDescriptor,
        field_count: usize,
        out_schema_id: ?*u64,
    ) callconv(.c) i32 {
        const self: *PluginHost = @ptrCast(@alignCast(raw_ctx orelse return @backingInt(AEStatus.err)));
        const pid_slice = owner_plugin_id.toSlice();
        var owner_id: ?u64 = null;
        for (self.plugins.items) |p| {
            if (p.active and std.mem.eql(u8, p.plugin_id, pid_slice)) {
                owner_id = p.owner_id;
                break;
            }
        }
        const resolved_owner = owner_id orelse return @backingInt(AEStatus.invalid_handle);
        const storage = storagePolicyFromC(storage_policy) orelse return @backingInt(AEStatus.err);
        if (field_count > 0 and fields == null) return @backingInt(AEStatus.err);

        const ns_slice = namespace_name.toSlice();
        const name_slice = type_name.toSlice();
        if (ns_slice.len == 0 or name_slice.len == 0) return @backingInt(AEStatus.err);

        const zig_fields = self.allocator.alloc(reflection_mod.FieldDescriptor, field_count) catch {
            return @backingInt(AEStatus.err);
        };
        defer self.allocator.free(zig_fields);

        if (field_count > 0) {
            const c_fields = fields.?[0..field_count];
            for (c_fields, 0..) |cf, i| {
                const ft = fieldTypeFromC(cf.field_type) orelse return @backingInt(AEStatus.err);
                zig_fields[i] = .{
                    .name = cf.name.toSlice(),
                    .field_type = ft,
                };
            }
        }

        const schema = self.host_ctx.reflection.registerSchemaWithOwner(
            resolved_owner,
            ns_slice,
            name_slice,
            version,
            storage,
            zig_fields,
        ) catch return @backingInt(AEStatus.err);

        if (out_schema_id) |out_ptr| out_ptr.* = schema.schema_id;
        return @backingInt(AEStatus.ok);
    }

    /// Unloads all active plugins in reverse order, unregisters host C ABI services, and frees the `PluginHost`.
    pub fn deinit(self: *PluginHost) void {
        // Unload consumers before providers, using reverse allocation order for unrelated plugins.
        while (true) {
            var candidate: ?usize = null;
            for (self.plugins.items, 0..) |plugin, i| {
                if (!plugin.active or self.hasConsumers(plugin.owner_id)) continue;
                if (candidate == null or plugin.owner_id > self.plugins.items[candidate.?].owner_id) candidate = i;
            }
            const i = candidate orelse break;
            _ = self.unloadPlugin(.{ .index = @intCast(i), .generation = self.plugins.items[i].generation });
        }
        // Defensive shutdown for an unexpected dependency cycle.
        for (self.plugins.items, 0..) |plugin, i| {
            if (plugin.active) {
                self.removeConsumerDependencies(plugin.owner_id);
                self.removeProviderDependencies(plugin.owner_id);
                _ = self.unloadPlugin(.{ .index = @intCast(i), .generation = plugin.generation });
            }
        }
        self.dependencies.deinit(self.allocator);
        _ = self.host_ctx.services.unregisterByOwner(1);
        self.plugins.deinit(self.allocator);
        self.allocator.destroy(self);
    }

    fn hostLogCallback(raw_ctx: ?*anyopaque, level_raw: u32, message: AEStringView) callconv(.c) void {
        const self: *PluginHost = @ptrCast(@alignCast(raw_ctx orelse return));
        const level: diagnostics_mod.LogLevel = switch (level_raw) {
            0 => .debug,
            1 => .info,
            2 => .warn,
            else => .err,
        };
        self.host_ctx.diagnostics.log(level, "c_plugin", message.toSlice()) catch {};
    }

    fn hostGetServiceCallback(
        raw_ctx: ?*anyopaque,
        service_id: AEStringView,
        requested_major: u32,
        out_service_api: *?*const anyopaque,
        out_api_size: *u32,
    ) callconv(.c) i32 {
        const self: *PluginHost = @ptrCast(@alignCast(raw_ctx orelse return @backingInt(AEStatus.err)));
        const entry = self.host_ctx.services.getService(service_id.toSlice(), requested_major) catch {
            return @backingInt(AEStatus.missing_service);
        };
        if (self.active_lookup_owner) |consumer| {
            if (consumer != entry.owner_id and entry.owner_id >= (1 << 32)) {
                var exists = false;
                for (self.dependencies.items) |dep| {
                    if (dep.consumer == consumer and dep.provider == entry.owner_id) exists = true;
                }
                if (!exists) self.dependencies.append(self.allocator, .{ .consumer = consumer, .provider = entry.owner_id }) catch
                    return @backingInt(AEStatus.err);
            }
        }
        out_service_api.* = entry.api_ptr;
        out_api_size.* = entry.api_size;
        return @backingInt(AEStatus.ok);
    }

    fn hostRegisterServiceCallback(
        raw_ctx: ?*anyopaque,
        service_id: AEStringView,
        major_version: u32,
        minor_version: u32,
        service_api: ?*const anyopaque,
        service_api_size: u32,
        exclusive: u32,
    ) callconv(.c) i32 {
        const self: *PluginHost = @ptrCast(@alignCast(raw_ctx orelse return @backingInt(AEStatus.err)));
        const owner_id = self.active_start_owner orelse return @backingInt(AEStatus.permission_denied);
        const id = service_id.toSlice();
        const api = service_api orelse return @backingInt(AEStatus.err);
        if (id.len == 0 or major_version == 0 or service_api_size == 0 or exclusive > 1) return @backingInt(AEStatus.err);
        var provider_id: ?[]const u8 = null;
        for (self.plugins.items) |plugin| {
            if (plugin.active and plugin.owner_id == owner_id) {
                provider_id = plugin.plugin_id;
                break;
            }
        }
        const provider = provider_id orelse return @backingInt(AEStatus.invalid_handle);
        self.host_ctx.services.register(.{
            .capability = id,
            .major_version = major_version,
            .minor_version = minor_version,
            .provider_id = provider,
            .owner_id = owner_id,
            .exclusive = exclusive != 0,
            .api_ptr = api,
            .api_size = service_api_size,
        }) catch return @backingInt(AEStatus.err);
        return @backingInt(AEStatus.ok);
    }

    /// Validates `struct_size`, `abi_major`, and required lifecycle callbacks before invoking a plugin.
    /// A `struct_size` below `sizeof(AEPluginApi)` is rejected as `.unsupported_abi` before any field is read.
    /// A larger `struct_size` is accepted and the bytes beyond the known layout are ignored, never read.
    pub fn validatePluginApi(api: *const AEPluginApi) AEStatus {
        // Check prefix size before dereferencing full struct
        if (api.struct_size < @sizeOf(AEPluginApi)) return .unsupported_abi;
        if (api.abi_major != ABI_MAJOR) return .unsupported_abi;
        if (api.load == null or api.start == null or api.stop == null or api.unload == null) {
            return .unsupported_abi;
        }
        return .ok;
    }

    /// Opens a shared library plugin and resolves `ae_plugin_entry`.
    /// Note: On POSIX/Linux, host binaries loading `libc`-linked C plugins must be
    /// built with `.link_libc = true` so `dlopen` performs full dynamic relocations.
    pub fn loadSharedLibrary(self: *PluginHost, path: []const u8) !PluginHandle {
        var lib = try NativeLib.open(path);
        errdefer lib.close();

        const entry_fn = lib.lookup(AEPluginEntryFn, "ae_plugin_entry") orelse return error.MissingEntrySymbol;
        const api = entry_fn() orelse return error.InvalidPluginApi;
        return self.loadFromApi(api, lib);
    }

    /// Converts a raw C ABI `i32` status code to `AEStatus`, mapping unknown codes to `.err`.
    pub fn statusFromInt(rc: i32) AEStatus {
        return switch (rc) {
            0 => .ok,
            1 => .err,
            2 => .unsupported_abi,
            3 => .missing_service,
            4 => .invalid_handle,
            5 => .permission_denied,
            6 => .busy,
            else => .err,
        };
    }

    /// Validates `api`, calls `api.load`, and registers the plugin (taking ownership of `lib` on success).
    /// Returns `error.UnsupportedAbi`, `error.PluginMissingService`, or `error.PluginLoadFailed` as applicable.
    pub fn loadFromApi(self: *PluginHost, api: *const AEPluginApi, lib: ?NativeLib) !PluginHandle {
        const status = validatePluginApi(api);
        if (status != .ok) return error.UnsupportedAbi;

        const plugin_id = api.plugin_id.toSlice();
        if (plugin_id.len == 0) return error.InvalidPluginId;
        for (self.plugins.items) |plugin| {
            if (plugin.active and std.mem.eql(u8, plugin.plugin_id, plugin_id)) return error.DuplicatePluginId;
        }
        const owner_id = @import("runtime_owner.zig").allocate();
        errdefer self.removeConsumerDependencies(owner_id);
        const previous_lookup = self.active_lookup_owner;
        self.active_lookup_owner = owner_id;
        defer self.active_lookup_owner = previous_lookup;
        var state: ?*anyopaque = null;
        const load_rc = api.load.?(&self.host_api, &state);
        if (load_rc != @backingInt(AEStatus.ok)) {
            api.unload.?(state);
            if (statusFromInt(load_rc) == .missing_service) {
                std.debug.print("Native plugin '{s}' could not load because a required service is unavailable.\n", .{api.plugin_id.toSlice()});
                return error.PluginMissingService;
            }
            return error.PluginLoadFailed;
        }
        errdefer api.unload.?(state);

        const id_copy = try self.allocator.dupe(u8, api.plugin_id.toSlice());
        errdefer self.allocator.free(id_copy);

        var idx: u32 = @intCast(self.plugins.items.len);
        for (self.plugins.items, 0..) |slot, i| {
            if (!slot.active and slot.generation != 0) {
                idx = @intCast(i);
                break;
            }
        }
        const generation = if (idx < self.plugins.items.len) self.plugins.items[idx].generation else 1;
        const loaded = LoadedPlugin{
            .plugin_id = id_copy,
            .owner_id = owner_id,
            .generation = generation,
            .lib = lib,
            .api = api,
            .state = state,
            .started = false,
            .active = true,
        };
        if (idx < self.plugins.items.len) {
            self.plugins.items[idx] = loaded;
        } else {
            try self.plugins.append(self.allocator, loaded);
        }

        return .{ .index = idx, .generation = generation };
    }

    /// Invokes `api.start` for a loaded plugin; returns `.ok` if already started or `.invalid_handle` if stale.
    pub fn startPlugin(self: *PluginHost, handle: PluginHandle) AEStatus {
        const plugin = self.getPluginMut(handle) orelse return .invalid_handle;
        if (plugin.started) return .ok;
        const previous_owner = self.active_start_owner;
        self.active_start_owner = plugin.owner_id;
        const previous_lookup = self.active_lookup_owner;
        self.active_lookup_owner = plugin.owner_id;
        defer self.active_lookup_owner = previous_lookup;
        defer self.active_start_owner = previous_owner;
        const rc = plugin.api.start.?(plugin.state);
        const st = statusFromInt(rc);
        if (st != .ok) {
            _ = self.host_ctx.events.unsubscribeByOwner(plugin.owner_id);
            _ = self.host_ctx.services.unregisterByOwner(plugin.owner_id);
            _ = self.host_ctx.reflection.unregisterByOwner(plugin.owner_id);
            return st;
        }
        plugin.started = true;
        return .ok;
    }

    fn hasConsumers(self: *const PluginHost, owner: u64) bool {
        for (self.dependencies.items) |dep| {
            if (dep.provider == owner) return true;
        }
        return false;
    }

    fn removeConsumerDependencies(self: *PluginHost, owner: u64) void {
        var i: usize = 0;
        while (i < self.dependencies.items.len) {
            if (self.dependencies.items[i].consumer == owner) {
                _ = self.dependencies.swapRemove(i);
            } else i += 1;
        }
    }

    fn removeProviderDependencies(self: *PluginHost, owner: u64) void {
        var i: usize = 0;
        while (i < self.dependencies.items.len) {
            if (self.dependencies.items[i].provider == owner) {
                _ = self.dependencies.swapRemove(i);
            } else i += 1;
        }
    }

    /// Revokes plugin-owned event subscriptions, services, and schemas, then runs `stop` -> `unload` and closes `lib`.
    /// The plugin is marked inactive before `stop` runs, so registrations attempted from `stop` or `unload`
    /// are rejected (`AEStatus.invalid_handle` for schemas, `AEStatus.permission_denied` for services).
    /// No plugin callback runs once this returns; a stale handle returns `AEStatus.invalid_handle`.
    pub fn unloadPlugin(self: *PluginHost, handle: PluginHandle) AEStatus {
        const plugin = self.getPluginMut(handle) orelse return .invalid_handle;
        if (self.hasConsumers(plugin.owner_id)) return .permission_denied;
        self.removeConsumerDependencies(plugin.owner_id);
        // Inactive first: schema registration resolves its owner through `active`.
        plugin.active = false;

        // Quiesce: revoke event subscriptions, services, and reflection schemas owned by this plugin first.
        _ = self.host_ctx.events.unsubscribeByOwner(plugin.owner_id);
        _ = self.host_ctx.services.unregisterByOwner(plugin.owner_id);
        _ = self.host_ctx.reflection.unregisterByOwner(plugin.owner_id);

        if (plugin.started) {
            plugin.api.stop.?(plugin.state);
            plugin.started = false;
        }
        plugin.api.unload.?(plugin.state);
        plugin.state = null;
        plugin.generation +%= 1;

        if (plugin.plugin_id.len > 0) {
            self.allocator.free(plugin.plugin_id);
            plugin.plugin_id = &.{};
        }

        if (plugin.lib) |*dynlib| {
            dynlib.close();
            plugin.lib = null;
        }
        return .ok;
    }

    /// Resolves `handle` to a mutable `LoadedPlugin`, returning `null` if out of bounds, inactive, or stale.
    pub fn getPluginMut(self: *PluginHost, handle: PluginHandle) ?*LoadedPlugin {
        if (handle.index >= self.plugins.items.len) return null;
        const plugin = &self.plugins.items[handle.index];
        if (!plugin.active or plugin.generation != handle.generation) return null;
        return plugin;
    }
};
