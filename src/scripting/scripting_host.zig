//! Optional Scripting Host Protocol (`official.script.host`).
//!
//! Provides `ScriptingHost` (`engine.script.host/1`), allowing multiple independent
//! scripting language runtimes (e.g., Lua, Python, QuickJS) to coexist without
//! introducing any language-specific branches into `src/core/`.
//!
//! Safety & Ownership:
//! - Scripts interact with the engine through `ScriptEngineBridge` using opaque handles.
//! - `ScriptModuleHandle` includes a runtime/module generation that is invalidated on unload.
//! - Destroying a runtime automatically revokes all `EventBus` subscriptions it owns.

const std = @import("std");
const engine = @import("engine");

/// Language-neutral API registry (descriptors, values, validated invocation, events).
pub const api = @import("script_api.zig");
pub const ApiRegistry = api.ApiRegistry;
/// Reflection-backed DTOs, property bindings and typed snapshots built on `api`.
pub const reflect = @import("script_reflect.zig");
const builtin_api = @import("script_api_builtin.zig");

pub const MODULE_OWNER_ID: u64 = 2005;

pub const RuntimeDescriptor = struct {
    language_id: []const u8,
    language_version: []const u8,
    api_version: u32 = 1,
    supports_hot_reload: bool = true,
    thread_affinity: engine.scheduler.ThreadAffinity = .main,
};

pub const ScriptModuleHandle = packed struct(u64) {
    runtime_idx: u16,
    module_idx: u16,
    generation: u32,
};

pub const ScriptResult = struct {
    ok: bool,
    error_message: []const u8 = "",
    missing_function: bool = false,
};

pub const ScriptRect = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    r: f32 = 1.0,
    g: f32 = 1.0,
    b: f32 = 1.0,
    a: f32 = 1.0,
};

pub const ScriptDrawQueue = struct {
    allocator: std.mem.Allocator,
    rects: std.ArrayList(ScriptRect),

    pub fn init(allocator: std.mem.Allocator) ScriptDrawQueue {
        return .{ .allocator = allocator, .rects = .empty };
    }

    pub fn deinit(self: *ScriptDrawQueue) void {
        self.rects.deinit(self.allocator);
    }

    pub fn clear(self: *ScriptDrawQueue) void {
        self.rects.clearRetainingCapacity();
    }
};

pub const ScriptInputState = struct {
    mouse_x: f32 = 0.0,
    mouse_y: f32 = 0.0,
    mouse_left_down: bool = false,
    mouse_left_clicked: bool = false,
    keys_down: [256]bool = @splat(false),
};

