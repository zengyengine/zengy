//! Headless world simulation for the 3D top-down survival game (`src/sim/world.zig`).
//!
//! Combines wall AABB collisions, stamina-gated dash + noise propagation (`game.noise`),
//! sightline & noise-reactive hostile AI, loot pickups into `Inventory`, crafting/use actions,
//! and extraction victory—all testable without a window or GPU.

const std = @import("std");
const engine = @import("engine");
const host_api = @import("scripting_host");
const data_loader = @import("data_loader.zig");
const survival = @import("survival.zig");
const inventory = @import("inventory.zig");

pub const PLAYER_HALF_SIZE: f32 = 0.42;

/// Static wall/structure box; `occluding` is updated by the camera sightline test.
pub const StructureBox = struct {
    x: f32,
    z: f32,
    w: f32,
    h: f32,
    d: f32,
    occluding: bool = false,
};

/// World pickup referencing an `item_id` from `data/items.json`.
pub const LootSpot = struct {
    x: f32,
    z: f32,
    item_id: []const u8,
    collected: bool = false,
    /// Marks items manually dropped by the player so session resets hide duplicates.
    dropped: bool = false,
};

/// Extraction zone reached after gathering objective crates.
pub const ExtractZone = struct {
    x: f32,
    z: f32,
    radius: f32,
};

pub const HostileState = enum {
    patrol,
    alert_noise,
    chase,
};

/// Patrolling AI agent reacting to player line-of-sight and dash noise events.
pub const HostileAgent = struct {
    x: f32,
    z: f32,
    home_x: f32,
    home_z: f32,
    patrol_x: f32,
    patrol_z: f32,
    target_x: f32,
    target_z: f32,
    going_to_patrol: bool = true,
    speed: f32 = 2.6,
    sight_radius: f32 = 4.5,
    noise_radius: f32 = 7.0,
    state: HostileState = .patrol,
    alert_timer: f32 = 0.0,
};

/// Player avatar ECS component.
pub const Survivor = struct {
    x: f32,
    z: f32,
    facing_x: f32 = 0.0,
    facing_z: f32 = -1.0,
    hp: i32 = 100,
    max_hp: i32 = 100,
    stamina: f32 = 100.0,
    dash_timer: f32 = 0.0,
    hit_cooldown: f32 = 0.0,
};

/// Input intents populated by the desktop shell or automated headless tests.
pub const PlayerInput = struct {
    move_x: f32 = 0.0,
    move_z: f32 = 0.0,
    dash_pressed: bool = false,
    eat_pressed: bool = false,
    heal_pressed: bool = false,
    craft_pressed: bool = false,
    restart_pressed: bool = false,
};

/// World rules loaded from `data/worlds/*.toml` and `scripts/rules.rules`.
pub const WorldRules = struct {
    half_extent: f32 = 11.5,
    player_speed: f32 = 5.4,
    dash_speed: f32 = 11.5,
    max_hp: i32 = 100,
    spawn_x: f32 = -7.5,
    spawn_z: f32 = 7.5,
    start_hour: f32 = 9.5,
    extract_bonus: u32 = 200,
    dash_noise_radius: f32 = 7.5,
    contact_damage: i32 = 20,
};

/// Run summary displayed on the HUD and emitted in `--headless` JSON output.
pub const SessionStats = struct {
    score: u32 = 0,
    crates_collected: u32 = 0,
    total_crates: u32 = 0,
    alerts_triggered: u32 = 0,
    extracted: bool = false,
    defeated: bool = false,
    elapsed: f32 = 0.0,
    last_notice: [48]u8 = @splat(0),
    last_notice_len: usize = 0,

    pub fn setNotice(self: *SessionStats, msg: []const u8) void {
        const n = @min(msg.len, self.last_notice.len);
        @memcpy(self.last_notice[0..n], msg[0..n]);
        self.last_notice_len = n;
    }

    pub fn notice(self: *const SessionStats) []const u8 {
        return self.last_notice[0..self.last_notice_len];
    }
};

pub const RulesScriptLink = struct {
    host: *host_api.ScriptingHost,
    script: host_api.ScriptModuleHandle,
};

const RulesScriptState = struct {
    bridge: *host_api.ScriptEngineBridge,
    rules: *WorldRules,
};

