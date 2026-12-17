//! Entrypoint for the 2D Platformer Game Example (`examples/platformer-2d`).
//!
//! Organization overview:
//! - `src/level_loader.zig`: parses `.toml` levels and `.json` theme palettes.
//! - `src/platformer.zig`: pure headless ECS simulation (physics, collisions, coins, goal).
//! - `src/main.zig` (this file): wires `engine.App`, reads keyboard input, and draws the world
//!   using SDL3's lightweight 2D renderer (zero 3D or wgpu dependencies).

const std = @import("std");
const engine = @import("engine");
const window = @import("window_sdl3");
const sdl = @import("sdl3_c");
const host_api = @import("scripting_host");
const level_loader = @import("level_loader.zig");
const sim = @import("platformer.zig");

const CliArgs = struct {
    level_path: []const u8 = "levels/world1.toml",
    theme_path: []const u8 = "data/theme.json",
    plugin_path: ?[]const u8 = null,
    headless: bool = false,
    smoke: bool = false,
    ticks: u64 = 60,
};

fn parseCli(allocator: std.mem.Allocator, minimal_args: std.process.Args) !CliArgs {
    var out = CliArgs{};
    var it = try minimal_args.iterateAllocator(allocator);
    defer it.deinit();
    _ = it.next();
    while (it.next()) |arg| {
        if (std.mem.eql(u8, arg, "--smoke")) {
            out.smoke = true;
        } else if (std.mem.eql(u8, arg, "--headless")) {
            out.headless = true;
        } else if (std.mem.eql(u8, arg, "--ticks")) {
            if (it.next()) |val| out.ticks = std.fmt.parseInt(u64, val, 10) catch 60;
        } else if (std.mem.eql(u8, arg, "--theme")) {
            if (it.next()) |val| out.theme_path = val;
        } else if (std.mem.eql(u8, arg, "--plugin")) {
            if (it.next()) |val| out.plugin_path = val;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            out.level_path = arg;
        }
    }
    return out;
}

fn axis(pos: bool, neg: bool) f32 {
    return @as(f32, @floatFromInt(@intFromBool(pos))) - @as(f32, @floatFromInt(@intFromBool(neg)));
}

