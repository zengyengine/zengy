//! Example plugin that owns simple animation settings and deterministic item spawning.

const engine = @import("engine");
const std = @import("std");
const ui_core = @import("ui_core");
const ui_markup = @import("ui_markup");

/// UI state retained by the plugin so its action callback remains self-contained.
pub const UiController = struct {
    app: *engine.App,
    tree: *ui_core.UiTree,
    rate_label: usize,
    spawn_label: usize,

    /// Applies this plugin's runtime UI actions.
    pub fn onAction(user_ctx: ?*anyopaque, ev: engine.EventEnvelope) void {
        const controller: *UiController = @ptrCast(@alignCast(user_ctx orelse return));
        const settings = controller.app.resources.get(Settings) orelse return;
        if (std.mem.eql(u8, ev.payload, "animation.rate_down")) {
            AnimationToolsPlugin.adjustAnimationRate(settings, -0.25);
        } else if (std.mem.eql(u8, ev.payload, "animation.rate_up")) {
            AnimationToolsPlugin.adjustAnimationRate(settings, 0.25);
        } else if (std.mem.eql(u8, ev.payload, "items.spawn")) {
            AnimationToolsPlugin.spawnRandomItem(controller.app) catch return;
        } else return;

        var rate_buf: [64]u8 = undefined;
        const rate_text = std.fmt.bufPrint(&rate_buf, "Animation rate: {d:.2}x", .{settings.animation_rate}) catch return;
        controller.tree.setNodeText(controller.rate_label, rate_text) catch {};
        var count_buf: [64]u8 = undefined;
        const count_text = std.fmt.bufPrint(&count_buf, "Plugin spawned items: {d}", .{settings.spawned_items}) catch return;
        controller.tree.setNodeText(controller.spawn_label, count_text) catch {};
    }
};

/// Builds the plugin-authored controls in a host application's shared UI tree.
pub fn buildRuntimeUi(allocator: std.mem.Allocator, app: *engine.App, tree: *ui_core.UiTree) !UiController {
    try ui_markup.parseIntoTree(allocator,
        \\<panel id="plugin_tools_panel">
        \\  <label id="title">Plugin authored runtime tools</label>
        \\  <label id="description">This panel belongs to an application plugin.</label>
        \\  <label id="rate_label">Animation rate: 1.00x</label>
        \\  <button id="slower" action="animation.rate_down">Slower</button>
        \\  <button id="faster" action="animation.rate_up">Faster</button>
        \\  <button id="spawn" action="items.spawn">Spawn random item</button>
        \\  <label id="spawn_label">Plugin spawned items: 0</label>
        \\  <label id="hint">Spawned entities carry plugin-owned SpawnedItem data.</label>
        \\</panel>
    , tree);
    if (tree.findById("plugin_tools_panel")) |idx| {
        tree.nodes.items[idx].style.width = 420.0;
        tree.nodes.items[idx].style.bg_color = .{ .r = 0.08, .g = 0.11, .b = 0.16, .a = 0.95 };
    }
    if (tree.findById("spawn")) |idx| tree.nodes.items[idx].style.bg_color = .{ .r = 0.16, .g = 0.48, .b = 0.78, .a = 1.0 };
    return .{
        .app = app,
        .tree = tree,
        .rate_label = tree.findById("rate_label") orelse return error.MissingRateLabel,
        .spawn_label = tree.findById("spawn_label") orelse return error.MissingSpawnLabel,
    };
}

/// Mutable state owned by the plugin and edited by its runtime UI.
pub const Settings = struct {
    animation_rate: f32 = 1.0,
    random_state: u32 = 0x6D2B79F5,
    spawned_items: u32 = 0,
};

/// Data attached to every item spawned by this plugin.
pub const SpawnedItem = struct {
    x: f32,
    y: f32,
    phase: f32,
    size: f32,
};

/// Static plugin example composed into an application with `App.addPlugin`.
pub const AnimationToolsPlugin = struct {
    /// Stable plugin identity used by the module graph.
    pub const id = "examples.animation-tools";

    /// Registers the plugin's ECS type and application settings resource.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(SpawnedItem);
        try app.resources.insert(Settings, .{});
        try app.scheduler.addSystem(.{
            .name = "animation_tools.advance_items",
            .stage = .update,
            .run = advanceItems,
        });
    }

    /// Changes the animation speed while keeping it within the useful demo range.
    pub fn adjustAnimationRate(settings: *Settings, delta: f32) void {
        settings.animation_rate = @min(4.0, @max(0.25, settings.animation_rate + delta));
    }

    /// Advances the deterministic PRNG and returns a normalized float in [0, 1).
    pub fn nextUnit(settings: *Settings) f32 {
        settings.random_state = nextRandom(settings.random_state);
        return @as(f32, @floatFromInt(settings.random_state >> 8)) / 16_777_216.0;
    }

    /// Spawns an item at a repeatable pseudo-random position and records its data.
    pub fn spawnRandomItem(app: *engine.App) !void {
        const settings = app.resources.get(Settings) orelse return error.PluginNotBuilt;
        const e = try app.world.spawn();
        try app.world.set(e, SpawnedItem, .{
            .x = nextUnit(settings) * 800.0 - 400.0,
            .y = nextUnit(settings) * 450.0 - 225.0,
            .phase = nextUnit(settings) * 6.2831855,
            .size = 12.0 + nextUnit(settings) * 28.0,
        });
        settings.spawned_items += 1;
    }

    fn advanceItems(ctx: *engine.SystemContext) !void {
        const settings = ctx.resources.get(Settings) orelse return;
        var query = try ctx.query(.{ .write = .{SpawnedItem} });
        defer query.deinit();
        while (query.next()) |row| {
            row.write(SpawnedItem).phase += ctx.dt * settings.animation_rate;
        }
    }
};

fn nextRandom(state: u32) u32 {
    var value = state;
    value ^= value << 13;
    value ^= value >> 17;
    value ^= value << 5;
    return value;
}

test "plugin random stream is deterministic and normalized" {
    var first = Settings{};
    var second = Settings{};
    for (0..16) |_| {
        const a = AnimationToolsPlugin.nextUnit(&first);
        const b = AnimationToolsPlugin.nextUnit(&second);
        try @import("std").testing.expectEqual(a, b);
        try @import("std").testing.expect(a >= 0.0 and a < 1.0);
    }
}

test "animation rate stays inside the supported range" {
    var settings = Settings{};
    AnimationToolsPlugin.adjustAnimationRate(&settings, -10.0);
    try @import("std").testing.expectEqual(@as(f32, 0.25), settings.animation_rate);
    AnimationToolsPlugin.adjustAnimationRate(&settings, 20.0);
    try @import("std").testing.expectEqual(@as(f32, 4.0), settings.animation_rate);
}
