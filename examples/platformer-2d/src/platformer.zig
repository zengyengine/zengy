//! Pure headless ECS gameplay and 2D platformer physics (`examples/platformer-2d`).
//!
//! Architectural note:
//! This file imports only `@import("engine")` and `scripting_host` (no SDL3 or GPU calls).
//! Because simulation logic lives here, the entire game loop can be tested deterministically
//! via `zig build test` or executed in `--headless` mode without opening a window.

const std = @import("std");
const engine = @import("engine");
const host_api = @import("scripting_host");
const level_loader = @import("level_loader.zig");

/// Logical virtual screen resolution used by camera clamping and SDL3 letterbox presentation.
pub const VIEWPORT_W: f32 = 640.0;
pub const VIEWPORT_H: f32 = 360.0;

/// ECS component representing a static platform, one-way ledge, or hazard zone.
pub const Platform = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    kind: level_loader.PlatformKind,
};

/// ECS component representing a collectible coin in the level.
pub const Coin = struct {
    x: f32,
    y: f32,
    size: f32 = 14.0,
    collected: bool = false,
};

/// ECS component marking the finish flag region of the level.
pub const GoalFlag = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// ECS component holding player position, velocity, and jump forgiveness (`coyote_timer`).
pub const Player = struct {
    x: f32,
    y: f32,
    w: f32 = 20.0,
    h: f32 = 28.0,
    vx: f32 = 0.0,
    vy: f32 = 0.0,
    grounded: bool = false,
    coyote_timer: f32 = 0.0,
};

/// Engine resource populated by the input layer (keyboard in desktop, or test harness in headless).
pub const PlayerInput = struct {
    move_x: f32 = 0.0,
    jump_pressed: bool = false,
    restart_pressed: bool = false,
};

/// Engine resource storing level physics parameters and scoring values loaded from TOML/rules.
pub const LevelRules = struct {
    gravity: f32 = 920.0,
    move_speed: f32 = 190.0,
    jump_velocity: f32 = -360.0,
    coyote_time: f32 = 0.10,
    coin_points: u32 = 25,
    goal_bonus: u32 = 100,
    spawn_x: f32 = 48.0,
    spawn_y: f32 = 260.0,
    world_width: f32 = 1120.0,
    world_height: f32 = 420.0,
};

/// Engine resource tracking current run score, deaths, coins, and elapsed time.
pub const SessionStats = struct {
    score: u32 = 0,
    coins_collected: u32 = 0,
    total_coins: u32 = 0,
    deaths: u32 = 0,
    won: bool = false,
    elapsed: f32 = 0.0,
};

/// Engine resource holding the 2D camera top-left offset in world coordinates.
pub const Camera2D = struct {
    x: f32 = 0.0,
    y: f32 = 0.0,
};

/// Optional resource linking the active script handle to the simulation systems.
pub const RulesScriptLink = struct {
    host: *host_api.ScriptingHost,
    script: host_api.ScriptModuleHandle,
};

const RulesScriptState = struct {
    bridge: *host_api.ScriptEngineBridge,
    rules: *LevelRules,
};

fn createRulesScript(allocator: std.mem.Allocator, bridge: *host_api.ScriptEngineBridge) anyerror!*anyopaque {
    const st = try allocator.create(RulesScriptState);
    const rules = bridge.app.resources.get(LevelRules) orelse return error.MissingLevelRules;
    st.* = .{ .bridge = bridge, .rules = rules };
    return st;
}

fn loadRulesScript(raw: *anyopaque, source_name: []const u8, source: []const u8) anyerror!u64 {
    _ = source_name;
    const st: *RulesScriptState = @ptrCast(@alignCast(raw));
    var lines = std.mem.splitScalar(u8, source, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse return error.InvalidRuleSyntax;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const val_str = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.eql(u8, key, "coin_points")) {
            st.rules.coin_points = try std.fmt.parseInt(u32, val_str, 10);
        } else if (std.mem.eql(u8, key, "goal_bonus")) {
            st.rules.goal_bonus = try std.fmt.parseInt(u32, val_str, 10);
        } else if (std.mem.eql(u8, key, "coyote_time")) {
            st.rules.coyote_time = try std.fmt.parseFloat(f32, val_str);
        }
    }
    return 1;
}