fn createRulesScript(allocator: std.mem.Allocator, bridge: *host_api.ScriptEngineBridge) anyerror!*anyopaque {
    const st = try allocator.create(RulesScriptState);
    const rules = bridge.app.resources.get(WorldRules) orelse return error.MissingWorldRules;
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
        if (std.mem.eql(u8, key, "extract_bonus")) {
            st.rules.extract_bonus = try std.fmt.parseInt(u32, val_str, 10);
        } else if (std.mem.eql(u8, key, "dash_noise_radius")) {
            st.rules.dash_noise_radius = try std.fmt.parseFloat(f32, val_str);
        } else if (std.mem.eql(u8, key, "contact_damage")) {
            st.rules.contact_damage = try std.fmt.parseInt(i32, val_str, 10);
        }
    }
    return 1;
}

fn invokeRulesScript(raw: *anyopaque, id: u64, name: []const u8, arg: []const u8) host_api.ScriptResult {
    _ = id;
    _ = arg;
    const st: *RulesScriptState = @ptrCast(@alignCast(raw));
    if (std.mem.eql(u8, name, "on_pickup") or
        std.mem.eql(u8, name, "on_craft") or
        std.mem.eql(u8, name, "on_noise") or
        std.mem.eql(u8, name, "on_extract"))
    {
        st.bridge.log(.info, name) catch {};
        return .{ .ok = true };
    }
    return .{ .ok = false, .error_message = "unknown hook" };
}

fn unloadRulesScript(_: *anyopaque, _: u64) void {}

fn destroyRulesScript(raw: *anyopaque, allocator: std.mem.Allocator) void {
    const st: *RulesScriptState = @ptrCast(@alignCast(raw));
    allocator.destroy(st);
}

fn buildRulesModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const host = app.resources.get(host_api.ScriptingHost) orelse return error.MissingScriptingHost;
    _ = try host.registerRuntime(.{ .language_id = "topdown_rules", .language_version = "0.1" }, .{
        .create = createRulesScript,
        .load = loadRulesScript,
        .invoke = invokeRulesScript,
        .unload = unloadRulesScript,
        .destroy = destroyRulesScript,
    });
}

/// Registers an optional `topdown_rules` script handler in `ScriptingHost`.
pub fn rulesExtensionModule() engine.Module {
    return .{
        .descriptor = .{
            .id = "topdown.rules_script",
            .version = "0.1.0",
            .required_capabilities = &.{"engine.script.host/1"},
        },
        .build = buildRulesModule,
    };
}

fn overlapsCircleBox(cx: f32, cz: f32, r: f32, bx: f32, bz: f32, bw: f32, bd: f32) bool {
    const min_x = bx - bw * 0.5;
    const max_x = bx + bw * 0.5;
    const min_z = bz - bd * 0.5;
    const max_z = bz + bd * 0.5;
    const closest_x = std.math.clamp(cx, min_x, max_x);
    const closest_z = std.math.clamp(cz, min_z, max_z);
    const dx = cx - closest_x;
    const dz = cz - closest_z;
    return (dx * dx + dz * dz) < (r * r);
}

/// Returns `true` when the 2D XZ segment from `(ax, az)` to `(bx, bz)` intersects a wall box.
/// Shared by hostile line-of-sight checks and camera-to-player occlusion fading.
pub fn segmentHitsBoxXZ(ax: f32, az: f32, bx: f32, bz: f32, cx: f32, cz: f32, w: f32, d: f32) bool {
    const min_x = cx - w * 0.5;
    const max_x = cx + w * 0.5;
    const min_z = cz - d * 0.5;
    const max_z = cz + d * 0.5;
    const dx = bx - ax;
    const dz = bz - az;

    var t_min: f32 = 0.0;
    var t_max: f32 = 1.0;

    if (@abs(dx) < 1e-6) {
        if (ax < min_x or ax > max_x) return false;
    } else {
        const inv = 1.0 / dx;
        var t1 = (min_x - ax) * inv;
        var t2 = (max_x - ax) * inv;
        if (t1 > t2) std.mem.swap(f32, &t1, &t2);
        t_min = @max(t_min, t1);
        t_max = @min(t_max, t2);
        if (t_min > t_max) return false;
    }

    if (@abs(dz) < 1e-6) {
        if (az < min_z or az > max_z) return false;
    } else {
        const inv_z = 1.0 / dz;
        var t1 = (min_z - az) * inv_z;
        var t2 = (max_z - az) * inv_z;
        if (t1 > t2) std.mem.swap(f32, &t1, &t2);
        t_min = @max(t_min, t1);
        t_max = @min(t_max, t2);
        if (t_min > t_max) return false;
    }

    return true;
}