/// Handle-based bridge exposed to scripting runtimes without leaking raw ECS pointers.
pub const ScriptEngineBridge = struct {
    app: *engine.App,
    owner_id: u64,
    /// Shared language-neutral API registry.
    api: *ApiRegistry,
    /// Owner id of the script currently loading or running (0 outside script execution). Event
    /// subscriptions made through the API are tied to it and revoked on unload/reload.
    active_owner: u64 = 0,

    /// Invokes a registered API function by stable id. `arena` owns temporary allocations and the
    /// returned value; reset it after copying the result. Never raises Zig errors.
    pub fn callApi(self: *ScriptEngineBridge, arena: std.mem.Allocator, id: u64, args: []const api.Value, phase: api.Phase) api.CallOutcome {
        return self.api.call(arena, .{ .thread = .main, .phase = phase, .caller_owner = self.active_owner }, id, args);
    }

    /// Subscribes to a registered API event for the active script (or the runtime when no script
    /// is active). The sink receives a copied payload valid only during the call.
    pub fn subscribeApiEvent(self: *ScriptEngineBridge, qualified: []const u8, sink: api.EventSink, user_data: ?*anyopaque) !api.SubscriptionHandle {
        const owner = if (self.active_owner != 0) self.active_owner else self.owner_id;
        return self.api.subscribe(owner, qualified, sink, user_data);
    }

    pub fn spawnEntity(self: *ScriptEngineBridge) !u64 {
        const e = try self.app.world.spawn();
        return e.toU64();
    }

    pub fn isEntityAlive(self: *const ScriptEngineBridge, raw_handle: u64) bool {
        return self.app.world.isAlive(engine.EntityHandle.fromU64(raw_handle));
    }

    pub fn postEvent(self: *ScriptEngineBridge, name: []const u8, payload: []const u8, entity_handle: u64) !void {
        try self.app.commands.emit(.{
            .name = name,
            .payload = payload,
            .entity_handle = entity_handle,
        });
    }

    pub fn subscribeEvent(
        self: *ScriptEngineBridge,
        name: []const u8,
        cb: engine.events.EventCallback,
        user_data: ?*anyopaque,
    ) !engine.events.SubscriptionId {
        const owner = if (self.active_owner != 0) self.active_owner else self.owner_id;
        return self.app.events.subscribe(owner, name, cb, user_data);
    }

    pub fn log(self: *ScriptEngineBridge, level: engine.LogLevel, msg: []const u8) !void {
        try self.app.diagnostics.log(level, "script", msg);
    }

    pub fn drawRect(self: *ScriptEngineBridge, rect: ScriptRect) !void {
        const q = self.app.resources.get(ScriptDrawQueue) orelse return;
        try q.rects.append(q.allocator, rect);
    }

    pub fn clearDrawQueue(self: *ScriptEngineBridge) void {
        if (self.app.resources.get(ScriptDrawQueue)) |q| {
            q.clear();
        }
    }

    pub fn isKeyDown(self: *const ScriptEngineBridge, scancode: u8) bool {
        const inp = self.app.resources.get(ScriptInputState) orelse return false;
        return inp.keys_down[scancode];
    }

    pub fn mouseX(self: *const ScriptEngineBridge) f32 {
        const inp = self.app.resources.get(ScriptInputState) orelse return 0.0;
        return inp.mouse_x;
    }

    pub fn mouseY(self: *const ScriptEngineBridge) f32 {
        const inp = self.app.resources.get(ScriptInputState) orelse return 0.0;
        return inp.mouse_y;
    }

    pub fn isMouseDown(self: *const ScriptEngineBridge) bool {
        const inp = self.app.resources.get(ScriptInputState) orelse return false;
        return inp.mouse_left_down;
    }

    pub fn wasMouseClicked(self: *const ScriptEngineBridge) bool {
        const inp = self.app.resources.get(ScriptInputState) orelse return false;
        return inp.mouse_left_clicked;
    }
};

/// One generated editor-support file (for example a type stub). Release with
/// `RuntimeProviderVTable.free_typings`.
pub const TypingFile = struct {
    /// Relative, forward-slash path below the typings output directory.
    path: []u8,
    content: []u8,
};

/// Typing files produced by one runtime, tagged with its language id.
pub const RuntimeTypings = struct {
    language_id: []const u8,
    files: []TypingFile,
    /// Identifies the runtime whose `free_typings` function owns `files`.
    provider_index: u16,
};

pub const RuntimeProviderVTable = struct {
    create: *const fn (allocator: std.mem.Allocator, bridge: *ScriptEngineBridge) anyerror!*anyopaque,
    load: *const fn (runtime_state: *anyopaque, source_name: []const u8, source: []const u8) anyerror!u64,
    invoke: *const fn (runtime_state: *anyopaque, script_id: u64, fn_name: []const u8, arg: []const u8) ScriptResult,
    unload: *const fn (runtime_state: *anyopaque, script_id: u64) void,
    destroy: *const fn (runtime_state: *anyopaque, allocator: std.mem.Allocator) void,
    /// Optional: true when the loaded script defines callable `fn_name`. Needed for reload
    /// entry-point validation.
    has_function: ?*const fn (runtime_state: *anyopaque, script_id: u64, fn_name: []const u8) bool = null,
    /// Optional: serializes explicitly declared script state; the result is allocator-owned.
    export_state: ?*const fn (runtime_state: *anyopaque, script_id: u64, allocator: std.mem.Allocator) anyerror!?[]u8 = null,
    /// Optional: restores `bytes` of `schema` into a freshly loaded script. Must fail on a schema
    /// mismatch instead of restoring arbitrary VM objects.
    import_state: ?*const fn (runtime_state: *anyopaque, script_id: u64, schema: []const u8, bytes: []const u8) anyerror!void = null,
    /// Optional: derives editor-support files from the shared API registry. The SDK never
    /// interprets the output; `zengy script typings` only writes it below one directory.
    generate_typings: ?*const fn (allocator: std.mem.Allocator, registry: *const ApiRegistry) anyerror![]TypingFile = null,
    /// Releases the result of `generate_typings`. Required when `generate_typings` is set.
    free_typings: ?*const fn (allocator: std.mem.Allocator, files: []const TypingFile) void = null,
};

