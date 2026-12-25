//! Manifesto-Driven Visual Game Runtime (`zengy-runtime`).
//!
//! Reads `game.toml` from the current working directory and runs the user's game
//! without requiring any Zig boilerplate:
//!
//! ```toml
//! [game]
//! title = "My Game"
//! width = 1280
//! height = 720
//! mode = "2d"
//! entry_script = "scripts/main.py"
//! ui = "ui/hud.html"
//! # Optional native shared-library plugin paths (SDK features use the profile).
//! plugins = []
//! ```

const std = @import("std");
const hook_tracker = @import("hook_tracker.zig");
const runtime_shared = @import("runtime_shared.zig");
const zengy = @import("zengy");
const engine = zengy.core;
const window = zengy.platform.window;
const window_sdl3 = zengy.platform.sdl3.window;
const graphics = zengy.renderer.gpu;
const physics = zengy.physics;
const ui_core = zengy.ui.core;
const scripting_host = zengy.scripting.host;
const composition = @import("runtime_composition");
const toml_format = zengy.serialization.toml;

const RuntimeState = struct {
    allocator: std.mem.Allocator,
    app: *engine.App,
    input: *window.InputService,
    gfx: *graphics.GraphicsDeviceService,
    tree: *ui_core.UiTree,
    has_ui: bool,
    host: ?*scripting_host.ScriptingHost,
    script: ?scripting_host.ScriptModuleHandle,
    rt: graphics.RenderTargetHandle,
    cmds: std.ArrayList(graphics.DrawCommand),
    hooks: hook_tracker.HookTracker = .{},
};

fn onUiAction(user_ctx: ?*anyopaque, ev: engine.EventEnvelope) void {
    const st: *RuntimeState = @ptrCast(@alignCast(user_ctx orelse return));
    if (st.script) |sc| {
        if (st.host) |h| {
            _ = h.invokeScript(sc, "on_ui_action", ev.payload);
        }
    }
}

fn runtimeFixedUpdateSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(RuntimeState) orelse return;
    if (st.script) |sc| {
        if (st.host) |h| {
            var dt_buf: [32]u8 = undefined;
            const dt_str = std.fmt.bufPrint(&dt_buf, "{d:.5}", .{ctx.fixedDeltaSeconds()}) catch "0.01667";
            runtime_shared.invokeOptionalHook(&st.hooks, .fixed_update, h, sc, "fixed_update", dt_str);
        }
    }
}

fn runtimeUpdateSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(RuntimeState) orelse return;

    // Sync input state for registered scripting providers.
    if (st.app.resources.get(scripting_host.ScriptInputState)) |sinp| {
        sinp.mouse_x = st.input.mouse_x;
        sinp.mouse_y = st.input.mouse_y;
        sinp.mouse_left_down = st.input.isMouseDown(.left);
        sinp.mouse_left_clicked = st.input.wasMouseClicked(.left);
        sinp.keys_down = st.input.keys_down;
    }

    if (st.has_ui) {
        const px = window_sdl3.pixelSize(st.app);
        const dpi: f32 = if (px) |p| (if (p.dpi_scale > 0.0) p.dpi_scale else 1.0) else 1.0;
        const log_w: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280.0;
        const log_h: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720.0;
        st.tree.layoutTree(log_w, log_h);

        if (st.input.wasMouseClicked(.left)) {
            _ = st.tree.handlePointerClick(st.input.mouse_x, st.input.mouse_y, ctx.events);
        }
        if (st.input.last_text_len > 0) {
            _ = try st.tree.handleTextInput(st.input.last_text[0..st.input.last_text_len]);
        }
        if (st.input.wasKeyPressedOrRepeated(42)) {
            _ = try st.tree.handleBackspace();
        }
    }

    if (st.app.resources.get(scripting_host.ScriptDrawQueue)) |q| q.clear();

    if (st.script) |sc| {
        if (st.host) |h| {
            var dt_buf: [32]u8 = undefined;
            const dt_str = std.fmt.bufPrint(&dt_buf, "{d:.5}", .{ctx.dt}) catch "0.016";
            runtime_shared.invokeOptionalHook(&st.hooks, .update, h, sc, "update", dt_str);
        }
    }
}

fn runtimeDestroySystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(RuntimeState) orelse return;
    if (st.script) |sc| {
        if (st.host) |h| {
            runtime_shared.invokeOptionalHook(&st.hooks, .destroy, h, sc, "destroy", "");
        }
    }
}