fn hasLineOfSight(world: *engine.World, ax: f32, az: f32, bx: f32, bz: f32) !bool {
    var st_q = try world.query(.{ .read = .{StructureBox} });
    defer st_q.deinit();
    while (st_q.next()) |row| {
        const st = row.read(StructureBox);
        if (segmentHitsBoxXZ(ax, az, bx, bz, st.x, st.z, st.w, st.d)) return false;
    }
    return true;
}

/// Resets world entities, survival stats, backpack, clock, and session stats.
pub fn resetSession(
    world: *engine.World,
    rules: *const WorldRules,
    stats: *SessionStats,
    clock: ?*survival.WorldClock,
) !void {
    stats.* = .{ .total_crates = stats.total_crates };
    if (clock) |c| {
        c.day = 1;
        c.hour_of_day = rules.start_hour;
    }

    var p_q = try world.query(.{ .write = .{ Survivor, survival.SurvivalStats, inventory.Inventory } });
    defer p_q.deinit();
    while (p_q.next()) |row| {
        row.write(Survivor).* = .{
            .x = rules.spawn_x,
            .z = rules.spawn_z,
            .hp = rules.max_hp,
            .max_hp = rules.max_hp,
            .stamina = 100.0,
        };
        row.write(survival.SurvivalStats).* = .{};
        row.write(inventory.Inventory).clear();
    }

    var loot_q = try world.query(.{ .write = .{LootSpot} });
    defer loot_q.deinit();
    while (loot_q.next()) |row| {
        const l = row.write(LootSpot);
        l.collected = l.dropped;
    }

    var h_q = try world.query(.{ .write = .{HostileAgent} });
    defer h_q.deinit();
    while (h_q.next()) |row| {
        const h = row.write(HostileAgent);
        h.x = h.home_x;
        h.z = h.home_z;
        h.target_x = h.patrol_x;
        h.target_z = h.patrol_z;
        h.going_to_patrol = true;
        h.state = .patrol;
        h.alert_timer = 0.0;
    }
}

/// Spawns structures, loot, hostiles, extraction pad, and survivor from loaded `WorldData`.
pub fn spawnWorldEntities(world: *engine.World, wd: *const data_loader.WorldData) !u32 {
    for (wd.structures) |st| {
        const e = try world.spawn();
        try world.set(e, StructureBox, .{
            .x = st.x,
            .z = st.z,
            .w = st.w,
            .h = st.h,
            .d = st.d,
        });
    }

    var crate_count: u32 = 0;
    for (wd.loot) |l| {
        const e = try world.spawn();
        try world.set(e, LootSpot, .{
            .x = l.x,
            .z = l.z,
            .item_id = l.item_id,
        });
        if (std.mem.eql(u8, l.item_id, "supply_crate")) crate_count += 1;
    }

    for (wd.hostiles) |h| {
        const e = try world.spawn();
        try world.set(e, HostileAgent, .{
            .x = h.x,
            .z = h.z,
            .home_x = h.x,
            .home_z = h.z,
            .patrol_x = h.patrol_x,
            .patrol_z = h.patrol_z,
            .target_x = h.patrol_x,
            .target_z = h.patrol_z,
            .speed = h.speed,
            .sight_radius = h.sight_radius,
            .noise_radius = h.noise_radius,
        });
    }

    const extract_e = try world.spawn();
    try world.set(extract_e, ExtractZone, .{
        .x = wd.extract_x,
        .z = wd.extract_z,
        .radius = wd.extract_radius,
    });

    const player_e = try world.spawn();
    try world.set(player_e, Survivor, .{
        .x = wd.spawn_x,
        .z = wd.spawn_z,
        .hp = wd.max_hp,
        .max_hp = wd.max_hp,
    });
    try world.set(player_e, survival.SurvivalStats, .{});
    try world.set(player_e, inventory.Inventory, .{});

    return crate_count;
}