/// What the host does when a script invocation fails.
pub const ErrorPolicy = enum {
    /// Return the failure to the caller and keep the script active (default).
    propagate,
    /// Return the failure and disable the script until it is reloaded.
    disable_script,
};

pub const ReloadStage = enum { stale_handle, load, entry_point, state, state_schema, unsupported };

pub const ReloadOptions = struct {
    /// Functions that must exist in the new module before it replaces the old one.
    entry_points: []const []const u8 = &.{},
    /// Schema id of the state carried across the reload; null discards state.
    state_schema: ?[]const u8 = null,
};

pub const ReloadResult = union(enum) {
    /// New handle; the previous handle is now stale.
    ok: ScriptModuleHandle,
    /// The previous module is still live and unchanged.
    failed: struct { stage: ReloadStage, message: []const u8 },
};

const RegisteredRuntime = struct {
    descriptor: RuntimeDescriptor,
    vtable: RuntimeProviderVTable,
    state: *anyopaque,
    bridge: *ScriptEngineBridge,
    generation: u32,
    active: bool,
    /// True while `destroyRuntime` releases the scripts, so provider callbacks cannot start it again or load more.
    destroying: bool = false,
};

const LoadedScript = struct {
    runtime_idx: u16,
    internal_id: u64,
    /// Slot generation; monotonic across reuse so stale handles never become valid again.
    generation: u32,
    /// Runtime generation at load time; a destroyed runtime invalidates the script.
    runtime_generation: u32,
    /// Owner id for API event subscriptions made by this script.
    owner_id: u64,
    active: bool,
    disabled: bool = false,
};

const PendingReload = struct {
    handle: ScriptModuleHandle,
    source_name: []u8,
    source: []u8,
    options_entry_points: [][]u8,
    options_schema: ?[]u8,
};

