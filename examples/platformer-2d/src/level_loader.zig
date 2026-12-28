//! Data loaders for the 2D platformer game (`TOML` levels + `JSON` visual theme).
//!
//! Keeping data parsing in its own module makes it easy to load external content files
//! without hardcoding level geometry or color palettes in gameplay/render code.

const std = @import("std");
const toml_format = @import("toml_format");

/// Collision behavior of a level platform rectangle.
pub const PlatformKind = enum {
    solid,
    oneway,
    hazard,
};

/// Platform rectangle parsed from `[[platforms]]` in a `.toml` level file.
pub const PlatformDef = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    kind: PlatformKind = .solid,
};

/// Collectible coin position parsed from `[[coins]]` in a `.toml` level file.
pub const CoinDef = struct {
    x: f32,
    y: f32,
};

/// Axis-aligned rectangle used for the level goal area.
pub const RectDef = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,
};

/// RGB color palette loaded from `data/theme.json` via `std.json`.
pub const ThemeColors = struct {
    sky: [3]u8 = .{ 17, 24, 39 },
    grid: [3]u8 = .{ 28, 38, 58 },
    solid_body: [3]u8 = .{ 51, 65, 85 },
    solid_top: [3]u8 = .{ 52, 211, 153 },
    oneway: [3]u8 = .{ 56, 189, 248 },
    hazard: [3]u8 = .{ 220, 38, 38 },
    coin: [3]u8 = .{ 250, 204, 21 },
    player: [3]u8 = .{ 245, 158, 11 },
    goal: [3]u8 = .{ 34, 197, 94 },
};

/// Complete level definition owned by the caller (`deinit` releases all slices).
pub const LevelData = struct {
    title: []const u8,
    gravity: f32 = 920.0,
    move_speed: f32 = 190.0,
    jump_velocity: f32 = -360.0,
    world_width: f32 = 1120.0,
    world_height: f32 = 420.0,
    entry_script: []const u8 = "",
    spawn_x: f32 = 48.0,
    spawn_y: f32 = 260.0,
    goal: RectDef = .{ .x = 900.0, .y = 200.0, .w = 28.0, .h = 44.0 },
    platforms: []PlatformDef,
    coins: []CoinDef,

    pub fn deinit(self: *LevelData, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        if (self.entry_script.len > 0) allocator.free(self.entry_script);
        allocator.free(self.platforms);
        allocator.free(self.coins);
    }
};

fn asFloat(val: std.json.Value, fallback: f32) f32 {
    return switch (val) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => fallback,
    };
}

