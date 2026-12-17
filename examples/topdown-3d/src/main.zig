//! Entrypoint for the 3D Top-Down Survival Game Example (`examples/topdown-3d`).
//!
//! Organization overview:
//! - `data/items.json`: JSON item catalog (food, water, materials, medical, crates).
//! - `data/recipes.toml`: TOML crafting recipes.
//! - `data/worlds/*.toml`: TOML map layouts (walls, loot spots, hostiles, extraction zone).
//! - `src/sim/*`: pure headless simulation modules (`data_loader`, `survival`, `inventory`, `world`).
//! - `src/ui/hud_ui.zig`: Plume survival HUD, action bar, and drag-and-drop backpack UI.
//! - `src/main.zig` (this file): desktop client shell wiring `zengy.bootstrap`, 3D camera,
//!   sightline wall fading, day/night sky tint, input polling, and 2D/3D composition.

const std = @import("std");
const zengy = @import("zengy");
const engine = @import("engine");
const window = @import("window");
const window_sdl3 = @import("window_sdl3");
const graphics = @import("graphics");
const draw_2d = @import("draw_2d");
const ui_core = @import("ui_core");
const ui_widgets = @import("ui_widgets");
const ui_plume = @import("ui_plume");
const gpu_3d = @import("gpu_3d");
const camera = @import("camera");
const render_3d = @import("render_3d");
const host_api = @import("scripting_host");
const data_loader = @import("sim/data_loader.zig");
const survival = @import("sim/survival.zig");
const inventory = @import("sim/inventory.zig");
const sim = @import("sim/world.zig");
const hud_ui = @import("ui/hud_ui.zig");

const CliArgs = struct {
    world_path: []const u8 = "data/worlds/outpost.toml",
    items_path: []const u8 = "data/items.json",
    recipes_path: []const u8 = "data/recipes.toml",
    plugin_path: ?[]const u8 = null,
    headless: bool = false,
    smoke: bool = false,
    ticks: u64 = 120,
};

const ClientVisualState = struct {
    app: *engine.App,
    gfx: *graphics.GraphicsDeviceService,
    input: *window.InputService,
    win: *window.WindowService,
    tree: *ui_core.UiTree,
    hud: hud_ui.HudUi,
    cmds: std.ArrayList(graphics.DrawCommand) = .empty,
    rt: graphics.RenderTargetHandle,
    cube_mesh: gpu_3d.MeshHandle,
    cam_entity: engine.EntityHandle,
    cam_x: f32 = 0.0,
    cam_z: f32 = 0.0,
    ortho_mode: bool = true,
    prev_v: bool = false,
    prev_e: bool = false,
    prev_h: bool = false,
    prev_c: bool = false,
    prev_i: bool = false,
    half_extent: f32,
    world_title: []const u8,
    smoke: bool,

    /// ResourceRegistry automatically invokes `deinit` when the app tears down.
    pub fn deinit(self: *ClientVisualState) void {
        self.cmds.deinit(self.app.allocator);
    }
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
            if (it.next()) |val| out.ticks = std.fmt.parseInt(u64, val, 10) catch 120;
        } else if (std.mem.eql(u8, arg, "--plugin")) {
            if (it.next()) |val| out.plugin_path = val;
        } else if (!std.mem.startsWith(u8, arg, "-")) {
            out.world_path = arg;
        }
    }
    return out;
}

fn axisFromKeys(input: *window.InputService, pos_a: u8, pos_b: u8, neg_a: u8, neg_b: u8) f32 {
    const pos: f32 = if (input.isKeyDown(pos_a) or input.isKeyDown(pos_b)) 1.0 else 0.0;
    const neg: f32 = if (input.isKeyDown(neg_a) or input.isKeyDown(neg_b)) 1.0 else 0.0;
    return pos - neg;
}

fn makeModelMatrix(tx: f32, ty: f32, tz: f32, sx: f32, sy: f32, sz: f32, rot_y: f32) render_3d.math3d.Mat4 {
    const tr = render_3d.Transform3D{
        .position = .{ tx, ty, tz },
        .rotation_euler = .{ 0.0, rot_y, 0.0 },
        .scale = .{ sx, sy, sz },
    };
    return tr.toModelMatrix();
}