/// Owns the registered runtimes and their loaded scripts.
///
/// Provider callbacks may call back into the host: a running script can load, reload or unload scripts, register
/// runtimes, or destroy its own runtime. The host therefore copies what it needs before each callback and finds the
/// script and the runtime again afterwards. A provider whose runtime is destroyed by its own callback must not touch
/// its state after that call returns.
pub const ScriptingHost = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    runtimes: std.ArrayList(RegisteredRuntime),
    scripts: std.ArrayList(LoadedScript),
    /// Shared API registry; resolved from the app resources (or created and owned by the host)
    /// when the first runtime registers.
    api_registry: ?*ApiRegistry = null,
    owned_registry: ?*ApiRegistry = null,
    error_policy: ErrorPolicy = .propagate,
    pending_reloads: std.ArrayList(PendingReload) = .empty,
    draining_reloads: bool = false,
    /// Reports each applied reload (handle requested, outcome); optional.
    reload_sink: ?*const fn (user_data: ?*anyopaque, requested: ScriptModuleHandle, result: ReloadResult) void = null,
    reload_sink_data: ?*anyopaque = null,

    pub fn init(allocator: std.mem.Allocator, app: *engine.App) ScriptingHost {
        return .{
            .allocator = allocator,
            .app = app,
            .runtimes = .empty,
            .scripts = .empty,
        };
    }

    pub fn deinit(self: *ScriptingHost) void {
        // By index: a provider can register a runtime while another one is destroyed.
        var idx: usize = 0;
        while (idx < self.runtimes.items.len) : (idx += 1) self.destroyRuntime(@intCast(idx));
        self.runtimes.deinit(self.allocator);
        self.scripts.deinit(self.allocator);
        for (self.pending_reloads.items) |*pending| freePending(self.allocator, pending);
        self.pending_reloads.deinit(self.allocator);
        if (self.owned_registry) |registry| {
            registry.deinit();
            self.app.allocator.destroy(registry);
        }
    }

    /// Collects typing files from every active runtime that provides a generator. Free the
    /// result with `freeTypings`.
    pub fn generateTypings(self: *ScriptingHost, allocator: std.mem.Allocator) ![]RuntimeTypings {
        const registry = try self.apiRegistry();
        var out: std.ArrayList(RuntimeTypings) = .empty;
        errdefer {
            for (out.items) |item| self.freeRuntimeTypings(allocator, item);
            out.deinit(allocator);
        }
        var runtime_index: usize = 0;
        while (runtime_index < self.runtimes.items.len) : (runtime_index += 1) {
            const rt = self.runtimes.items[runtime_index];
            if (!rt.active) continue;
            const generate = rt.vtable.generate_typings orelse continue;
            if (rt.vtable.free_typings == null) return error.MissingTypingsRelease;
            // Reserve before generation so a successful provider result can always be
            // transferred into the host-owned list without an allocation failure.
            try out.ensureUnusedCapacity(allocator, 1);
            const files = try generate(allocator, registry);
            out.appendAssumeCapacity(.{
                .language_id = rt.descriptor.language_id,
                .files = files,
                .provider_index = @intCast(runtime_index),
            });
        }
        return out.toOwnedSlice(allocator);
    }

    pub fn freeTypings(self: *ScriptingHost, allocator: std.mem.Allocator, typings: []RuntimeTypings) void {
        for (typings) |item| self.freeRuntimeTypings(allocator, item);
        allocator.free(typings);
    }

    fn freeRuntimeTypings(self: *ScriptingHost, allocator: std.mem.Allocator, item: RuntimeTypings) void {
        if (item.provider_index >= self.runtimes.items.len) return;
        if (self.runtimes.items[item.provider_index].vtable.free_typings) |release| release(allocator, item.files);
    }

    /// Returns the shared API registry, creating a host-owned one when no module provided it.
    pub fn apiRegistry(self: *ScriptingHost) !*ApiRegistry {
        if (self.api_registry) |existing| return existing;
        if (self.app.resources.get(ApiRegistry)) |existing| {
            self.api_registry = existing;
            return existing;
        }
        const created = try self.app.allocator.create(ApiRegistry);
        errdefer self.app.allocator.destroy(created);
        created.* = ApiRegistry.init(self.app.allocator, self.app);
        try builtin_api.register(created);
        self.owned_registry = created;
        self.api_registry = created;
        return created;
    }

    fn dropSubscriptions(self: *ScriptingHost, owner: u64) void {
        if (self.api_registry) |registry| {
            _ = registry.revokePendingCalls(owner);
            _ = registry.unsubscribeOwner(owner);
        }
        _ = self.app.events.unsubscribeByOwner(owner);
    }

    pub fn registerRuntime(
        self: *ScriptingHost,
        descriptor: RuntimeDescriptor,
        vtable: RuntimeProviderVTable,
    ) !u16 {
        const owner_id = engine.allocateRuntimeOwner();

        const api_registry = try self.apiRegistry();
        const bridge = try self.allocator.create(ScriptEngineBridge);
        errdefer self.allocator.destroy(bridge);
        bridge.* = .{ .app = self.app, .owner_id = owner_id, .api = api_registry };

        if (self.runtimes.items.len >= std.math.maxInt(u16)) return error.TooManyRuntimes;
        try self.runtimes.ensureUnusedCapacity(self.allocator, 1);
        const state = vtable.create(self.allocator, bridge) catch |err| {
            self.dropSubscriptions(owner_id);
            return err;
        };
        errdefer {
            self.dropSubscriptions(owner_id);
            vtable.destroy(state, self.allocator);
        }
        if (self.runtimes.items.len >= std.math.maxInt(u16)) return error.TooManyRuntimes;
        const idx: u16 = @intCast(self.runtimes.items.len);
        try self.runtimes.append(self.allocator, .{
            .descriptor = descriptor,
            .vtable = vtable,
            .state = state,
            .bridge = bridge,
            .generation = 1,
            .active = true,
        });
        return idx;
    }

    pub fn findRuntimeByLanguage(self: *const ScriptingHost, language_id: []const u8) ?u16 {
        for (self.runtimes.items, 0..) |rt, i| {
            if (rt.active and std.mem.eql(u8, rt.descriptor.language_id, language_id)) {
                return @intCast(i);
            }
        }
        return null;
    }

    fn allocateOwner(self: *ScriptingHost) u64 {
        _ = self;
        return engine.allocateRuntimeOwner();
    }

    fn slotFor(self: *ScriptingHost, runtime_idx: u16) !usize {
        for (self.scripts.items, 0..) |slot, i| {
            if (!slot.active) return i;
        }
        if (self.scripts.items.len >= std.math.maxInt(u16)) return error.TooManyScripts;
        try self.scripts.append(self.allocator, .{
            .runtime_idx = runtime_idx,
            .internal_id = 0,
            .generation = 0,
            .runtime_generation = 0,
            .owner_id = 0,
            .active = false,
        });
        return self.scripts.items.len - 1;
    }

    /// Whether the runtime a call started on still exists. Provider callbacks can destroy it.
    fn runtimeAlive(self: *const ScriptingHost, runtime_idx: u16, generation: u32) bool {
        const rt = &self.runtimes.items[runtime_idx];
        return rt.active and rt.generation == generation;
    }

    /// Ends a provider call made under another owner. The bridge is freed with its runtime, so a destroyed runtime is
    /// left alone.
    fn restoreOwner(self: *const ScriptingHost, runtime_idx: u16, generation: u32, previous_owner: u64) void {
        if (self.runtimeAlive(runtime_idx, generation)) self.runtimes.items[runtime_idx].bridge.active_owner = previous_owner;
    }

    /// Drops the subscriptions of `owner` and unloads one provider module under that owner. Subscriptions made while it
    /// unloads are dropped too. Does nothing to a runtime that no longer exists.
    fn releaseModule(self: *ScriptingHost, runtime_idx: u16, generation: u32, internal_id: u64, owner: u64) void {
        // Dropping subscriptions can notify sinks, so the runtime is looked up after it.
        self.dropSubscriptions(owner);
        if (!self.runtimeAlive(runtime_idx, generation)) return;
        const rt = self.runtimes.items[runtime_idx];
        const previous_owner = rt.bridge.active_owner;
        rt.bridge.active_owner = owner;
        defer self.restoreOwner(runtime_idx, generation, previous_owner);
        rt.vtable.unload(rt.state, internal_id);
        self.dropSubscriptions(owner);
    }

    /// Loads `source` in a runtime and returns its handle. Fails with `error.InvalidRuntime` when the runtime does not
    /// exist, or is destroyed while the script loads.
    pub fn loadScript(self: *ScriptingHost, runtime_idx: u16, source_name: []const u8, source: []const u8) !ScriptModuleHandle {
        if (runtime_idx >= self.runtimes.items.len) return error.InvalidRuntime;
        // A copy: the provider can grow `runtimes` while it loads.
        const rt = self.runtimes.items[runtime_idx];
        if (!rt.active or rt.destroying) return error.InvalidRuntime;
        const owner = self.allocateOwner();

        const previous_owner = rt.bridge.active_owner;
        rt.bridge.active_owner = owner;
        defer self.restoreOwner(runtime_idx, rt.generation, previous_owner);
        const internal_id = rt.vtable.load(rt.state, source_name, source) catch |err| {
            self.dropSubscriptions(owner);
            return err;
        };
        errdefer self.releaseModule(runtime_idx, rt.generation, internal_id, owner);
        if (!self.runtimeAlive(runtime_idx, rt.generation)) return error.InvalidRuntime;
        const slot_idx = try self.slotFor(runtime_idx);

        const slot = &self.scripts.items[slot_idx];
        // A fresh slot starts at generation 0; a reused one keeps its bumped generation, so a
        // handle from a previous occupant can never validate again.
        slot.generation +%= 1;
        slot.* = .{
            .runtime_idx = runtime_idx,
            .internal_id = internal_id,
            .generation = slot.generation,
            .runtime_generation = rt.generation,
            .owner_id = owner,
            .active = true,
        };
        return .{ .runtime_idx = runtime_idx, .module_idx = @intCast(slot_idx), .generation = slot.generation };
    }

    /// The script `handle` names, or null when it is stale. The pointer is valid only until the next provider callback.
    fn liveScript(self: *ScriptingHost, handle: ScriptModuleHandle) ?*LoadedScript {
        if (handle.module_idx >= self.scripts.items.len) return null;
        const script = &self.scripts.items[handle.module_idx];
        if (!script.active or script.generation != handle.generation or script.runtime_idx != handle.runtime_idx) return null;
        return script;
    }

    /// Calls `fn_name` of a loaded script. With `ErrorPolicy.disable_script` a failure disables the module that failed:
    /// a script that was unloaded or reloaded during the call is not affected.
    pub fn invokeScript(self: *ScriptingHost, handle: ScriptModuleHandle, fn_name: []const u8, arg: []const u8) ScriptResult {
        if (handle.module_idx >= self.scripts.items.len) {
            return .{ .ok = false, .error_message = "invalid script module handle" };
        }
        // Copies: the call can grow both lists.
        const script = (self.liveScript(handle) orelse return .{ .ok = false, .error_message = "stale script module handle" }).*;
        const rt = self.runtimes.items[script.runtime_idx];
        if (!rt.active or rt.generation != script.runtime_generation) {
            return .{ .ok = false, .error_message = "runtime destroyed" };
        }
        if (script.disabled) return .{ .ok = false, .error_message = "script disabled after a previous error; reload it" };

        const previous_owner = rt.bridge.active_owner;
        rt.bridge.active_owner = script.owner_id;
        defer self.restoreOwner(script.runtime_idx, rt.generation, previous_owner);
        const result = rt.vtable.invoke(rt.state, script.internal_id, fn_name, arg);
        if (!self.runtimeAlive(script.runtime_idx, rt.generation)) {
            // The message can belong to the destroyed runtime.
            return .{
                .ok = result.ok,
                .missing_function = result.missing_function,
                .error_message = if (result.ok) "" else "script failed and its runtime was destroyed during the call",
            };
        }
        if (!result.ok and !result.missing_function and self.error_policy == .disable_script) {
            if (self.liveScript(handle)) |current| {
                current.disabled = true;
                self.dropSubscriptions(script.owner_id);
            }
        }
        return result;
    }

    /// Unloads a script and revokes its subscriptions. The handle is stale before the provider unloads the module, so
    /// each module is released once. Returns false for a stale handle.
    pub fn unloadScript(self: *ScriptingHost, handle: ScriptModuleHandle) bool {
        const script = self.liveScript(handle) orelse return false;
        self.retireScript(script);
        return true;
    }

    /// Frees the slot, then releases the module that was in it. `script` is not valid after this call.
    fn retireScript(self: *ScriptingHost, script: *LoadedScript) void {
        const retired = script.*;
        script.active = false;
        script.generation +%= 1;
        self.releaseModule(retired.runtime_idx, retired.runtime_generation, retired.internal_id, retired.owner_id);
    }

    /// Replaces a loaded script transactionally and immediately. Call at a scheduler boundary (or
    /// use `requestReload`). The new module is prepared and validated first; on any failure the
    /// previous module, its subscriptions and its handle stay untouched. If a provider callback unloads the script or
    /// destroys its runtime meanwhile, the reload fails with stage `stale_handle`.
    pub fn reloadScript(self: *ScriptingHost, handle: ScriptModuleHandle, source_name: []const u8, source: []const u8, options: ReloadOptions) ReloadResult {
        // Copies: every provider callback below can grow, unload or destroy the originals.
        const old = (self.liveScript(handle) orelse return .{ .failed = .{ .stage = .stale_handle, .message = "stale script module handle" } }).*;
        const rt = self.runtimes.items[old.runtime_idx];
        if (!rt.active or rt.destroying or rt.generation != old.runtime_generation) return .{ .failed = .{ .stage = .stale_handle, .message = "runtime destroyed" } };

        const new_owner = self.allocateOwner();
        const previous_owner = rt.bridge.active_owner;
        rt.bridge.active_owner = new_owner;
        defer self.restoreOwner(old.runtime_idx, rt.generation, previous_owner);

        // 1. Prepare the new module. Subscriptions it makes while loading belong to `new_owner`.
        const new_id = rt.vtable.load(rt.state, source_name, source) catch {
            self.dropSubscriptions(new_owner);
            return .{ .failed = .{ .stage = .load, .message = "new module failed to load; previous module kept" } };
        };
        const new: LoadedScript = .{
            .runtime_idx = old.runtime_idx,
            .internal_id = new_id,
            .generation = old.generation +% 1,
            .runtime_generation = old.runtime_generation,
            .owner_id = new_owner,
            .active = true,
        };
        if (self.liveScript(handle) == null) return self.abortReload(new, .stale_handle, unloaded_during_reload);

        // 2. Validate entry points before touching the live module.
        if (options.entry_points.len > 0) {
            const has_function = rt.vtable.has_function orelse return self.abortReload(new, .unsupported, "provider cannot verify entry points");
            for (options.entry_points) |name| {
                const found = has_function(rt.state, new_id, name);
                if (self.liveScript(handle) == null) return self.abortReload(new, .stale_handle, unloaded_during_reload);
                if (!found) return self.abortReload(new, .entry_point, "required entry point is missing from the new module");
            }
        }

        // 3. Carry explicitly declared state; a schema mismatch aborts the reload.
        if (options.state_schema) |schema| {
            const exporter = rt.vtable.export_state orelse return self.abortReload(new, .unsupported, "provider cannot export script state");
            const importer = rt.vtable.import_state orelse return self.abortReload(new, .unsupported, "provider cannot import script state");
            rt.bridge.active_owner = old.owner_id;
            const maybe_bytes = exporter(rt.state, old.internal_id, self.allocator) catch
                return self.abortReload(new, .state, "exporting the previous state failed");
            defer if (maybe_bytes) |bytes| self.allocator.free(bytes);
            if (self.liveScript(handle) == null) return self.abortReload(new, .stale_handle, unloaded_during_reload);
            rt.bridge.active_owner = new_owner;
            if (maybe_bytes) |bytes| {
                importer(rt.state, new_id, schema, bytes) catch
                    return self.abortReload(new, .state_schema, "state schema mismatch; previous module kept");
                if (self.liveScript(handle) == null) return self.abortReload(new, .stale_handle, unloaded_during_reload);
            }
        }

        // 4. Swap: publish the new module in the slot, then retire the old one and its subscriptions.
        self.scripts.items[handle.module_idx] = new;
        self.releaseModule(old.runtime_idx, old.runtime_generation, old.internal_id, old.owner_id);
        const new_handle: ScriptModuleHandle = .{ .runtime_idx = handle.runtime_idx, .module_idx = handle.module_idx, .generation = new.generation };
        if (self.liveScript(new_handle) == null) return .{ .failed = .{ .stage = .stale_handle, .message = unloaded_during_reload } };
        return .{ .ok = new_handle };
    }

    const unloaded_during_reload = "script unloaded or replaced while it was reloading";

    /// Releases the unpublished module `new` and reports why the reload stopped.
    fn abortReload(self: *ScriptingHost, new: LoadedScript, stage: ReloadStage, message: []const u8) ReloadResult {
        self.releaseModule(new.runtime_idx, new.runtime_generation, new.internal_id, new.owner_id);
        return .{ .failed = .{ .stage = stage, .message = message } };
    }

    /// Queues a reload applied by `applyPendingReloads` (the module runs it at a scheduler
    /// boundary). Source and options are copied.
    pub fn requestReload(self: *ScriptingHost, handle: ScriptModuleHandle, source_name: []const u8, source: []const u8, options: ReloadOptions) !void {
        var pending = PendingReload{
            .handle = handle,
            .source_name = try self.allocator.dupe(u8, source_name),
            .source = undefined,
            .options_entry_points = &.{},
            .options_schema = null,
        };
        errdefer self.allocator.free(pending.source_name);
        pending.source = try self.allocator.dupe(u8, source);
        errdefer self.allocator.free(pending.source);
        const entry_points = try self.allocator.alloc([]u8, options.entry_points.len);
        var made: usize = 0;
        errdefer {
            for (entry_points[0..made]) |e| self.allocator.free(e);
            self.allocator.free(entry_points);
        }
        for (options.entry_points, 0..) |name, i| {
            entry_points[i] = try self.allocator.dupe(u8, name);
            made += 1;
        }
        pending.options_entry_points = entry_points;
        if (options.state_schema) |schema| pending.options_schema = try self.allocator.dupe(u8, schema);
        errdefer if (pending.options_schema) |schema| self.allocator.free(schema);
        try self.pending_reloads.append(self.allocator, pending);
    }

    /// Applies queued reloads in request order and returns how many ran. Failures leave the old
    /// module live and are reported through `reload_sink` and diagnostics.
    pub fn applyPendingReloads(self: *ScriptingHost) usize {
        if (self.draining_reloads) return 0;
        self.draining_reloads = true;
        defer self.draining_reloads = false;

        // Requests created by callbacks belong to the next scheduler boundary.
        var batch = self.pending_reloads;
        self.pending_reloads = .empty;
        defer batch.deinit(self.allocator);
        const count = batch.items.len;
        for (batch.items) |*queued| {
            var pending = queued.*;
            queued.* = undefined;
            defer freePending(self.allocator, &pending);
            const result = self.reloadScript(pending.handle, pending.source_name, pending.source, .{
                .entry_points = @ptrCast(pending.options_entry_points),
                .state_schema = pending.options_schema,
            });
            if (result == .failed) {
                self.app.diagnostics.log(.warn, "script", result.failed.message) catch {};
            }
            if (self.reload_sink) |sink| sink(self.reload_sink_data, pending.handle, result);
        }
        return count;
    }

    /// Unloads every script of a runtime, then destroys it. Loading into it fails from the start of this call, and a
    /// nested call for the same runtime does nothing.
    pub fn destroyRuntime(self: *ScriptingHost, runtime_idx: u16) void {
        if (runtime_idx >= self.runtimes.items.len) return;
        if (!self.runtimes.items[runtime_idx].active or self.runtimes.items[runtime_idx].destroying) return;
        self.runtimes.items[runtime_idx].destroying = true;
        const rt = self.runtimes.items[runtime_idx];

        // Cancel runtime-owned subscriptions before the provider frees its script contexts.
        self.dropSubscriptions(rt.bridge.owner_id);

        // By index: unloading can load scripts into other runtimes and grow the list.
        var index: usize = 0;
        while (index < self.scripts.items.len) : (index += 1) {
            const script = &self.scripts.items[index];
            if (script.active and script.runtime_idx == runtime_idx) self.retireScript(script);
        }

        rt.vtable.destroy(rt.state, self.allocator);
        self.allocator.destroy(rt.bridge);
        const slot = &self.runtimes.items[runtime_idx];
        slot.active = false;
        slot.destroying = false;
        slot.generation +%= 1;
    }
};

