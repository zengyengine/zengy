//! Runtime paths shared by desktop and headless entrypoints.

const std = @import("std");
const plugin_paths = @import("plugin_paths.zig");
const hook_tracker = @import("hook_tracker.zig");
const zengy = @import("zengy");
const engine = zengy.core;
const scripting_host = zengy.scripting.host;
const composition = @import("runtime_composition");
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

pub fn invokeOptionalHook(tracker: *hook_tracker.HookTracker, hook: hook_tracker.Hook, host: *scripting_host.ScriptingHost, script: scripting_host.ScriptModuleHandle, fn_name: []const u8, arg: []const u8) void {
    if (!tracker.shouldCall(hook)) return;
    const result = host.invokeScript(script, fn_name, arg);
    if (result.ok) {
        tracker.recordSuccess();
        return;
    }
    if (composition.isMissingFunction(result)) {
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

    var selected: std.ArrayList([]const u8) = .empty;
    const composed_plugins: []const []const u8 = if (comptime @hasDecl(composition, "native_plugins")) composition.native_plugins else &.{};
    // Lock-derived selections are already dependency-first. Process them before
    // manual manifest entries so a duplicate explicit selection cannot move a
    // provider ahead of its transitive native dependencies.
    for ([_][]const []const u8{ composed_plugins, manifest_plugins }) |specs| {
        for (specs) |spec| {
            const path = if (plugin_paths.isSharedLibName(spec))
                spec
            else blk: {
                const package = try plugin_paths.parsePackageSelection(spec);
                const receipt_path = if (package.revision) |revision|
                    try std.fmt.allocPrint(arena, ".zengy/plugins/{s}/{s}/entry.txt", .{ package.name, revision })
                else
                    try std.fmt.allocPrint(arena, ".zengy/plugins/{s}/entry.txt", .{package.name});
                const bytes = std.Io.Dir.cwd().readFileAlloc(io, receipt_path, arena, .limited(1024)) catch |err| {
                    std.debug.print("[zengy-runtime] package '{s}' is not installed or its entry is unreadable: {s}\n", .{ spec, @errorName(err) });
                    return error.PluginPackageNotInstalled;
                };
                const entry = std.mem.trim(u8, bytes, " \r\n\t");
                if (!plugin_paths.isInstalledEntry(entry)) return error.InvalidPluginEntry;
                if (package.revision) |revision| {
                    const separator = std.mem.indexOfScalar(u8, entry, '/') orelse return error.InvalidPluginEntry;
                    if (!std.mem.eql(u8, entry[0..separator], revision)) return error.InvalidPluginEntry;
                }
                break :blk try std.fmt.allocPrint(arena, ".zengy/plugins/{s}/{s}", .{ package.name, entry });
            };
            const canonical = try std.Io.Dir.cwd().realPathFileAlloc(io, path, arena);
            try selected.append(arena, canonical);
        }
    }
    const plan = try plugin_paths.planLoadOrder(arena, selected.items);
    for (plan) |path| {
        const host = try app.ensurePluginHost();
        const handle = try host.loadSharedLibrary(path);
        const status = host.startPlugin(handle);
        if (status == .missing_service) {
            const plugin = host.getPluginMut(handle).?;
            std.debug.print("[zengy-runtime] native plugin '{s}' could not start because a required service is unavailable. Check its package requirements and provider order.\n", .{plugin.plugin_id});
            return error.PluginMissingService;
        }
        if (status != .ok) return error.PluginStartFailed;
    }
    return plan.len;
}

const PluginLoadContext = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    plugins: []const []const u8,
    loaded: usize = 0,
};

fn loadPluginsBeforeModuleStart(app: *engine.App, raw: *anyopaque) anyerror!void {
    const context: *PluginLoadContext = @ptrCast(@alignCast(raw));
    context.loaded = try loadDynamicPlugins(context.allocator, context.io, app, context.plugins);
}

pub fn initializeWithDynamicPlugins(app: *engine.App, allocator: std.mem.Allocator, io: std.Io, plugins: []const []const u8) !usize {
    var context = PluginLoadContext{ .allocator = allocator, .io = io, .plugins = plugins };
    try app.initializeWithPreStart(loadPluginsBeforeModuleStart, &context);
    return context.loaded;
}

