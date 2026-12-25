//! Scripting Host Protocol Tests (`src/scripting/tests/scripting_host_tests.zig`).
//!
//! Validates Phase 7: multiple independent scripting runtimes coexisting under
//! `ScriptingHost` (`engine.script.host/1`), isolated script error handling,
//! event bridge posting, and generational handle invalidation on runtime teardown.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scripting_host = @import("scripting_host");

test "ScriptingHost coexistence of two independent runtimes without Core branches" {
    const DummyVm = struct {
        const State = struct {
            bridge: *scripting_host.ScriptEngineBridge,
            loaded_count: usize = 0,
            last_arg: [64]u8 = undefined,
            last_arg_len: usize = 0,
        };

        fn create(allocator: std.mem.Allocator, bridge: *scripting_host.ScriptEngineBridge) !*anyopaque {
            const st = try allocator.create(State);
            st.* = .{ .bridge = bridge };
            return st;
        }
        fn load(raw: *anyopaque, _: []const u8, source: []const u8) !u64 {
            const st: *State = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, source, "SYNTAX_ERROR")) return error.ScriptSyntaxError;
            st.loaded_count += 1;
            return st.loaded_count;
        }
        fn invoke(raw: *anyopaque, _: u64, fn_name: []const u8, arg: []const u8) scripting_host.ScriptResult {
            const st: *State = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, fn_name, "throw")) {
                return .{ .ok = false, .error_message = "isolated script exception" };
            }
            const len = @min(arg.len, st.last_arg.len);
            @memcpy(st.last_arg[0..len], arg[0..len]);
            st.last_arg_len = len;
            st.bridge.postEvent("script.invoked", arg, 0) catch {
                return .{ .ok = false, .error_message = "event post failed" };
            };
            return .{ .ok = true };
        }
        fn unload(_: *anyopaque, _: u64) void {}
        fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
            const st: *State = @ptrCast(@alignCast(raw));
            allocator.destroy(st);
        }

        const vtable = scripting_host.RuntimeProviderVTable{
            .create = create,
            .load = load,
            .invoke = invoke,
            .unload = unload,
            .destroy = destroy,
        };
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(scripting_host.module());
    try app.initialize();

    const host = app.resources.get(scripting_host.ScriptingHost).?;

    const rt_lua = try host.registerRuntime(.{ .language_id = "lua-mock", .language_version = "5.5" }, DummyVm.vtable);
    const rt_py = try host.registerRuntime(.{ .language_id = "python-mock", .language_version = "3.12" }, DummyVm.vtable);

    const mod_lua = try host.loadScript(rt_lua, "console.lua", "return {}");
    const mod_py = try host.loadScript(rt_py, "console.py", "def configure(app): pass");

    const err_res = host.invokeScript(mod_py, "throw", "");
    try testing.expect(!err_res.ok);

    try testing.expect(host.invokeScript(mod_lua, "on_tick", "from_lua").ok);
    try testing.expect(host.invokeScript(mod_py, "on_tick", "from_py").ok);

    try app.commands.apply(&app.world, &app.events);
    try testing.expectEqual(@as(usize, 2), app.events.pendingCount());

    host.destroyRuntime(rt_lua);
    const stale_res = host.invokeScript(mod_lua, "on_tick", "");
    try testing.expect(!stale_res.ok);
}

test "ZE-001: ScriptingHost.registerRuntime does not double-free on create() failure" {
    const FailingVm = struct {
        fn create(_: std.mem.Allocator, _: *scripting_host.ScriptEngineBridge) !*anyopaque {
            return error.SimulatedVmInitFailure;
        }
        fn load(_: *anyopaque, _: []const u8, _: []const u8) !u64 {
            return 0;
        }
        fn invoke(_: *anyopaque, _: u64, _: []const u8, _: []const u8) scripting_host.ScriptResult {
            return .{ .ok = false };
        }
        fn unload(_: *anyopaque, _: u64) void {}
        fn destroy(_: *anyopaque, _: std.mem.Allocator) void {}
    };

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    try app.registerModule(scripting_host.module());
    try app.initialize();

    const host = app.resources.get(scripting_host.ScriptingHost).?;
    try testing.expectError(
        error.SimulatedVmInitFailure,
        host.registerRuntime(.{ .language_id = "fail", .language_version = "0" }, .{
            .create = FailingVm.create,
            .load = FailingVm.load,
            .invoke = FailingVm.invoke,
            .unload = FailingVm.unload,
            .destroy = FailingVm.destroy,
        }),
    );
}