/// Renders all ECS entities (platforms, goal, coins, player) and HUD onto the SDL3 2D renderer.
fn drawScene(
    renderer: *sdl.SDL_Renderer,
    world: *engine.World,
    cam: sim.Camera2D,
    stats: sim.SessionStats,
    theme: level_loader.ThemeColors,
    level_title: []const u8,
) !void {
    if (!sdl.SDL_SetRenderDrawColor(renderer, theme.sky[0], theme.sky[1], theme.sky[2], 255) or !sdl.SDL_RenderClear(renderer)) return error.DrawFailed;

    // Subtle parallax background grid scrolling at 40% of camera speed.
    if (!sdl.SDL_SetRenderDrawColor(renderer, theme.grid[0], theme.grid[1], theme.grid[2], 255)) return error.DrawFailed;
    const grid_offset_x = @mod(cam.x * 0.4, 32.0);
    for (0..22) |col| {
        const x: f32 = @as(f32, @floatFromInt(col * 32)) - grid_offset_x;
        if (!sdl.SDL_RenderLine(renderer, x, 30, x, sim.VIEWPORT_H)) return error.DrawFailed;
    }
    for (0..12) |row| {
        const y: f32 = @floatFromInt(30 + row * 32);
        if (!sdl.SDL_RenderLine(renderer, 0, y, sim.VIEWPORT_W, y)) return error.DrawFailed;
    }

    // Draw platforms (`solid`, `oneway`, and `hazard`).
    var plat_q = try world.query(.{ .read = .{sim.Platform} });
    defer plat_q.deinit();
    while (plat_q.next()) |row| {
        const pl = row.read(sim.Platform);
        const sx = pl.x - cam.x;
        const sy = pl.y - cam.y;
        const rect = sdl.SDL_FRect{ .x = sx, .y = sy, .w = pl.w, .h = pl.h };
        switch (pl.kind) {
            .solid => {
                _ = sdl.SDL_SetRenderDrawColor(renderer, theme.solid_body[0], theme.solid_body[1], theme.solid_body[2], 255);
                _ = sdl.SDL_RenderFillRect(renderer, &rect);
                const top_cap = sdl.SDL_FRect{ .x = sx, .y = sy, .w = pl.w, .h = @min(4.0, pl.h) };
                _ = sdl.SDL_SetRenderDrawColor(renderer, theme.solid_top[0], theme.solid_top[1], theme.solid_top[2], 255);
                _ = sdl.SDL_RenderFillRect(renderer, &top_cap);
            },
            .oneway => {
                _ = sdl.SDL_SetRenderDrawColor(renderer, theme.oneway[0], theme.oneway[1], theme.oneway[2], 255);
                _ = sdl.SDL_RenderFillRect(renderer, &rect);
            },
            .hazard => {
                _ = sdl.SDL_SetRenderDrawColor(renderer, theme.hazard[0], theme.hazard[1], theme.hazard[2], 255);
                _ = sdl.SDL_RenderFillRect(renderer, &rect);
            },
        }
    }

    // Draw finish flag.
    var goal_q = try world.query(.{ .read = .{sim.GoalFlag} });
    defer goal_q.deinit();
    while (goal_q.next()) |row| {
        const g = row.read(sim.GoalFlag);
        const pole = sdl.SDL_FRect{ .x = g.x - cam.x, .y = g.y - cam.y, .w = 4.0, .h = g.h };
        const banner = sdl.SDL_FRect{ .x = g.x - cam.x + 4.0, .y = g.y - cam.y, .w = g.w - 4.0, .h = 16.0 };
        _ = sdl.SDL_SetRenderDrawColor(renderer, 226, 232, 240, 255);
        _ = sdl.SDL_RenderFillRect(renderer, &pole);
        _ = sdl.SDL_SetRenderDrawColor(renderer, theme.goal[0], theme.goal[1], theme.goal[2], 255);
        _ = sdl.SDL_RenderFillRect(renderer, &banner);
    }

    // Draw remaining coins with a gentle vertical bob.
    var coin_q = try world.query(.{ .read = .{sim.Coin} });
    defer coin_q.deinit();
    const bob = @sin(stats.elapsed * 4.5) * 3.0;
    while (coin_q.next()) |row| {
        const c = row.read(sim.Coin);
        if (c.collected) continue;
        const rect = sdl.SDL_FRect{ .x = c.x - cam.x, .y = c.y - cam.y + bob, .w = c.size, .h = c.size };
        _ = sdl.SDL_SetRenderDrawColor(renderer, theme.coin[0], theme.coin[1], theme.coin[2], 255);
        _ = sdl.SDL_RenderFillRect(renderer, &rect);
    }

    // Draw player box.
    var p_q = try world.query(.{ .read = .{sim.Player} });
    defer p_q.deinit();
    while (p_q.next()) |row| {
        const p = row.read(sim.Player);
        const rect = sdl.SDL_FRect{ .x = p.x - cam.x, .y = p.y - cam.y, .w = p.w, .h = p.h };
        _ = sdl.SDL_SetRenderDrawColor(renderer, theme.player[0], theme.player[1], theme.player[2], 255);
        _ = sdl.SDL_RenderFillRect(renderer, &rect);
    }

    // Draw top HUD bar.
    const hud_bar = sdl.SDL_FRect{ .x = 0, .y = 0, .w = sim.VIEWPORT_W, .h = 28 };
    _ = sdl.SDL_SetRenderDrawColor(renderer, 15, 23, 42, 235);
    _ = sdl.SDL_RenderFillRect(renderer, &hud_bar);

    var hud_buf: [160]u8 = @splat(0);
    const hud_slice = std.fmt.bufPrint(
        hud_buf[0 .. hud_buf.len - 1],
        "{s} | Coins {d}/{d} | Score {d} | Deaths {d} | [R] Reset [Esc] Quit",
        .{ level_title, stats.coins_collected, stats.total_coins, stats.score, stats.deaths },
    ) catch "Platformer 2D";
    if (hud_slice.len < hud_buf.len) hud_buf[hud_slice.len] = 0;
    const hud_ptr: [*:0]const u8 = if (hud_slice.ptr == @as([*]u8, &hud_buf)) @ptrCast(&hud_buf) else "Platformer 2D";
    _ = sdl.SDL_SetRenderDrawColor(renderer, 241, 245, 249, 255);
    if (!sdl.SDL_RenderDebugText(renderer, 10, 10, hud_ptr)) return error.DrawFailed;

    if (stats.won) {
        const win_box = sdl.SDL_FRect{ .x = 150, .y = 135, .w = 340, .h = 56 };
        _ = sdl.SDL_SetRenderDrawColor(renderer, 15, 23, 42, 240);
        _ = sdl.SDL_RenderFillRect(renderer, &win_box);
        _ = sdl.SDL_SetRenderDrawColor(renderer, 74, 222, 128, 255);
        if (!sdl.SDL_RenderDebugText(renderer, 185, 158, "STAGE CLEAR! Press R to replay or Esc to quit")) return error.DrawFailed;
    }

    if (!sdl.SDL_RenderPresent(renderer)) return error.PresentFailed;
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const cli = try parseCli(allocator, init.minimal.args);

    // 1. Load external TOML level and JSON color theme from disk.
    const level_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, cli.level_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(level_bytes);
    var lvl = try level_loader.parseLevelToml(allocator, level_bytes);
    defer lvl.deinit(allocator);

    var theme = level_loader.ThemeColors{};
    if (std.Io.Dir.cwd().readFileAlloc(init.io, cli.theme_path, allocator, .limited(256 * 1024))) |theme_bytes| {
        defer allocator.free(theme_bytes);
        theme = try level_loader.parseThemeJson(allocator, theme_bytes);
    } else |_| {}

    // 2. Initialize Zengy `App` with fixed 60 Hz physics timestep.
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    if (!cli.headless) {
        try app.registerModule(window.module());
        const title_z = try allocator.dupeSentinel(u8, lvl.title, 0);
        defer allocator.free(title_z);
        try app.resources.insert(window.WindowConfig, .{
            .title = title_z,
            .width = 1280,
            .height = 720,
            .resizable = true,
        });
    }

    // 3. Register scripting support + gameplay resources + ECS entities + fixed-step physics system.
    try app.registerModule(host_api.module());
    try app.registerModule(sim.rulesExtensionModule());

    try app.resources.insert(sim.LevelRules, .{
        .gravity = lvl.gravity,
        .move_speed = lvl.move_speed,
        .jump_velocity = lvl.jump_velocity,
        .spawn_x = lvl.spawn_x,
        .spawn_y = lvl.spawn_y,
        .world_width = lvl.world_width,
        .world_height = lvl.world_height,
    });
    try app.resources.insert(sim.PlayerInput, .{});
    try app.resources.insert(sim.Camera2D, .{});

    const total_coins = try sim.spawnLevelEntities(&app.world, &lvl);
    try app.resources.insert(sim.SessionStats, .{ .total_coins = total_coins });
    try app.scheduler.addSystem(.{ .name = "platformer.physics", .stage = .fixed_update, .run = sim.fixedPhysicsSystem });

    // Optional native C ABI plugin support before `app.initialize()`.
    if (cli.plugin_path) |plug| {
        const plugin_host = try app.ensurePluginHost();
        const handle = try plugin_host.loadSharedLibrary(plug);
        if (plugin_host.startPlugin(handle) != .ok) return error.PluginStartFailed;
    }

    try app.initialize();
    defer app.shutdown();

    if (lvl.entry_script.len > 0) {
        const script_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, lvl.entry_script, allocator, .limited(512 * 1024));
        defer allocator.free(script_bytes);
        const host = app.resources.get(host_api.ScriptingHost).?;
        const rt_idx = host.findRuntimeByLanguage("platformer_rules").?;
        const script_handle = try host.loadScript(rt_idx, lvl.entry_script, script_bytes);
        try app.resources.insert(sim.RulesScriptLink, .{ .host = host, .script = script_handle });
    }

    // 4a. Headless mode: advance `N` deterministic physics steps without opening a window.
    if (cli.headless) {
        for (0..cli.ticks) |_| try app.tickFixed();
        const stats = app.resources.get(sim.SessionStats).?.*;
        std.debug.print(
            "{{\"mode\":\"headless\",\"level\":\"{s}\",\"ticks\":{d},\"coins\":{d},\"score\":{d},\"deaths\":{d},\"status\":\"ok\"}}\n",
            .{ lvl.title, cli.ticks, stats.coins_collected, stats.score, stats.deaths },
        );
        return;
    }

    // 4b. Interactive desktop loop: poll SDL input, tick ECS, and draw frame via SDL3 2D renderer.
    const native = window.sdlWindowOpaque(&app) orelse return error.MissingWindow;
    const renderer = sdl.SDL_CreateRenderer(@ptrCast(@alignCast(native)), null) orelse return error.RendererUnavailable;
    defer sdl.SDL_DestroyRenderer(renderer);
    if (!sdl.SDL_SetRenderLogicalPresentation(renderer, 640, 360, sdl.SDL_LOGICAL_PRESENTATION_LETTERBOX)) return error.ViewportFailed;

    var previous = sdl.SDL_GetTicks();
    while (!app.should_quit) {
        window.pollEvents(&app);
        if (window.closeRequested(&app)) break;

        const now = sdl.SDL_GetTicks();
        const dt = @as(f64, @floatFromInt(@min(now - previous, 100))) / 1000.0;
        previous = now;

        const keys = sdl.SDL_GetKeyboardState(null);
        if (keys[sdl.SDL_SCANCODE_ESCAPE]) break;

        const inp = app.resources.get(sim.PlayerInput).?;
        inp.move_x = axis(
            keys[sdl.SDL_SCANCODE_D] or keys[sdl.SDL_SCANCODE_RIGHT],
            keys[sdl.SDL_SCANCODE_A] or keys[sdl.SDL_SCANCODE_LEFT],
        );
        inp.jump_pressed = keys[sdl.SDL_SCANCODE_SPACE] or keys[sdl.SDL_SCANCODE_W] or keys[sdl.SDL_SCANCODE_UP];
        inp.restart_pressed = keys[sdl.SDL_SCANCODE_R];

        try app.tick(dt);
        _ = app.events.drain();

        const cam = app.resources.get(sim.Camera2D).?.*;
        const stats = app.resources.get(sim.SessionStats).?.*;
        try drawScene(renderer, &app.world, cam, stats, theme, lvl.title);

        if (cli.smoke) break;
        const spent = sdl.SDL_GetTicks() - now;
        if (spent < 16) sdl.SDL_Delay(@intCast(16 - spent));
    }

    if (cli.smoke) {
        std.debug.print("[platformer-2d] smoke ok: '{s}' (coins={d})\n", .{ lvl.title, total_coins });
    }
}