/// Runs the shared headless runtime path from either compiled entrypoint.
pub fn runHeadless(allocator: std.mem.Allocator, io: std.Io, manifest: *toml_format.TomlService.GameManifest, headless_ticks: u64, parallel: bool) !void {
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0, .enable_parallel = parallel });
    defer app.deinit();
    try zengy.bootstrap.registerModules(&app, .{ .profile = .headless });

    const entry_script: ?[]const u8 = if (manifest.entry_script.len > 0) manifest.entry_script else null;
    try composition.register(&app, manifest);
    try app.scheduler.addSystem(.{ .name = "runtime.headless_fixed_update", .stage = .fixed_update, .run = headlessFixedUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.headless_update", .stage = .update, .run = headlessUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.headless_destroy", .stage = .shutdown, .run = headlessDestroySystem });
    const dynamic_loaded = try initializeWithDynamicPlugins(&app, allocator, io, manifest.plugins);

    var loaded_script: ?scripting_host.ScriptModuleHandle = null;
    if (entry_script) |path| {
        const host = app.resources.get(scripting_host.ScriptingHost).?;
        const source = try readFileCwd(allocator, io, path);
        defer allocator.free(source);
        const runtime_index = host.findRuntimeByLanguage(try composition.scriptLanguage(manifest)) orelse return error.MissingScriptingRuntime;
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

fn validTypingPath(path: []const u8) bool {
    if (path.len == 0 or path[0] == '/' or std.mem.indexOfScalar(u8, path, '\\') != null or std.mem.indexOfScalar(u8, path, ':') != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return true;
}

/// Writes the editor-support files every selected scripting provider derives from the shared API
/// registry below `out_dir`. The runtime stays language-neutral: it only validates that each
/// provider path is relative and that no two providers claim the same file.
pub fn emitTypings(allocator: std.mem.Allocator, io: std.Io, manifest: *toml_format.TomlService.GameManifest, out_dir: []const u8) !void {
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();
    try zengy.bootstrap.registerModules(&app, .{ .profile = .headless });
    try composition.register(&app, manifest);
    _ = try initializeWithDynamicPlugins(&app, allocator, io, manifest.plugins);
    defer app.shutdown();

    const host = app.resources.get(scripting_host.ScriptingHost) orelse {
        std.debug.print("[zengy-runtime] no scripting host is selected; nothing to generate.\n", .{});
        return;
    };
    const typings = try host.generateTypings(allocator);
    defer host.freeTypings(allocator, typings);

    var seen: std.StringHashMapUnmanaged([]const u8) = .empty;
    defer seen.deinit(allocator);
    for (typings) |entry| for (entry.files) |file| {
        if (!validTypingPath(file.path)) {
            std.debug.print("[zengy-runtime] provider '{s}' returned an unsafe typings path '{s}'.\n", .{ entry.language_id, file.path });
            return error.InvalidTypingPath;
        }
        const gop = try seen.getOrPut(allocator, file.path);
        if (gop.found_existing) {
            std.debug.print("[zengy-runtime] providers '{s}' and '{s}' both generate '{s}'.\n", .{ gop.value_ptr.*, entry.language_id, file.path });
            return error.DuplicateTypingPath;
        }
        gop.value_ptr.* = entry.language_id;
    };

    const cwd = std.Io.Dir.cwd();
    var written: usize = 0;
    for (typings) |entry| for (entry.files) |file| {
        const full = try std.fs.path.join(allocator, &.{ out_dir, file.path });
        defer allocator.free(full);
        if (std.fs.path.dirname(full)) |parent| try cwd.createDirPath(io, parent);
        var out = try cwd.createFileAtomic(io, full, .{ .replace = true });
        defer out.deinit(io);
        try out.file.writeStreamingAll(io, file.content);
        try out.replace(io);
        written += 1;
    };
    std.debug.print("{{\"typings\":{d},\"languages\":{d},\"status\":\"ok\"}}\n", .{ written, typings.len });
}
