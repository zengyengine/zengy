//! Runtime paths shared by desktop and headless entrypoints.

const std = @import("std");
const plugin_paths = @import("plugin_paths.zig");
const hook_tracker = @import("hook_tracker.zig");
const zengy = @import("zengy");
const engine = zengy.core;
const scripting_host = zengy.scripting.host;
const features = @import("runtime_features");
const toml_format = zengy.serialization.toml;
const physics = zengy.physics;

const HeadlessScriptState = struct {
    host: *scripting_host.ScriptingHost,
    script: ?scripting_host.ScriptModuleHandle,
    hooks: hook_tracker.HookTracker = .{},
};

pub fn readFileCwd(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    return try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(4 * 1024 * 1024));
}

pub fn scriptLanguageForPath(path: []const u8) ![]const u8 {
    if (std.mem.endsWith(u8, path, ".py")) return "python";
    return error.UnsupportedScriptLanguage;
}

pub fn invokeOptionalHook(tracker: *hook_tracker.HookTracker, hook: hook_tracker.Hook, host: *scripting_host.ScriptingHost, script: scripting_host.ScriptModuleHandle, fn_name: []const u8, arg: []const u8) void {
    if (!tracker.shouldCall(hook)) return;
    const result = host.invokeScript(script, fn_name, arg);
    if (result.ok) {
        tracker.recordSuccess();
        return;
    }
    if (std.mem.eql(u8, result.error_message, "python function not found")) {
        tracker.markMissing(hook);
        return;
    }
    if (tracker.recordError(result.error_message)) {
        std.debug.print("[zengy-runtime] script error in '{s}': {s}\n", .{ fn_name, result.error_message });
    }
}

fn headlessFixedUpdateSystem(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(HeadlessScriptState) orelse return;
    if (state.script) |script| {
        var dt_buf: [32]u8 = undefined;
        const dt_str = std.fmt.bufPrint(&dt_buf, "{d:.5}", .{ctx.fixedDeltaSeconds()}) catch "0.01667";
        invokeOptionalHook(&state.hooks, .fixed_update, state.host, script, "fixed_update", dt_str);
    }
}

fn headlessUpdateSystem(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(HeadlessScriptState) orelse return;
    if (state.script) |script| {
        var dt_buf: [32]u8 = undefined;
        const dt_str = std.fmt.bufPrint(&dt_buf, "{d:.5}", .{ctx.dt}) catch "0.016";
        invokeOptionalHook(&state.hooks, .update, state.host, script, "update", dt_str);
    }
}

fn headlessDestroySystem(ctx: *engine.SystemContext) !void {
    const state = ctx.resources.get(HeadlessScriptState) orelse return;
    if (state.script) |script| invokeOptionalHook(&state.hooks, .destroy, state.host, script, "destroy", "");
}

pub fn loadDynamicPlugins(allocator: std.mem.Allocator, io: std.Io, app: *engine.App, manifest_plugins: []const []const u8) !usize {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (manifest_plugins) |spec| {
        if (!plugin_paths.isSharedLibName(spec)) {
            std.debug.print(
                "[zengy-runtime] ignoring game.toml plugin entry '{s}': plugins must be shared-library paths; SDK features are selected through the application profile.\n",
                .{spec},
            );
        }
    }

    var discovered: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.cwd().openDir(io, ".zengy/plugins", .{ .iterate = true })) |opened| {
        var dir = opened;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .file or !plugin_paths.isSharedLibName(entry.name)) continue;
            try discovered.append(arena, try arena.dupe(u8, entry.name));
        }
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    }

    const plan = try plugin_paths.planLoadOrder(arena, manifest_plugins, ".zengy/plugins", discovered.items);
    for (plan) |path| {
        const host = try app.ensurePluginHost();
        const handle = try host.loadSharedLibrary(path);
        if (host.startPlugin(handle) != .ok) return error.PluginStartFailed;
    }
    return plan.len;
}

/// Runs the shared headless runtime path from either compiled entrypoint.
pub fn runHeadless(allocator: std.mem.Allocator, io: std.Io, manifest: *toml_format.TomlService.GameManifest, headless_ticks: u64, parallel: bool) !void {
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0, .enable_parallel = parallel });
    defer app.deinit();
    try zengy.bootstrap.registerModules(&app, .{ .profile = .headless });

    const entry_script: ?[]const u8 = if (manifest.entry_script.len > 0) manifest.entry_script else null;
    if (entry_script) |path| {
        _ = try scriptLanguageForPath(path);
        if (comptime features.official_integrations) try app.registerModule(@import("scripting_python").module());
    }
    try app.scheduler.addSystem(.{ .name = "runtime.headless_fixed_update", .stage = .fixed_update, .run = headlessFixedUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.headless_update", .stage = .update, .run = headlessUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.headless_destroy", .stage = .shutdown, .run = headlessDestroySystem });
    try app.initialize();
    const dynamic_loaded = try loadDynamicPlugins(allocator, io, &app, manifest.plugins);

    var loaded_script: ?scripting_host.ScriptModuleHandle = null;
    if (entry_script) |path| {
        const host = app.resources.get(scripting_host.ScriptingHost).?;
        const source = try readFileCwd(allocator, io, path);
        defer allocator.free(source);
        const runtime_index = host.findRuntimeByLanguage(try scriptLanguageForPath(path)) orelse return error.MissingScriptingRuntime;
        loaded_script = try host.loadScript(runtime_index, path, source);
        try app.resources.insert(HeadlessScriptState, .{ .host = host, .script = loaded_script });
        invokeOptionalHook(&app.resources.get(HeadlessScriptState).?.hooks, .start, host, loaded_script.?, "start", "");
    }

    var ticks: u64 = 0;
    while (ticks < headless_ticks and !app.should_quit) : (ticks += 1) try app.tick(1.0 / 60.0);
    const physics_steps: u64 = if (app.resources.get(physics.PhysicsService)) |service| service.step_count else 0;
    const physics_backend = if (app.resources.get(physics.PhysicsService)) |service| service.hasBackend() else false;
    app.shutdown();
    std.debug.print(
        "{{\"mode\":\"headless\",\"ticks\":{d},\"dynamic_plugins\":{d},\"physics_steps\":{d},\"physics_backend\":{},\"status\":\"ok\"}}\n",
        .{ ticks, dynamic_loaded, physics_steps, physics_backend },
    );
}