fn toggleCameraProjection(world: *engine.World, st: *ClientVisualState) void {
    st.ortho_mode = !st.ortho_mode;
    if (world.get(st.cam_entity, camera.Projection)) |proj| {
        proj.* = if (st.ortho_mode)
            .{ .orthographic = .{ .scaling_mode = .{ .fixed_vertical = 15.0 } } }
        else
            .{ .perspective = .{ .fov_rad = std.math.pi / 3.4 } };
    }
}

/// Reads keyboard/mouse state into `sim.PlayerInput` + `HudUi` and updates follow camera + wall occlusion.
fn updateClientSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(ClientVisualState) orelse return;
    const stats = ctx.resources.get(sim.SessionStats) orelse return;
    const rules = ctx.resources.getConst(sim.WorldRules) orelse &sim.WorldRules{};
    const clock = ctx.resources.getConst(survival.WorldClock) orelse &survival.WorldClock{};
    const items_cat = ctx.resources.getConst(inventory.ItemCatalog);

    // V (scancode 25) toggles between Isometric Orthographic and Perspective cameras.
    const v_down = st.input.isKeyDown(25);
    if (v_down and !st.prev_v) toggleCameraProjection(ctx.world, st);
    st.prev_v = v_down;

    // I (scancode 12) toggles the Backpack Inventory drawer.
    const i_down = st.input.isKeyDown(12);
    if (i_down and !st.prev_i) st.hud.setBagOpen(!st.hud.bag_open);
    st.prev_i = i_down;

    // Edge-triggered inventory/crafting shortcuts: E (8), H (11), C (6).
    const e_down = st.input.isKeyDown(8);
    const h_down = st.input.isKeyDown(11);
    const c_down = st.input.isKeyDown(6);

    var ui_actions = hud_ui.FrameActions{};
    const px = window_sdl3.pixelSize(st.app);
    const dpi: f32 = if (px) |p| (if (p.dpi_scale > 0.0) p.dpi_scale else 1.0) else 1.0;
    const log_w: f32 = if (px) |p| @as(f32, @floatFromInt(p.width)) / dpi else 1280.0;
    const log_h: f32 = if (px) |p| @as(f32, @floatFromInt(p.height)) / dpi else 720.0;
    const cam_comp = ctx.world.getConst(st.cam_entity, camera.Camera);

    // Close `p_mut_q` before calling `spawnDroppedLootAt` (structural `world.spawn()`).
    {
        var p_mut_q = try ctx.world.query(.{ .write = .{ sim.Survivor, survival.SurvivalStats, inventory.Inventory } });
        defer p_mut_q.deinit();
        if (p_mut_q.next()) |prow| {
            const p = prow.write(sim.Survivor);
            const sstats = prow.write(survival.SurvivalStats);
            const inv = prow.write(inventory.Inventory);

            var player_screen: ?[2]f32 = null;
            if (cam_comp) |cc| {
                if (cc.worldToViewport(.{ p.x, 0.65, p.z })) |vp_pt| {
                    player_screen = .{ vp_pt[0] / dpi, vp_pt[1] / dpi };
                }
            }

            ui_actions = try st.hud.update(
                st.input,
                st.win,
                log_w,
                log_h,
                ctx.dt * 1000.0,
                inv,
                items_cat,
                sstats,
                &p.hp,
                p.max_hp,
                p.stamina,
                clock,
                st.ortho_mode,
                stats.crates_collected,
                stats.total_crates,
                stats.score,
                stats.extracted,
                stats.defeated,
                stats.notice(),
                player_screen,
            );
        }
    }

    if (ui_actions.notice) |msg| stats.setNotice(msg);
    if (ui_actions.toggle_cam_pressed) toggleCameraProjection(ctx.world, st);
    if (ui_actions.dropped_item_id) |drop_id| {
        // Raycast logical cursor onto the `y = 0` ground plane so dropping anywhere on screen lands there.
        var hit_xz: ?[2]f32 = null;
        if (cam_comp) |cc| {
            if (cc.viewportToWorld(.{ ui_actions.drop_screen_x * dpi, ui_actions.drop_screen_y * dpi })) |ray| {
                if (@abs(ray.direction[1]) > 1e-4) {
                    const t = -ray.origin[1] / ray.direction[1];
                    if (t > 0.0) {
                        hit_xz = .{ ray.origin[0] + ray.direction[0] * t, ray.origin[2] + ray.direction[2] * t };
                    }
                }
            }
        }
        _ = try sim.spawnDroppedLootAt(ctx.world, rules, drop_id, hit_xz);
    }

    // Escape closes the game unless it just cancelled an active drag-and-drop operation.
    if (!ui_actions.consumed_escape and st.input.wasKeyPressed(41)) {
        st.app.quit();
        return;
    }

    if (ctx.resources.get(sim.PlayerInput)) |inp| {
        // SDL scancodes: A=4, D=7, R=21, S=22, W=26, Space=44, Right=79, Left=80, Down=81, Up=82
        inp.move_x = axisFromKeys(st.input, 7, 79, 4, 80);
        inp.move_z = axisFromKeys(st.input, 22, 81, 26, 82);
        inp.dash_pressed = st.input.isKeyDown(44);
        inp.restart_pressed = st.input.isKeyDown(21) or ui_actions.reset_pressed;
        if ((e_down and !st.prev_e) or ui_actions.eat_pressed) inp.eat_pressed = true;
        if ((h_down and !st.prev_h) or ui_actions.heal_pressed) inp.heal_pressed = true;
        if ((c_down and !st.prev_c) or ui_actions.craft_pressed) inp.craft_pressed = true;
    }
    st.prev_e = e_down;
    st.prev_h = h_down;
    st.prev_c = c_down;

    // Smoothly track survivor position and lower/fade any walls between camera and survivor.
    var p_q = try ctx.world.query(.{ .read = .{sim.Survivor} });
    defer p_q.deinit();
    if (p_q.next()) |prow| {
        const p = prow.read(sim.Survivor);
        const lerp_t = @min(1.0, ctx.dt * 7.5);
        st.cam_x += (p.x - st.cam_x) * lerp_t;
        st.cam_z += (p.z - st.cam_z) * lerp_t;

        const eye = [3]f32{ st.cam_x + 8.5, 11.5, st.cam_z + 9.5 };
        const look_target = [3]f32{ st.cam_x, 0.4, st.cam_z };
        if (ctx.world.get(st.cam_entity, camera.CameraPose)) |pose| {
            pose.* = camera.CameraPose.lookAt(eye, look_target, .{ 0.0, 1.0, 0.0 });
        }

        var st_q = try ctx.world.query(.{ .write = .{sim.StructureBox} });
        defer st_q.deinit();
        while (st_q.next()) |srow| {
            const wall = srow.write(sim.StructureBox);
            wall.occluding = sim.segmentHitsBoxXZ(eye[0], eye[2], p.x, p.z, wall.x, wall.z, wall.w, wall.d);
        }
    }

    _ = ctx.events.drain();
}