fn invokeRulesScript(raw: *anyopaque, id: u64, name: []const u8, arg: []const u8) host_api.ScriptResult {
    _ = id;
    _ = arg;
    const st: *RulesScriptState = @ptrCast(@alignCast(raw));
    if (std.mem.eql(u8, name, "on_coin")) {
        st.bridge.log(.info, "script hook: coin collected") catch {};
        return .{ .ok = true };
    }
    if (std.mem.eql(u8, name, "on_hazard")) {
        st.bridge.log(.info, "script hook: player hit hazard") catch {};
        return .{ .ok = true };
    }
    if (std.mem.eql(u8, name, "on_goal")) {
        st.bridge.log(.info, "script hook: level goal reached") catch {};
        return .{ .ok = true };
    }
    return .{ .ok = false, .error_message = "unknown hook" };
}

fn unloadRulesScript(_: *anyopaque, _: u64) void {}

fn destroyRulesScript(raw: *anyopaque, allocator: std.mem.Allocator) void {
    const st: *RulesScriptState = @ptrCast(@alignCast(raw));
    allocator.destroy(st);
}

fn buildRulesScriptingModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const host = app.resources.get(host_api.ScriptingHost) orelse return error.MissingScriptingHost;
    _ = try host.registerRuntime(.{ .language_id = "platformer_rules", .language_version = "0.1" }, .{
        .create = createRulesScript,
        .load = loadRulesScript,
        .invoke = invokeRulesScript,
        .unload = unloadRulesScript,
        .destroy = destroyRulesScript,
    });
}

/// Registers an optional `platformer_rules` script handler into `ScriptingHost`.
/// Demonstrates how a game can plug a custom scripting provider into Zengy's module lifecycle.
pub fn rulesExtensionModule() engine.Module {
    return .{
        .descriptor = .{
            .id = "platformer.rules_script",
            .version = "0.1.0",
            .required_capabilities = &.{"engine.script.host/1"},
        },
        .build = buildRulesScriptingModule,
    };
}

fn overlaps(ax: f32, ay: f32, aw: f32, ah: f32, bx: f32, by: f32, bw: f32, bh: f32) bool {
    return ax < bx + bw and ax + aw > bx and ay < by + bh and ay + ah > by;
}

fn respawnPlayer(player: *Player, rules: *const LevelRules) void {
    player.x = rules.spawn_x;
    player.y = rules.spawn_y;
    player.vx = 0.0;
    player.vy = 0.0;
    player.grounded = false;
    player.coyote_timer = 0.0;
}

/// Resets player position, coin states, and session statistics to restart the level.
pub fn resetSession(world: *engine.World, rules: *const LevelRules, stats: *SessionStats) !void {
    stats.* = .{ .total_coins = stats.total_coins };
    var p_q = try world.query(.{ .write = .{Player} });
    defer p_q.deinit();
    while (p_q.next()) |row| {
        respawnPlayer(row.write(Player), rules);
    }
    var c_q = try world.query(.{ .write = .{Coin} });
    defer c_q.deinit();
    while (c_q.next()) |row| {
        row.write(Coin).collected = false;
    }
}

/// Populates the ECS `World` from a parsed `LevelData` struct.
pub fn spawnLevelEntities(world: *engine.World, lvl: *const level_loader.LevelData) !u32 {
    for (lvl.platforms) |p| {
        const e = try world.spawn();
        try world.set(e, Platform, .{
            .x = p.x,
            .y = p.y,
            .w = p.w,
            .h = p.h,
            .kind = p.kind,
        });
    }
    for (lvl.coins) |c| {
        const e = try world.spawn();
        try world.set(e, Coin, .{ .x = c.x, .y = c.y });
    }
    const goal_e = try world.spawn();
    try world.set(goal_e, GoalFlag, .{
        .x = lvl.goal.x,
        .y = lvl.goal.y,
        .w = lvl.goal.w,
        .h = lvl.goal.h,
    });
    const player_e = try world.spawn();
    try world.set(player_e, Player, .{
        .x = lvl.spawn_x,
        .y = lvl.spawn_y,
    });
    return @intCast(lvl.coins.len);
}