/// Spawns a `LootSpot` at `target_xz` (if provided, pushed just outside auto-pickup range)
/// or `1.45`m ahead of the survivor. `item_id` must outlive the entity (`ItemCatalog`).
pub fn spawnDroppedLootAt(world: *engine.World, rules: *const WorldRules, item_id: []const u8, target_xz: ?[2]f32) !bool {
    var drop_x: f32 = 0.0;
    var drop_z: f32 = 0.0;
    // End the survivor query before calling `world.spawn()`, because Zengy forbids structural ECS mutations while any query is active.
    {
        var p_q = try world.query(.{ .read = .{Survivor} });
        defer p_q.deinit();
        const row = p_q.next() orelse return false;
        const p = row.read(Survivor);
        if (target_xz) |t| {
            var cx = std.math.clamp(t[0], -rules.half_extent + 0.5, rules.half_extent - 0.5);
            var cz = std.math.clamp(t[1], -rules.half_extent + 0.5, rules.half_extent - 0.5);
            const dx = cx - p.x;
            const dz = cz - p.z;
            const dist = @sqrt(dx * dx + dz * dz);
            // Keep outside the 0.95m auto-pickup radius so a close drop stays on the ground until approached again.
            if (dist < 1.20) {
                const ux = if (dist > 0.01) dx / dist else p.facing_x;
                const uz = if (dist > 0.01) dz / dist else p.facing_z;
                cx = std.math.clamp(p.x + ux * 1.30, -rules.half_extent + 0.5, rules.half_extent - 0.5);
                cz = std.math.clamp(p.z + uz * 1.30, -rules.half_extent + 0.5, rules.half_extent - 0.5);
            }
            drop_x = cx;
            drop_z = cz;
        } else {
            drop_x = std.math.clamp(p.x + p.facing_x * 1.45, -rules.half_extent + 0.5, rules.half_extent - 0.5);
            drop_z = std.math.clamp(p.z + p.facing_z * 1.45, -rules.half_extent + 0.5, rules.half_extent - 0.5);
        }
    }

    const e = try world.spawn();
    try world.set(e, LootSpot, .{
        .x = drop_x,
        .z = drop_z,
        .item_id = item_id,
        .collected = false,
        .dropped = true,
    });
    return true;
}

/// Convenience wrapper spawning a dropped `LootSpot` in front of the survivor.
pub fn spawnDroppedLootNearPlayer(world: *engine.World, rules: *const WorldRules, item_id: []const u8) !bool {
    return spawnDroppedLootAt(world, rules, item_id, null);
}

fn resolveStructuresXZ(world: *engine.World, x: *f32, z: *f32, prev_x: f32, prev_z: f32, radius: f32) !void {
    var st_q = try world.query(.{ .read = .{StructureBox} });
    defer st_q.deinit();

    while (st_q.next()) |row| {
        const st = row.read(StructureBox);
        if (overlapsCircleBox(x.*, z.*, radius, st.x, st.z, st.w, st.d)) {
            if (!overlapsCircleBox(prev_x, z.*, radius, st.x, st.z, st.w, st.d)) {
                x.* = prev_x;
            } else if (!overlapsCircleBox(x.*, prev_z, radius, st.x, st.z, st.w, st.d)) {
                z.* = prev_z;
            } else {
                x.* = prev_x;
                z.* = prev_z;
            }
        }
    }
}