fn runtimeRenderSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(RuntimeState) orelse return;
    st.cmds.clearRetainingCapacity();

    try st.cmds.append(st.allocator, .{ .clear = .{ .r = 0.06, .g = 0.08, .b = 0.12, .a = 1.0 } });

    if (st.app.resources.get(scripting_host.ScriptDrawQueue)) |q| {
        for (q.rects.items) |r| {
            try st.cmds.append(st.allocator, .{
                .rect = .{
                    .x = r.x,
                    .y = r.y,
                    .width = r.width,
                    .height = r.height,
                    .color = .{ .r = r.r, .g = r.g, .b = r.b, .a = r.a },
                },
            });
        }
    }

    if (st.has_ui) {
        try st.tree.paint(st.allocator, &st.cmds);
    }

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, st.cmds.items);
    _ = try st.gfx.present(st.rt);
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var headless = std.mem.eql(u8, "headless", "never");
    var headless_ticks: u64 = 60;
    var parallel = false;
    var typings_dir: ?[]const u8 = null;
    defer if (typings_dir) |dir| allocator.free(dir);
    {
        var args_it = try init.minimal.args.iterateAllocator(allocator);
        defer args_it.deinit();
        _ = args_it.next();
        while (args_it.next()) |arg| {
            if (std.mem.eql(u8, arg, "--headless")) {
                headless = true;
            } else if (std.mem.eql(u8, arg, "--parallel")) {
                parallel = true;
            } else if (std.mem.eql(u8, arg, "--emit-typings")) {
                typings_dir = try allocator.dupe(u8, args_it.next() orelse return error.MissingTypingsDirectory);
            } else if (std.mem.eql(u8, arg, "--ticks")) {
                if (args_it.next()) |val| {
                    headless_ticks = std.fmt.parseInt(u64, val, 10) catch 60;
                }
            }
        }
    }

    const manifest_bytes = runtime_shared.readFileCwd(allocator, io, "game.toml") catch |err| {
        std.debug.print("[zengy-runtime] could not read 'game.toml' in current directory: {}\n", .{err});
        return err;
    };
    defer allocator.free(manifest_bytes);

    var manifest = try toml_format.TomlService.parseGameManifest(allocator, manifest_bytes);
    defer manifest.deinit(allocator);

    if (typings_dir) |dir| return runtime_shared.emitTypings(allocator, io, &manifest, dir);
    if (std.mem.eql(u8, manifest.mode, "headless")) {
        headless = true;
    }

    const title = manifest.title;
    const width: u32 = manifest.width;
    const height: u32 = manifest.height;
    const entry_script: ?[]const u8 = if (manifest.entry_script.len > 0) manifest.entry_script else null;
    const ui_path: ?[]const u8 = if (manifest.ui.len > 0) manifest.ui else null;

    if (headless) return runtime_shared.runHeadless(allocator, io, &manifest, headless_ticks, parallel);

    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0, .enable_parallel = parallel });
    defer app.deinit();

    try zengy.bootstrap.registerModules(&app, .{
        .profile = .desktop,
        .renderer = .{ .ui = ui_path != null },
    });
    try composition.register(&app, &manifest);

    try app.resources.insert(window_sdl3.WindowConfig, .{
        .title = title,
        .width = width,
        .height = height,
        .resizable = true,
    });

    try app.scheduler.addSystem(.{ .name = "runtime.fixed_update", .stage = .fixed_update, .run = runtimeFixedUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.update", .stage = .update, .run = runtimeUpdateSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.render", .stage = .render_extract, .run = runtimeRenderSystem });
    try app.scheduler.addSystem(.{ .name = "runtime.destroy", .stage = .shutdown, .run = runtimeDestroySystem });

    _ = try runtime_shared.initializeWithDynamicPlugins(&app, allocator, io, manifest.plugins);

    const i_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));
    const u_entry = try app.services.getService("engine.ui.tree", 1);
    const tree: *ui_core.UiTree = @ptrCast(@alignCast(@constCast(u_entry.api_ptr)));

    var has_ui = false;
    if (ui_path) |up| {
        const ui_src = try runtime_shared.readFileCwd(allocator, io, up);
        defer allocator.free(ui_src);
        try composition.loadUi(allocator, ui_src, tree, &manifest);
        has_ui = true;
    }

    const host_opt: ?*scripting_host.ScriptingHost = app.resources.get(scripting_host.ScriptingHost);
    var loaded_script: ?scripting_host.ScriptModuleHandle = null;
    if (entry_script) |sp| {
        const host = host_opt.?;
        const src = try runtime_shared.readFileCwd(allocator, io, sp);
        defer allocator.free(src);
        const rt_idx = host.findRuntimeByLanguage(try composition.scriptLanguage(&manifest)) orelse return error.MissingScriptingRuntime;
        loaded_script = try host.loadScript(rt_idx, sp, src);
    }

    const px = window_sdl3.pixelSize(&app);
    const rt = try gfx.createSurface(1, if (px) |p| p.width else width, if (px) |p| p.height else height);

    try app.resources.insert(RuntimeState, .{
        .allocator = allocator,
        .app = &app,
        .input = input,
        .gfx = gfx,
        .tree = tree,
        .has_ui = has_ui,
        .host = host_opt,
        .script = loaded_script,
        .rt = rt,
        .cmds = .empty,
    });
    const st_ptr = app.resources.get(RuntimeState).?;
    defer st_ptr.cmds.deinit(allocator);

    if (loaded_script) |sc| {
        runtime_shared.invokeOptionalHook(&st_ptr.hooks, .start, host_opt.?, sc, "start", "");
    }

    _ = try app.events.subscribe(9010, "ui.action", onUiAction, st_ptr);

    try window_sdl3.runVisualLoop(&app);
}