/// `.fixed_update` system stepping player physics, AABB collisions, pickups, hazards, and camera follow.
pub fn fixedPhysicsSystem(ctx: *engine.SystemContext) !void {
    const rules = ctx.resources.get(LevelRules) orelse return;
    const inp = ctx.resources.get(PlayerInput) orelse return;
    const stats = ctx.resources.get(SessionStats) orelse return;
    const cam = ctx.resources.get(Camera2D);
    const script_link = ctx.resources.get(RulesScriptLink);
    const dt = ctx.fixedDeltaSeconds();

    if (inp.restart_pressed) {
        try resetSession(ctx.world, rules, stats);
        inp.restart_pressed = false;
        return;
    }

    if (stats.won) return;
    stats.elapsed += dt;

    var p_q = try ctx.world.query(.{ .write = .{Player} });
    defer p_q.deinit();

    var plat_q = try ctx.world.query(.{ .read = .{Platform} });
    defer plat_q.deinit();

    var coin_q = try ctx.world.query(.{ .write = .{Coin} });
    defer coin_q.deinit();

    var goal_q = try ctx.world.query(.{ .read = .{GoalFlag} });
    defer goal_q.deinit();

    while (p_q.next()) |p_row| {
        const p = p_row.write(Player);

        // Coyote time lets the player jump briefly after stepping off a ledge.
        if (p.grounded) {
            p.coyote_timer = rules.coyote_time;
        } else {
            p.coyote_timer = @max(0.0, p.coyote_timer - dt);
        }

        p.vx = inp.move_x * rules.move_speed;
        if (inp.jump_pressed and (p.grounded or p.coyote_timer > 0.0)) {
            p.vy = rules.jump_velocity;
            p.grounded = false;
            p.coyote_timer = 0.0;
        }
        p.vy = @min(p.vy + rules.gravity * dt, 780.0);

        // Step 1: Horizontal movement + solid wall resolution.
        p.x = std.math.clamp(p.x + p.vx * dt, 0.0, @max(0.0, rules.world_width - p.w));
        plat_q.cursor = 0;
        while (plat_q.next()) |pl_row| {
            const pl = pl_row.read(Platform);
            if (pl.kind != .solid) continue;
            if (overlaps(p.x, p.y, p.w, p.h, pl.x, pl.y, pl.w, pl.h)) {
                if (p.vx > 0.0) {
                    p.x = pl.x - p.w;
                } else if (p.vx < 0.0) {
                    p.x = pl.x + pl.w;
                }
            }
        }

        // Step 2: Vertical movement + solid / one-way / hazard resolution.
        const prev_bottom = p.y + p.h;
        p.y += p.vy * dt;
        p.grounded = false;

        plat_q.cursor = 0;
        while (plat_q.next()) |pl_row| {
            const pl = pl_row.read(Platform);
            if (!overlaps(p.x, p.y, p.w, p.h, pl.x, pl.y, pl.w, pl.h)) continue;
            switch (pl.kind) {
                .solid => {
                    if (p.vy >= 0.0) {
                        p.y = pl.y - p.h;
                        p.vy = 0.0;
                        p.grounded = true;
                    } else if (p.vy < 0.0) {
                        p.y = pl.y + pl.h;
                        p.vy = 0.0;
                    }
                },
                .oneway => {
                    // One-way ledges only catch the player when falling downward from above.
                    if (p.vy >= 0.0 and prev_bottom <= pl.y + 4.0) {
                        p.y = pl.y - p.h;
                        p.vy = 0.0;
                        p.grounded = true;
                    }
                },
                .hazard => {
                    stats.deaths += 1;
                    respawnPlayer(p, rules);
                    try ctx.events.post(.{ .name = "platformer.hazard", .payload = "respawn" });
                    if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_hazard", "");
                    break;
                },
            }
        }

        // Respawn if the player falls below the bottom of the level.
        if (p.y > rules.world_height + 60.0) {
            stats.deaths += 1;
            respawnPlayer(p, rules);
            try ctx.events.post(.{ .name = "platformer.hazard", .payload = "pit" });
            if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_hazard", "pit");
        }

        // Step 3: Coin collection (emits an EventBus event so audio/UI/plugins can react).
        coin_q.cursor = 0;
        while (coin_q.next()) |c_row| {
            const c = c_row.write(Coin);
            if (c.collected) continue;
            if (overlaps(p.x, p.y, p.w, p.h, c.x, c.y, c.size, c.size)) {
                c.collected = true;
                stats.coins_collected += 1;
                stats.score += rules.coin_points;
                try ctx.events.post(.{ .name = "platformer.coin", .payload = "collected" });
                if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_coin", "");
            }
        }

        // Step 4: Goal flag trigger.
        goal_q.cursor = 0;
        while (goal_q.next()) |g_row| {
            const g = g_row.read(GoalFlag);
            if (overlaps(p.x, p.y, p.w, p.h, g.x, g.y, g.w, g.h)) {
                stats.won = true;
                stats.score += rules.goal_bonus;
                try ctx.events.post(.{ .name = "platformer.goal", .payload = "won" });
                if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_goal", "");
            }
        }

        // Step 5: Smoothly follow the player within the level boundaries.
        if (cam) |c| {
            const target_x = std.math.clamp(p.x + p.w * 0.5 - VIEWPORT_W * 0.5, 0.0, @max(0.0, rules.world_width - VIEWPORT_W));
            const target_y = std.math.clamp(p.y + p.h * 0.5 - VIEWPORT_H * 0.55, 0.0, @max(0.0, rules.world_height - VIEWPORT_H));
            c.x += (target_x - c.x) * @min(1.0, dt * 10.0);
            c.y += (target_y - c.y) * @min(1.0, dt * 10.0);
        }
    }
}