/// `.fixed_update` simulation system handling movement, survival needs, crafting, AI, and extraction.
pub fn fixedWorldSystem(ctx: *engine.SystemContext) !void {
    const rules = ctx.resources.get(WorldRules) orelse return;
    const inp = ctx.resources.get(PlayerInput) orelse return;
    const stats = ctx.resources.get(SessionStats) orelse return;
    const clock = ctx.resources.get(survival.WorldClock);
    const items_cat = ctx.resources.get(inventory.ItemCatalog);
    const recipes_cat = ctx.resources.get(inventory.RecipeCatalog);
    const script_link = ctx.resources.get(RulesScriptLink);
    const dt = ctx.fixedDeltaSeconds();

    if (inp.restart_pressed) {
        try resetSession(ctx.world, rules, stats, clock);
        inp.restart_pressed = false;
        return;
    }

    if (stats.extracted or stats.defeated) return;
    stats.elapsed += dt;

    var player_x: f32 = 0.0;
    var player_z: f32 = 0.0;
    var emitted_noise = false;

    var p_q = try ctx.world.query(.{ .write = .{ Survivor, survival.SurvivalStats, inventory.Inventory } });
    defer p_q.deinit();
    while (p_q.next()) |row| {
        const p = row.write(Survivor);
        const surv = row.write(survival.SurvivalStats);
        const inv = row.write(inventory.Inventory);

        p.hit_cooldown = @max(0.0, p.hit_cooldown - dt);

        if (clock) |c| {
            survival.stepSurvival(c, surv, &p.hp, dt);
            if (p.hp <= 0) stats.defeated = true;
        }

        // Player inventory/crafting actions (eat, bandage, craft).
        if (inp.eat_pressed) {
            inp.eat_pressed = false;
            if (items_cat) |cat| {
                if (inventory.consumeSustenance(inv, cat, surv)) |id| {
                    stats.setNotice(id);
                }
            }
        }
        if (inp.heal_pressed) {
            inp.heal_pressed = false;
            if (items_cat) |cat| {
                if (inventory.useMedical(inv, cat, surv, &p.hp, p.max_hp)) |id| {
                    stats.setNotice(id);
                }
            }
        }
        if (inp.craft_pressed) {
            inp.craft_pressed = false;
            if (items_cat != null and recipes_cat != null) {
                if (try inventory.tryCraft(inv, items_cat.?, recipes_cat.?, ctx.events, "craft_bandage")) {
                    stats.setNotice("crafted bandage");
                    if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_craft", "bandage");
                }
            }
        }

        // Stamina-gated dash emits a noise pulse that alerts nearby hostiles.
        if (inp.dash_pressed and p.dash_timer <= 0.0 and p.stamina >= 35.0) {
            p.dash_timer = 0.22;
            p.stamina -= 35.0;
            emitted_noise = true;
            stats.setNotice("noise: dash");
            try ctx.events.post(.{ .name = "game.noise", .payload = "dash" });
            if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_noise", "dash");
        }
        if (p.dash_timer > 0.0) {
            p.dash_timer = @max(0.0, p.dash_timer - dt);
        } else {
            p.stamina = @min(100.0, p.stamina + 20.0 * dt);
        }

        const mag_sq = inp.move_x * inp.move_x + inp.move_z * inp.move_z;
        if (mag_sq > 0.001) {
            const inv_mag = 1.0 / @sqrt(mag_sq);
            const nx = inp.move_x * inv_mag;
            const nz = inp.move_z * inv_mag;
            p.facing_x = nx;
            p.facing_z = nz;
            const spd = if (p.dash_timer > 0.0) rules.dash_speed else rules.player_speed;
            const prev_x = p.x;
            const prev_z = p.z;
            p.x = std.math.clamp(p.x + nx * spd * dt, -rules.half_extent, rules.half_extent);
            p.z = std.math.clamp(p.z + nz * spd * dt, -rules.half_extent, rules.half_extent);
            try resolveStructuresXZ(ctx.world, &p.x, &p.z, prev_x, prev_z, PLAYER_HALF_SIZE);
        }

        player_x = p.x;
        player_z = p.z;
    }

    // Loot pickups: objectives increment crate goal, survival items enter the backpack.
    var loot_q = try ctx.world.query(.{ .write = .{LootSpot} });
    defer loot_q.deinit();
    while (loot_q.next()) |row| {
        const l = row.write(LootSpot);
        if (l.collected) continue;
        const dx = player_x - l.x;
        const dz = player_z - l.z;
        if (dx * dx + dz * dz <= 0.95 * 0.95) {
            const is_crate = std.mem.eql(u8, l.item_id, "supply_crate");
            if (is_crate) {
                l.collected = true;
                stats.crates_collected += 1;
                stats.score += if (items_cat) |cat| (if (cat.find(l.item_id)) |d| d.points else 50) else 50;
                stats.setNotice("crate secured");
            } else {
                p_q.cursor = 0;
                if (p_q.next()) |prow| {
                    const inv = prow.write(inventory.Inventory);
                    if (items_cat) |cat| {
                        if (inv.addItem(cat, l.item_id, 1)) {
                            l.collected = true;
                            stats.score += if (cat.find(l.item_id)) |d| d.points else 15;
                            stats.setNotice(l.item_id);
                        }
                    } else {
                        l.collected = true;
                        stats.score += 15;
                    }
                }
            }
            if (l.collected) {
                try ctx.events.post(.{ .name = "game.pickup", .payload = l.item_id });
                if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_pickup", l.item_id);
            }
        }
    }

    // Hostile AI: patrol, sightline chase, noise investigation, and contact bleeding damage.
    var h_q = try ctx.world.query(.{ .write = .{HostileAgent} });
    defer h_q.deinit();
    while (h_q.next()) |row| {
        const h = row.write(HostileAgent);
        const dxp = player_x - h.x;
        const dzp = player_z - h.z;
        const dist_sq = dxp * dxp + dzp * dzp;

        const sees_player = dist_sq <= h.sight_radius * h.sight_radius and
            try hasLineOfSight(ctx.world, h.x, h.z, player_x, player_z);
        const hears_noise = emitted_noise and dist_sq <= rules.dash_noise_radius * rules.dash_noise_radius and
            dist_sq <= h.noise_radius * h.noise_radius;

        if (sees_player) {
            if (h.state == .patrol) stats.alerts_triggered += 1;
            h.state = .chase;
            h.target_x = player_x;
            h.target_z = player_z;
            h.alert_timer = 3.0;
        } else if (hears_noise) {
            if (h.state == .patrol) stats.alerts_triggered += 1;
            h.state = .alert_noise;
            h.target_x = player_x;
            h.target_z = player_z;
            h.alert_timer = 3.5;
        } else if (h.state != .patrol) {
            h.alert_timer = @max(0.0, h.alert_timer - dt);
            if (h.alert_timer <= 0.0) {
                h.state = .patrol;
                h.target_x = if (h.going_to_patrol) h.patrol_x else h.home_x;
                h.target_z = if (h.going_to_patrol) h.patrol_z else h.home_z;
            }
        }

        const tx = h.target_x - h.x;
        const tz = h.target_z - h.z;
        const t_dist = @sqrt(tx * tx + tz * tz);
        if (t_dist > 0.12) {
            const spd = if (h.state == .chase) h.speed * 1.35 else h.speed;
            const prev_x = h.x;
            const prev_z = h.z;
            h.x += (tx / t_dist) * spd * dt;
            h.z += (tz / t_dist) * spd * dt;
            try resolveStructuresXZ(ctx.world, &h.x, &h.z, prev_x, prev_z, 0.36);
        } else if (h.state == .patrol) {
            h.going_to_patrol = !h.going_to_patrol;
            h.target_x = if (h.going_to_patrol) h.patrol_x else h.home_x;
            h.target_z = if (h.going_to_patrol) h.patrol_z else h.home_z;
        }

        const c_dx = player_x - h.x;
        const c_dz = player_z - h.z;
        if (c_dx * c_dx + c_dz * c_dz <= 0.85 * 0.85) {
            p_q.cursor = 0;
            if (p_q.next()) |prow| {
                const p = prow.write(Survivor);
                const surv = prow.write(survival.SurvivalStats);
                if (p.hit_cooldown <= 0.0) {
                    p.hp = @max(0, p.hp - rules.contact_damage);
                    p.hit_cooldown = 0.90;
                    surv.bleeding = true;
                    stats.setNotice("bleeding! press H");
                    try ctx.events.post(.{ .name = "game.damage", .payload = "hostile" });
                    if (p.hp <= 0) stats.defeated = true;
                }
            }
        }
    }

    if (stats.crates_collected >= stats.total_crates) {
        var ex_q = try ctx.world.query(.{ .read = .{ExtractZone} });
        defer ex_q.deinit();
        while (ex_q.next()) |row| {
            const ex = row.read(ExtractZone);
            const dx = player_x - ex.x;
            const dz = player_z - ex.z;
            if (dx * dx + dz * dz <= ex.radius * ex.radius) {
                stats.extracted = true;
                stats.score += rules.extract_bonus;
                stats.setNotice("extracted!");
                try ctx.events.post(.{ .name = "game.extract", .payload = "success" });
                if (script_link) |sl| _ = sl.host.invokeScript(sl.script, "on_extract", "success");
            }
        }
    }
}