fn asString(val: std.json.Value) ?[]const u8 {
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn parseKind(name: []const u8) PlatformKind {
    if (std.mem.eql(u8, name, "oneway")) return .oneway;
    if (std.mem.eql(u8, name, "hazard")) return .hazard;
    return .solid;
}

/// Parses a `.json` color theme file into `ThemeColors` using Zig's native `std.json`.
pub fn parseThemeJson(allocator: std.mem.Allocator, source: []const u8) !ThemeColors {
    var parsed = try std.json.parseFromSlice(ThemeColors, allocator, source, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();
    return parsed.value;
}

/// Parses a `.toml` level file using Zengy's `TomlService` and bridges it to `std.json.Value`
/// so fields can be inspected cleanly without depending directly on the underlying TOML library.
pub fn parseLevelToml(allocator: std.mem.Allocator, source: []const u8) !LevelData {
    const raw_table = try toml_format.TomlService.parseTable(allocator, source);
    defer toml_format.TomlService.freeTable(allocator, raw_table);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json_root = try toml_format.tableToJsonValue(arena.allocator(), raw_table);
    const root_obj = switch (json_root) {
        .object => |o| o,
        else => return error.InvalidLevelRoot,
    };

    var title: []const u8 = "Untitled Level";
    var gravity: f32 = 920.0;
    var move_speed: f32 = 190.0;
    var jump_velocity: f32 = -360.0;
    var world_width: f32 = 1120.0;
    var world_height: f32 = 420.0;
    var entry_script_slice: []const u8 = "";

    // `[runtime]` / `[level]` section holds physics tuning and metadata.
    const cfg_opt = root_obj.get("level") orelse root_obj.get("runtime");
    if (cfg_opt) |rt_val| {
        if (rt_val == .object) {
            const rt = rt_val.object;
            if (rt.get("title")) |v| if (asString(v)) |s| {
                title = s;
            };
            if (rt.get("gravity")) |v| gravity = asFloat(v, gravity);
            if (rt.get("move_speed")) |v| move_speed = asFloat(v, move_speed);
            if (rt.get("jump_velocity")) |v| jump_velocity = asFloat(v, jump_velocity);
            if (rt.get("world_width")) |v| world_width = asFloat(v, world_width);
            if (rt.get("world_height")) |v| world_height = asFloat(v, world_height);
            if (rt.get("entry_script")) |v| if (asString(v)) |s| {
                entry_script_slice = s;
            };
        }
    }

    var spawn_x: f32 = 48.0;
    var spawn_y: f32 = 260.0;
    if (root_obj.get("spawn")) |sp_val| {
        if (sp_val == .object) {
            if (sp_val.object.get("x")) |v| spawn_x = asFloat(v, spawn_x);
            if (sp_val.object.get("y")) |v| spawn_y = asFloat(v, spawn_y);
        }
    }

    var goal = RectDef{ .x = 900.0, .y = 200.0, .w = 28.0, .h = 44.0 };
    if (root_obj.get("goal")) |g_val| {
        if (g_val == .object) {
            if (g_val.object.get("x")) |v| goal.x = asFloat(v, goal.x);
            if (g_val.object.get("y")) |v| goal.y = asFloat(v, goal.y);
            if (g_val.object.get("w")) |v| goal.w = asFloat(v, goal.w);
            if (g_val.object.get("h")) |v| goal.h = asFloat(v, goal.h);
        }
    }

    var platforms: std.ArrayList(PlatformDef) = .empty;
    errdefer platforms.deinit(allocator);
    if (root_obj.get("platforms")) |plats_val| {
        if (plats_val == .array) {
            for (plats_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const kind_str = if (obj.get("kind")) |kv| (asString(kv) orelse "solid") else "solid";
                try platforms.append(allocator, .{
                    .x = if (obj.get("x")) |v| asFloat(v, 0.0) else 0.0,
                    .y = if (obj.get("y")) |v| asFloat(v, 0.0) else 0.0,
                    .w = if (obj.get("w")) |v| asFloat(v, 32.0) else 32.0,
                    .h = if (obj.get("h")) |v| asFloat(v, 16.0) else 16.0,
                    .kind = parseKind(kind_str),
                });
            }
        }
    }

    var coins: std.ArrayList(CoinDef) = .empty;
    errdefer coins.deinit(allocator);
    if (root_obj.get("coins")) |coins_val| {
        if (coins_val == .array) {
            for (coins_val.array.items) |item| {
                if (item != .object) continue;
                try coins.append(allocator, .{
                    .x = if (item.object.get("x")) |v| asFloat(v, 0.0) else 0.0,
                    .y = if (item.object.get("y")) |v| asFloat(v, 0.0) else 0.0,
                });
            }
        }
    }

    const title_copy = try allocator.dupe(u8, title);
    errdefer allocator.free(title_copy);
    const script_copy = if (entry_script_slice.len > 0) try allocator.dupe(u8, entry_script_slice) else "";
    errdefer if (script_copy.len > 0) allocator.free(script_copy);

    return .{
        .title = title_copy,
        .gravity = gravity,
        .move_speed = move_speed,
        .jump_velocity = jump_velocity,
        .world_width = world_width,
        .world_height = world_height,
        .entry_script = script_copy,
        .spawn_x = spawn_x,
        .spawn_y = spawn_y,
        .goal = goal,
        .platforms = try platforms.toOwnedSlice(allocator),
        .coins = try coins.toOwnedSlice(allocator),
    };
}

test "parseLevelToml and parseThemeJson load level data and palette" {
    const sample_toml =
        \\[level]
        \\title = "Test Stage"
        \\gravity = 750.0
        \\move_speed = 200.0
        \\jump_velocity = -350.0
        \\
        \\[spawn]
        \\x = 32.0
        \\y = 180.0
        \\
        \\[goal]
        \\x = 500.0
        \\y = 140.0
        \\w = 24.0
        \\h = 40.0
        \\
        \\[[platforms]]
        \\x = 0.0
        \\y = 220.0
        \\w = 300.0
        \\h = 20.0
        \\kind = "solid"
        \\
        \\[[platforms]]
        \\x = 120.0
        \\y = 160.0
        \\w = 80.0
        \\h = 12.0
        \\kind = "oneway"
        \\
        \\[[coins]]
        \\x = 150.0
        \\y = 130.0
    ;

    var lvl = try parseLevelToml(std.testing.allocator, sample_toml);
    defer lvl.deinit(std.testing.allocator);

    try std.testing.expectEqualStrings("Test Stage", lvl.title);
    try std.testing.expectApproxEqAbs(@as(f32, 750.0), lvl.gravity, 0.001);
    try std.testing.expectEqual(@as(usize, 2), lvl.platforms.len);
    try std.testing.expectEqual(PlatformKind.oneway, lvl.platforms[1].kind);
    try std.testing.expectEqual(@as(usize, 1), lvl.coins.len);

    const theme = try parseThemeJson(std.testing.allocator, "{\"sky\": [10, 20, 30], \"coin\": [255, 220, 0]}");
    try std.testing.expectEqual([3]u8{ 10, 20, 30 }, theme.sky);
    try std.testing.expectEqual([3]u8{ 255, 220, 0 }, theme.coin);
}