test "script_load_rollback: ScriptingHost.loadScript unloads script if scripts.append fails" {
    const TrackedVm = struct {
        var unloaded_count: usize = 0;
        fn create(_: std.mem.Allocator, _: *scripting_host.ScriptEngineBridge) !*anyopaque {
            return @ptrFromInt(0x2000);
        }
        fn load(_: *anyopaque, _: []const u8, _: []const u8) !u64 {
            return 42;
        }
        fn invoke(_: *anyopaque, _: u64, _: []const u8, _: []const u8) scripting_host.ScriptResult {
            return .{ .ok = true };
        }
        fn unload(_: *anyopaque, _: u64) void {
            unloaded_count += 1;
        }
        fn destroy(_: *anyopaque, _: std.mem.Allocator) void {}
    };
    TrackedVm.unloaded_count = 0;

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();

    // Use FailingAllocator for ScriptingHost so registerRuntime succeeds, then loadScript fails on scripts.append
    var failing = testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var host = scripting_host.ScriptingHost.init(failing.allocator(), &app);
    defer host.deinit();

    const rt = try host.registerRuntime(.{ .language_id = "tracked", .language_version = "1.0" }, .{
        .create = TrackedVm.create,
        .load = TrackedVm.load,
        .invoke = TrackedVm.invoke,
        .unload = TrackedVm.unload,
        .destroy = TrackedVm.destroy,
    });

    try testing.expectError(error.OutOfMemory, host.loadScript(rt, "fail.lua", "return 1"));
    try testing.expectEqual(@as(usize, 1), TrackedVm.unloaded_count);
}

/// Provider whose callbacks run `hook` once, as a script that calls back into the host would.
const ReentrantVm = struct {
    const Host = scripting_host.ScriptingHost;
    const Callback = enum { create, load, invoke, unload, has_function, export_state, import_state };

    var host: *Host = undefined;
    var bridge: *scripting_host.ScriptEngineBridge = undefined;
    var runtime: u16 = 0;
    var next_id: u64 = 0;
    var unloads: usize = 0;
    var target: scripting_host.ScriptModuleHandle = undefined;
    var hook_on: ?Callback = null;
    var hook: *const fn () void = undefined;

    fn run(callback: Callback) void {
        if (hook_on != callback) return;
        hook_on = null;
        hook();
    }
    fn arm(callback: Callback, function: *const fn () void) void {
        hook_on = callback;
        hook = function;
    }

    fn loadMany() void {
        for (0..200) |_| _ = host.loadScript(runtime, "nested", "") catch unreachable;
    }
    fn registerMany() void {
        for (0..64) |_| _ = host.registerRuntime(.{ .language_id = "other", .language_version = "1" }, vtable) catch unreachable;
    }
    fn unloadTarget() void {
        _ = host.unloadScript(target);
    }
    fn reloadTarget() void {
        target = host.reloadScript(target, "nested", "", .{}).ok;
    }
    fn destroyRuntime() void {
        host.destroyRuntime(runtime);
    }

    fn create(allocator: std.mem.Allocator, new_bridge: *scripting_host.ScriptEngineBridge) !*anyopaque {
        bridge = new_bridge;
        return try allocator.create(u64);
    }
    fn load(_: *anyopaque, _: []const u8, _: []const u8) !u64 {
        run(.load);
        next_id += 1;
        return next_id;
    }
    fn invoke(_: *anyopaque, _: u64, name: []const u8, _: []const u8) scripting_host.ScriptResult {
        run(.invoke);
        if (std.mem.eql(u8, name, "fail")) return .{ .ok = false, .error_message = "script failed" };
        return .{ .ok = true };
    }
    fn unload(_: *anyopaque, _: u64) void {
        unloads += 1;
        run(.unload);
    }
    fn destroy(raw: *anyopaque, allocator: std.mem.Allocator) void {
        allocator.destroy(@as(*u64, @ptrCast(@alignCast(raw))));
    }
    fn hasFunction(_: *anyopaque, _: u64, _: []const u8) bool {
        run(.has_function);
        return true;
    }
    fn exportState(_: *anyopaque, _: u64, allocator: std.mem.Allocator) !?[]u8 {
        run(.export_state);
        return try allocator.dupe(u8, "state");
    }
    fn importState(_: *anyopaque, _: u64, _: []const u8, _: []const u8) !void {
        run(.import_state);
    }

    const vtable: scripting_host.RuntimeProviderVTable = .{
        .create = create,
        .load = load,
        .invoke = invoke,
        .unload = unload,
        .destroy = destroy,
        .has_function = hasFunction,
        .export_state = exportState,
        .import_state = importState,
    };

    /// Resets the provider and loads `target` into a fresh runtime of `app`.
    fn setUp(app: *engine.App) !void {
        try app.registerModule(scripting_host.module());
        try app.initialize();
        hook_on = null;
        next_id = 0;
        unloads = 0;
        host = app.resources.get(Host).?;
        runtime = try host.registerRuntime(.{ .language_id = "reentrant", .language_version = "1" }, vtable);
        target = try host.loadScript(runtime, "target", "");
    }
};

test "a failing script that loads scripts and registers runtimes keeps its error and is disabled" {
    const Vm = ReentrantVm;
    for ([_]*const fn () void{ Vm.loadMany, Vm.registerMany }) |grow| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try Vm.setUp(&app);
        Vm.host.error_policy = .disable_script;
        const own_bridge = Vm.bridge;
        Vm.arm(.invoke, grow);
        try testing.expectEqualStrings("script failed", Vm.host.invokeScript(Vm.target, "fail", "").error_message);
        try testing.expectEqual(@as(u64, 0), own_bridge.active_owner);
        const again = Vm.host.invokeScript(Vm.target, "ok", "");
        try testing.expect(!again.ok);
        try testing.expect(std.mem.indexOf(u8, again.error_message, "disabled") != null);
    }
}