fn freePending(allocator: std.mem.Allocator, pending: *PendingReload) void {
    allocator.free(pending.source_name);
    allocator.free(pending.source);
    for (pending.options_entry_points) |e| allocator.free(e);
    allocator.free(pending.options_entry_points);
    if (pending.options_schema) |schema| allocator.free(schema);
}

fn reloadSystem(ctx: *engine.SystemContext) anyerror!void {
    const host = ctx.resources.get(ScriptingHost) orelse return;
    _ = host.applyPendingReloads();
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    try app.resources.insert(ScriptInputState, .{});
    try app.resources.insert(ScriptDrawQueue, ScriptDrawQueue.init(app.allocator));
    try app.resources.insert(ApiRegistry, ApiRegistry.init(app.allocator, app));
    const registry = app.resources.get(ApiRegistry).?;
    try builtin_api.register(registry);
    try app.resources.insert(ScriptingHost, ScriptingHost.init(app.allocator, app));
    const host = app.resources.get(ScriptingHost).?;
    host.api_registry = registry;
    try app.scheduler.addSystem(.{ .name = "script.apply_reloads", .owner_id = MODULE_OWNER_ID, .stage = .pre_update, .run = reloadSystem });

    try app.services.register(.{
        .capability = "engine.script.api",
        .major_version = 1,
        .provider_id = "official.script.host",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = registry,
        .api_size = @sizeOf(ApiRegistry),
    });

    try app.services.register(.{
        .capability = "engine.script.host",
        .major_version = 1,
        .provider_id = "official.script.host",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = host,
        .api_size = @sizeOf(ScriptingHost),
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.scheduler.removeSystemsByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(ScriptingHost);
    _ = app.resources.remove(ApiRegistry);
    _ = app.resources.remove(ScriptDrawQueue);
    _ = app.resources.remove(ScriptInputState);
}

pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.script.host",
            .version = "0.2.0",
            .provides_capabilities = &.{ "engine.script.host/1", "engine.script.api/1" },
        },
        .build = buildModule,
        .stop = stopModule,
    };
}