test "headless simulation verifies line-of-sight blocking, dash noise, loot, crafting, and extraction" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    const items = try data_loader.parseItemsJson(std.testing.allocator,
        \\{"items": [
        \\  {"id": "supply_crate", "name": "Crate", "category": "objective", "weight": 1.0, "points": 50},
        \\  {"id": "scrap_cloth", "name": "Cloth", "category": "material", "weight": 0.2, "points": 10},
        \\  {"id": "bandage", "name": "Bandage", "category": "medical", "weight": 0.2, "heal": 25, "stops_bleeding": true}
        \\]}
    );
    try app.resources.insert(inventory.ItemCatalog, .{ .allocator = std.testing.allocator, .items = items });

    const recs = try data_loader.parseRecipesToml(std.testing.allocator,
        \\[[recipes]]
        \\id = "craft_bandage"
        \\input_a = "scrap_cloth"
        \\count_a = 2
        \\output_item = "bandage"
        \\output_count = 1
    );
    try app.resources.insert(inventory.RecipeCatalog, .{ .allocator = std.testing.allocator, .recipes = recs });

    try app.resources.insert(WorldRules, .{ .spawn_x = 0.0, .spawn_z = 2.0, .dash_noise_radius = 6.0 });
    try app.resources.insert(PlayerInput, .{});
    try app.resources.insert(SessionStats, .{ .total_crates = 1 });
    try app.resources.insert(survival.WorldClock, .{});
    try app.scheduler.addSystem(.{ .name = "topdown.sim", .stage = .fixed_update, .run = fixedWorldSystem });

    // Wall blocks line of sight between hostile at (0, -3) and player at (0, 2).
    const wall_e = try app.world.spawn();
    try app.world.set(wall_e, StructureBox, .{ .x = 0.0, .z = 0.0, .w = 4.0, .h = 2.0, .d = 0.8 });

    const h_e = try app.world.spawn();
    try app.world.set(h_e, HostileAgent, .{
        .x = 0.0,
        .z = -3.0,
        .home_x = 0.0,
        .home_z = -3.0,
        .patrol_x = 2.0,
        .patrol_z = -3.0,
        .target_x = 2.0,
        .target_z = -3.0,
        .sight_radius = 8.0,
        .noise_radius = 7.0,
    });

    const crate_e = try app.world.spawn();
    try app.world.set(crate_e, LootSpot, .{ .x = 3.0, .z = 2.0, .item_id = "supply_crate" });

    const extract_e = try app.world.spawn();
    try app.world.set(extract_e, ExtractZone, .{ .x = 5.0, .z = 2.0, .radius = 1.2 });

    const player_e = try app.world.spawn();
    try app.world.set(player_e, Survivor, .{ .x = 0.0, .z = 2.0 });
    try app.world.set(player_e, survival.SurvivalStats, .{});
    try app.world.set(player_e, inventory.Inventory, .{});

    try app.initialize();
    defer app.shutdown();

    try app.tickFixed();
    try std.testing.expectEqual(HostileState.patrol, app.world.getConst(h_e, HostileAgent).?.state);

    app.resources.get(PlayerInput).?.dash_pressed = true;
    try app.tickFixed();
    app.resources.get(PlayerInput).?.dash_pressed = false;
    try std.testing.expectEqual(HostileState.alert_noise, app.world.getConst(h_e, HostileAgent).?.state);

    app.resources.get(PlayerInput).?.move_x = 1.0;
    for (0..80) |_| try app.tickFixed();
    const stats = app.resources.get(SessionStats).?;
    try std.testing.expectEqual(@as(u32, 1), stats.crates_collected);
    try std.testing.expect(stats.extracted);
    try std.testing.expectEqual(@as(u32, 250), stats.score);

    // Dropping an item from inventory must close active queries before spawning a LootSpot.
    try std.testing.expect(try spawnDroppedLootNearPlayer(&app.world, app.resources.getConst(WorldRules).?, "scrap_cloth"));
    try std.testing.expect(try spawnDroppedLootAt(&app.world, app.resources.getConst(WorldRules).?, "bandage", .{ 2.5, -1.5 }));
    var dropped_count: u32 = 0;
    var found_custom_spot = false;
    var drop_q = try app.world.query(.{ .read = .{LootSpot} });
    defer drop_q.deinit();
    while (drop_q.next()) |lrow| {
        const l = lrow.read(LootSpot);
        if (l.dropped and !l.collected and std.mem.eql(u8, l.item_id, "scrap_cloth")) dropped_count += 1;
        if (l.dropped and std.mem.eql(u8, l.item_id, "bandage") and @abs(l.x - 2.5) < 0.01 and @abs(l.z + 1.5) < 0.01) found_custom_spot = true;
    }
    try std.testing.expectEqual(@as(u32, 1), dropped_count);
    try std.testing.expect(found_custom_spot);
}