test "loading and reloading survive providers that grow the host lists" {
    const Vm = ReentrantVm;
    const options: scripting_host.ReloadOptions = .{ .entry_points = &.{"main"}, .state_schema = "s" };
    for ([_]*const fn () void{ Vm.loadMany, Vm.registerMany }) |grow| {
        for ([_]Vm.Callback{ .load, .has_function, .export_state, .import_state, .unload }) |callback| {
            var app = engine.App.init(testing.allocator, .{});
            defer app.deinit();
            try Vm.setUp(&app);
            const own_bridge = Vm.bridge;
            Vm.arm(callback, grow);
            const old = Vm.target;
            const new = Vm.host.reloadScript(old, "new", "", options).ok;
            try testing.expectEqual(@as(u64, 0), own_bridge.active_owner);
            try testing.expect(!Vm.host.invokeScript(old, "ok", "").ok);
            try testing.expect(Vm.host.invokeScript(new, "ok", "").ok);

            Vm.arm(.load, grow);
            const loaded = try Vm.host.loadScript(Vm.runtime, "outer", "");
            try testing.expect(Vm.host.invokeScript(loaded, "ok", "").ok);
            Vm.arm(.unload, grow);
            try testing.expect(Vm.host.unloadScript(loaded));
            try testing.expect(!Vm.host.unloadScript(loaded));
            try testing.expectEqual(@as(u64, 0), own_bridge.active_owner);
        }
    }
}

test "a script that is unloaded or reloaded during its own call does not affect the next occupant" {
    const Vm = ReentrantVm;
    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try Vm.setUp(&app);
    Vm.host.error_policy = .disable_script;

    Vm.arm(.invoke, Vm.reloadTarget);
    try testing.expect(!Vm.host.invokeScript(Vm.target, "fail", "").ok);
    // The failure belongs to the replaced module, so the new one stays enabled.
    try testing.expect(Vm.host.invokeScript(Vm.target, "ok", "").ok);

    Vm.arm(.invoke, Vm.unloadTarget);
    try testing.expect(!Vm.host.invokeScript(Vm.target, "fail", "").ok);
    const next = try Vm.host.loadScript(Vm.runtime, "next", "");
    try testing.expect(Vm.host.invokeScript(next, "ok", "").ok);

    // A script that unloads itself while it unloads is released once.
    Vm.target = next;
    Vm.unloads = 0;
    Vm.arm(.unload, Vm.unloadTarget);
    try testing.expect(Vm.host.unloadScript(next));
    try testing.expectEqual(@as(usize, 1), Vm.unloads);
}

test "a reload whose script disappears during a provider callback fails and releases the new module" {
    const Vm = ReentrantVm;
    const options: scripting_host.ReloadOptions = .{ .entry_points = &.{"main"}, .state_schema = "s" };
    for ([_]Vm.Callback{ .load, .has_function, .export_state, .import_state }) |callback| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try Vm.setUp(&app);
        Vm.arm(callback, Vm.unloadTarget);
        const result = Vm.host.reloadScript(Vm.target, "new", "", options);
        try testing.expectEqual(scripting_host.ReloadStage.stale_handle, result.failed.stage);
        try testing.expectEqual(@as(usize, 2), Vm.unloads);
        try testing.expectEqual(@as(u64, 0), Vm.bridge.active_owner);
    }
}

test "a runtime destroyed from inside its own callbacks is not used again" {
    const Vm = ReentrantVm;
    const options: scripting_host.ReloadOptions = .{ .entry_points = &.{"main"}, .state_schema = "s" };
    for ([_]Vm.Callback{ .load, .has_function, .export_state, .import_state, .unload }) |callback| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try Vm.setUp(&app);
        Vm.arm(callback, Vm.destroyRuntime);
        const result = Vm.host.reloadScript(Vm.target, "new", "", options);
        try testing.expectEqual(scripting_host.ReloadStage.stale_handle, result.failed.stage);
        try testing.expectError(error.InvalidRuntime, Vm.host.loadScript(Vm.runtime, "late", ""));
    }
    for ([_]Vm.Callback{ .load, .invoke, .unload }) |callback| {
        var app = engine.App.init(testing.allocator, .{});
        defer app.deinit();
        try Vm.setUp(&app);
        Vm.arm(callback, Vm.destroyRuntime);
        switch (callback) {
            .load => try testing.expectError(error.InvalidRuntime, Vm.host.loadScript(Vm.runtime, "x", "")),
            .invoke => try testing.expect(!Vm.host.invokeScript(Vm.target, "fail", "").ok),
            else => try testing.expect(Vm.host.unloadScript(Vm.target)),
        }
        try testing.expect(!Vm.host.invokeScript(Vm.target, "ok", "").ok);
    }
}