/// Renders the 3D scene using `gpu_3d.queueMeshDraw` and overlays survival/backpack HUD text.
fn renderClientSystem(ctx: *engine.SystemContext) !void {
    const st = ctx.resources.get(ClientVisualState) orelse return;
    const stats = ctx.resources.get(sim.SessionStats) orelse return;
    const clock = ctx.resources.getConst(survival.WorldClock) orelse &survival.WorldClock{};
    const items_cat = ctx.resources.getConst(inventory.ItemCatalog);

    const px = window_sdl3.pixelSize(st.app);
    const px_w: u32 = if (px) |p| p.width else 1280;
    const px_h: u32 = if (px) |p| p.height else 720;
    if (ctx.resources.get(camera.CameraService)) |cam_svc| {
        cam_svc.setPrimaryTargetSize(px_w, px_h);
    }

    const cam_comp = ctx.world.getConst(st.cam_entity, camera.Camera) orelse return;
    const vp = render_3d.math3d.Mat4{ .m = cam_comp.computed.clip_from_world };

    var p_q = try ctx.world.query(.{ .read = .{sim.Survivor} });
    defer p_q.deinit();

    const sky = clock.skyColor();
    st.cmds.clearRetainingCapacity();
    try st.cmds.append(st.app.allocator, .{ .clear = .{ .r = sky[0], .g = sky[1], .b = sky[2], .a = 1.0 } });
    try st.tree.paint(st.app.allocator, &st.cmds);
    try st.hud.appendDragOverlay(st.app.allocator, &st.cmds);

    try st.gfx.beginFrame(st.rt);
    try st.gfx.submitDrawCommands(st.rt, st.cmds.items);

    // Ground slab.
    const floor_scale = st.half_extent * 2.15;
    const floor_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(0.0, -0.18, 0.0, floor_scale, 0.25, floor_scale, 0.0));
    try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, floor_mvp.m, .{ 0.14, 0.18, 0.24, 1.0 }, null);

    // Extraction zone pad.
    var ex_q = try ctx.world.query(.{ .read = .{sim.ExtractZone} });
    defer ex_q.deinit();
    while (ex_q.next()) |row| {
        const ex = row.read(sim.ExtractZone);
        const ready = stats.crates_collected >= stats.total_crates;
        const pad_col: [4]f32 = if (ready) .{ 0.20, 0.86, 0.48, 1.0 } else .{ 0.28, 0.45, 0.36, 1.0 };
        const pad_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(ex.x, 0.03, ex.z, ex.radius * 1.8, 0.08, ex.radius * 1.8, 0.0));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, pad_mvp.m, pad_col, null);
    }

    // Walls (visually lowered & dimmed when occluding the camera-to-player sightline).
    var st_q = try ctx.world.query(.{ .read = .{sim.StructureBox} });
    defer st_q.deinit();
    while (st_q.next()) |row| {
        const w = row.read(sim.StructureBox);
        const vis_h = if (w.occluding) 0.42 else w.h;
        const wall_col: [4]f32 = if (w.occluding) .{ 0.32, 0.38, 0.48, 0.35 } else .{ 0.42, 0.49, 0.58, 1.0 };
        const wall_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(w.x, vis_h * 0.5, w.z, w.w, vis_h, w.d, 0.0));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, wall_mvp.m, wall_col, null);
    }

    // Loot pickups colored by item category from `data/items.json`.
    var loot_q = try ctx.world.query(.{ .read = .{sim.LootSpot} });
    defer loot_q.deinit();
    while (loot_q.next()) |row| {
        const l = row.read(sim.LootSpot);
        if (l.collected) continue;
        const bob_y = 0.42 + @sin(stats.elapsed * 3.2 + l.x) * 0.10;
        const cat = if (items_cat) |cat_ptr| (if (cat_ptr.find(l.item_id)) |d| d.category else .material) else .objective;
        const col: [4]f32 = switch (cat) {
            .objective => .{ 0.96, 0.75, 0.24, 1.0 }, // Gold crate
            .food => .{ 0.36, 0.85, 0.42, 1.0 }, // Green food
            .drink => .{ 0.25, 0.72, 0.96, 1.0 }, // Blue water
            .medical => .{ 0.96, 0.38, 0.48, 1.0 }, // Pink/red medical
            .material => .{ 0.82, 0.84, 0.88, 1.0 }, // Light cloth/scrap
        };
        const sup_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(l.x, bob_y, l.z, 0.55, 0.55, 0.55, stats.elapsed * 1.6));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, sup_mvp.m, col, null);
    }

    // Hostile agents colored by alert state.
    var h_q = try ctx.world.query(.{ .read = .{sim.HostileAgent} });
    defer h_q.deinit();
    while (h_q.next()) |row| {
        const h = row.read(sim.HostileAgent);
        const col: [4]f32 = switch (h.state) {
            .patrol => .{ 0.65, 0.48, 0.88, 1.0 },
            .alert_noise => .{ 0.96, 0.58, 0.18, 1.0 },
            .chase => .{ 0.95, 0.22, 0.26, 1.0 },
        };
        const h_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(h.x, 0.62, h.z, 0.72, 1.24, 0.72, 0.0));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, h_mvp.m, col, null);
    }

    // Survivor + facing visor cube.
    p_q.cursor = 0;
    while (p_q.next()) |row| {
        const p = row.read(sim.Survivor);
        const body_col: [4]f32 = if (p.dash_timer > 0.0)
            .{ 0.52, 0.96, 0.98, 1.0 }
        else if (p.hit_cooldown > 0.5)
            .{ 1.0, 0.45, 0.45, 1.0 }
        else
            .{ 0.28, 0.76, 0.96, 1.0 };
        const yaw = std.math.atan2(p.facing_x, p.facing_z);
        const body_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(p.x, 0.60, p.z, 0.72, 1.20, 0.72, yaw));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, body_mvp.m, body_col, null);

        const visor_x = p.x + p.facing_x * 0.34;
        const visor_z = p.z + p.facing_z * 0.34;
        const visor_mvp = render_3d.math3d.Mat4.mul(vp, makeModelMatrix(visor_x, 0.92, visor_z, 0.32, 0.18, 0.24, yaw));
        try gpu_3d.queueMeshDraw(st.app, st.cube_mesh, visor_mvp.m, .{ 0.98, 0.96, 0.85, 1.0 }, null);
    }

    _ = try st.gfx.present(st.rt);
    if (st.smoke) st.app.quit();
}

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const cli = try parseCli(allocator, init.minimal.args);

    // 1. Load external JSON item catalog + TOML recipes + TOML sector layout.
    const items_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, cli.items_path, allocator, .limited(1024 * 1024));
    defer allocator.free(items_bytes);
    const items_slice = try data_loader.parseItemsJson(allocator, items_bytes);

    const recipes_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, cli.recipes_path, allocator, .limited(1024 * 1024));
    defer allocator.free(recipes_bytes);
    const recipes_slice = try data_loader.parseRecipesToml(allocator, recipes_bytes);

    const world_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, cli.world_path, allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(world_bytes);
    var wd = try data_loader.parseWorldToml(allocator, world_bytes);
    defer wd.deinit(allocator);

    // 2. Initialize `engine.App` and register modules (headless or full 3D desktop).
    var app = engine.App.init(allocator, .{ .fixed_dt = 1.0 / 60.0 });
    defer app.deinit();

    if (cli.headless) {
        try app.registerModule(host_api.module());
    } else {
        try zengy.bootstrap.registerModules(&app, .{
            .profile = .desktop,
            .renderer = .{ .ui = true, .helios = false, .editor_tools = false },
        });
        try app.resources.insert(window_sdl3.WindowConfig, .{
            .title = wd.title,
            .width = 1280,
            .height = 720,
            .resizable = true,
        });
    }

    try app.registerModule(survival.module());
    try app.registerModule(sim.rulesExtensionModule());

    // ResourceRegistry automatically calls `.deinit()` on resources that define it when `app.deinit()` runs.
    try app.resources.insert(inventory.ItemCatalog, .{ .allocator = allocator, .items = items_slice });
    try app.resources.insert(inventory.RecipeCatalog, .{ .allocator = allocator, .recipes = recipes_slice });

    try app.resources.insert(survival.WorldClock, .{
        .hour_of_day = wd.start_hour,
        .hours_per_minute = wd.hours_per_minute,
    });
    try app.resources.insert(sim.WorldRules, .{
        .half_extent = wd.half_extent,
        .player_speed = wd.player_speed,
        .dash_speed = wd.dash_speed,
        .max_hp = wd.max_hp,
        .spawn_x = wd.spawn_x,
        .spawn_z = wd.spawn_z,
        .start_hour = wd.start_hour,
    });
    try app.resources.insert(sim.PlayerInput, .{});
    const total_crates = try sim.spawnWorldEntities(&app.world, &wd);
    try app.resources.insert(sim.SessionStats, .{ .total_crates = total_crates });
    try app.scheduler.addSystem(.{ .name = "topdown.sim", .stage = .fixed_update, .run = sim.fixedWorldSystem });

    if (!cli.headless) {
        try app.scheduler.addSystem(.{ .name = "topdown.update_client", .stage = .update, .run = updateClientSystem });
        try app.scheduler.addSystem(.{ .name = "topdown.render_client", .stage = .render_extract, .run = renderClientSystem });
    }

    if (cli.plugin_path) |plug| {
        const plugin_host = try app.ensurePluginHost();
        const handle = try plugin_host.loadSharedLibrary(plug);
        if (plugin_host.startPlugin(handle) != .ok) return error.PluginStartFailed;
    }

    try app.initialize();
    errdefer app.shutdown();

    // Disable automatic empty PBR sky pass so `gpu_3d.queueMeshDraw` renders directly.
    if (!cli.headless) {
        if (app.resources.get(render_3d.Render3DService)) |r3d_svc| {
            r3d_svc.setPbrBackend(null);
        }
    }

    if (wd.entry_script.len > 0) {
        const script_bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, wd.entry_script, allocator, .limited(512 * 1024));
        defer allocator.free(script_bytes);
        const host = app.resources.get(host_api.ScriptingHost).?;
        const rt_idx = host.findRuntimeByLanguage("topdown_rules").?;
        const sc = try host.loadScript(rt_idx, wd.entry_script, script_bytes);
        try app.resources.insert(sim.RulesScriptLink, .{ .host = host, .script = sc });
    }

    if (cli.headless) {
        for (0..cli.ticks) |_| try app.tickFixed();
        const stats = app.resources.get(sim.SessionStats).?.*;
        const clock = app.resources.getConst(survival.WorldClock).?;
        std.debug.print(
            "{{\"mode\":\"headless\",\"world\":\"{s}\",\"day\":{d},\"hour\":{d:.2},\"ticks\":{d},\"crates\":{d},\"score\":{d},\"status\":\"ok\"}}\n",
            .{ wd.title, clock.day, clock.hour_of_day, cli.ticks, stats.crates_collected, stats.score },
        );
        app.shutdown();
        return;
    }

    const w_entry = try app.services.getService("engine.window", 1);
    const win: *window.WindowService = @ptrCast(@alignCast(@constCast(w_entry.api_ptr)));
    const i_entry = try app.services.getService("engine.input", 1);
    const input: *window.InputService = @ptrCast(@alignCast(@constCast(i_entry.api_ptr)));
    const g_entry = try app.services.getService("engine.graphics.device", 1);
    const gfx: *graphics.GraphicsDeviceService = @ptrCast(@alignCast(@constCast(g_entry.api_ptr)));

    // Bind `draw_2d` text measurement callbacks so `UiTree` lays out Plume widgets accurately.
    const tree = ui_core.treeOf(&app).?;
    const mgr = app.resources.get(ui_widgets.WidgetManager).?;
    const th = app.resources.get(ui_plume.UiTheme).?;
    tree.measure_text_fn = draw_2d.measureTextWidth;
    tree.measure_text_with_font_fn = draw_2d.measureTextWidthWithFont;
    tree.measure_text_ctx = draw_2d.rendererOf(&app);

    const hud = try hud_ui.HudUi.init(tree, mgr, th, wd.title);

    var cube = try render_3d.gltf.createCubeMesh(allocator, 0.5);
    defer cube.deinit();
    const gpu_cube = try gpu_3d.createMesh3D(&app, std.mem.sliceAsBytes(cube.vertices), cube.indices);

    const cam_e = try app.world.spawn();
    try app.world.set(cam_e, camera.Camera, .{ .order = 0 });
    try app.world.set(cam_e, camera.Projection, .{ .orthographic = .{ .scaling_mode = .{ .fixed_vertical = 15.0 } } });
    try app.world.set(cam_e, camera.CameraPose, camera.CameraPose.lookAt(
        .{ wd.spawn_x + 8.5, 11.5, wd.spawn_z + 9.5 },
        .{ wd.spawn_x, 0.4, wd.spawn_z },
        .{ 0.0, 1.0, 0.0 },
    ));

    const px = window_sdl3.pixelSize(&app);
    const rt = try gfx.createSurface(1, if (px) |p| p.width else 1280, if (px) |p| p.height else 720);

    try app.resources.insert(ClientVisualState, .{
        .app = &app,
        .gfx = gfx,
        .input = input,
        .win = win,
        .tree = tree,
        .hud = hud,
        .rt = rt,
        .cube_mesh = gpu_cube,
        .cam_entity = cam_e,
        .cam_x = wd.spawn_x,
        .cam_z = wd.spawn_z,
        .half_extent = wd.half_extent,
        .world_title = wd.title,
        .smoke = cli.smoke,
    });

    try window_sdl3.runVisualLoop(&app);
    std.debug.print("[topdown-3d] closed after {d} frames\n", .{app.diagnostics.frame_count});
}