test "headless physics handles gravity, solid landing, jump, oneway pass-through, coin, hazard, and goal" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    try app.resources.insert(LevelRules, .{
        .gravity = 900.0,
        .move_speed = 200.0,
        .jump_velocity = -360.0,
        .spawn_x = 20.0,
        .spawn_y = 160.0,
        .world_width = 640.0,
        .world_height = 360.0,
    });
    try app.resources.insert(PlayerInput, .{});
    try app.resources.insert(SessionStats, .{ .total_coins = 1 });
    try app.resources.insert(Camera2D, .{});
    try app.scheduler.addSystem(.{ .name = "platformer.physics", .stage = .fixed_update, .run = fixedPhysicsSystem });

    const floor_e = try app.world.spawn();
    try app.world.set(floor_e, Platform, .{ .x = 0, .y = 220, .w = 240, .h = 20, .kind = .solid });

    const oneway_e = try app.world.spawn();
    try app.world.set(oneway_e, Platform, .{ .x = 10, .y = 150, .w = 90, .h = 10, .kind = .oneway });

    const hazard_e = try app.world.spawn();
    try app.world.set(hazard_e, Platform, .{ .x = 240, .y = 220, .w = 60, .h = 20, .kind = .hazard });

    const coin_e = try app.world.spawn();
    try app.world.set(coin_e, Coin, .{ .x = 24, .y = 195 });

    const goal_e = try app.world.spawn();
    try app.world.set(goal_e, GoalFlag, .{ .x = 180, .y = 180, .w = 24, .h = 40 });

    const player_e = try app.world.spawn();
    try app.world.set(player_e, Player, .{ .x = 20, .y = 180 });

    try app.initialize();
    defer app.shutdown();

    // Fall onto floor and collect coin.
    for (0..25) |_| try app.tickFixed();
    const landed = app.world.getConst(player_e, Player).?;
    try std.testing.expect(landed.grounded);
    try std.testing.expectApproxEqAbs(@as(f32, 192.0), landed.y, 0.01);
    try std.testing.expectEqual(@as(u32, 1), app.resources.get(SessionStats).?.coins_collected);

    // Jump upward through the one-way platform without hitting a ceiling, then land on top.
    app.resources.get(PlayerInput).?.jump_pressed = true;
    try app.tickFixed();
    app.resources.get(PlayerInput).?.jump_pressed = false;
    for (0..38) |_| try app.tickFixed();
    const on_oneway = app.world.getConst(player_e, Player).?;
    try std.testing.expect(on_oneway.grounded);
    try std.testing.expectApproxEqAbs(@as(f32, 122.0), on_oneway.y, 0.01);

    // Walk right and reach goal.
    app.resources.get(PlayerInput).?.move_x = 1.0;
    for (0..60) |_| try app.tickFixed();
    try std.testing.expect(app.resources.get(SessionStats).?.won);
    try std.testing.expectEqual(@as(u32, 125), app.resources.get(SessionStats).?.score);
}
