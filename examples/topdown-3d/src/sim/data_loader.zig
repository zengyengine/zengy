//! Data loaders for `examples/topdown-3d` (`JSON` item catalog + `TOML` recipes & worlds).
//!
//! This module shows how a game can load external content without hardcoding items,
//! crafting recipes, or map layouts in Zig source files:
//! - `parseItemsJson` uses Zig's native `std.json` (zero C overhead for JSON configs).
//! - `parseRecipesToml` and `parseWorldToml` use `toml_format.TomlService` bridged to `std.json.Value`.

const std = @import("std");
const toml_format = @import("toml_format");

pub const ItemCategory = enum {
    objective,
    food,
    drink,
    material,
    medical,
};

/// Single item archetype loaded from `data/items.json`.
pub const ItemDef = struct {
    id: []const u8,
    name: []const u8,
    category: ItemCategory,
    weight: f32 = 0.5,
    hunger_restore: f32 = 0.0,
    thirst_restore: f32 = 0.0,
    heal: i32 = 0,
    stops_bleeding: bool = false,
    points: u32 = 10,

    pub fn deinit(self: *ItemDef, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.name);
    }
};

/// Crafting recipe loaded from `data/recipes.toml`.
pub const RecipeDef = struct {
    id: []const u8,
    input_a: []const u8,
    count_a: u32 = 1,
    input_b: []const u8 = "",
    count_b: u32 = 0,
    output_item: []const u8,
    output_count: u32 = 1,

    pub fn deinit(self: *RecipeDef, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.input_a);
        if (self.input_b.len > 0) allocator.free(self.input_b);
        allocator.free(self.output_item);
    }
};

pub const StructureDef = struct {
    x: f32,
    z: f32,
    w: f32 = 2.0,
    h: f32 = 2.2,
    d: f32 = 0.8,
};

pub const LootDef = struct {
    x: f32,
    z: f32,
    item_id: []const u8,

    pub fn deinit(self: *LootDef, allocator: std.mem.Allocator) void {
        allocator.free(self.item_id);
    }
};

pub const HostileDef = struct {
    x: f32,
    z: f32,
    patrol_x: f32,
    patrol_z: f32,
    speed: f32 = 2.6,
    sight_radius: f32 = 4.5,
    noise_radius: f32 = 7.0,
};

/// Complete sector/map definition loaded from `data/worlds/*.toml`.
pub const WorldData = struct {
    title: []const u8,
    half_extent: f32 = 11.5,
    player_speed: f32 = 5.4,
    dash_speed: f32 = 11.5,
    max_hp: i32 = 100,
    start_hour: f32 = 9.5,
    hours_per_minute: f32 = 3.0,
    entry_script: []const u8 = "",
    spawn_x: f32 = -7.5,
    spawn_z: f32 = 7.5,
    extract_x: f32 = 8.5,
    extract_z: f32 = -8.5,
    extract_radius: f32 = 1.6,
    structures: []StructureDef,
    loot: []LootDef,
    hostiles: []HostileDef,

    pub fn deinit(self: *WorldData, allocator: std.mem.Allocator) void {
        allocator.free(self.title);
        if (self.entry_script.len > 0) allocator.free(self.entry_script);
        allocator.free(self.structures);
        for (self.loot) |*l| l.deinit(allocator);
        allocator.free(self.loot);
        allocator.free(self.hostiles);
    }
};

const JsonItem = struct {
    id: []const u8,
    name: []const u8,
    category: []const u8 = "material",
    weight: f32 = 0.5,
    hunger_restore: f32 = 0.0,
    thirst_restore: f32 = 0.0,
    heal: i32 = 0,
    stops_bleeding: bool = false,
    points: u32 = 10,
};

const JsonItemsDoc = struct {
    items: []const JsonItem,
};

fn parseCategory(cat: []const u8) ItemCategory {
    if (std.mem.eql(u8, cat, "objective")) return .objective;
    if (std.mem.eql(u8, cat, "food")) return .food;
    if (std.mem.eql(u8, cat, "drink")) return .drink;
    if (std.mem.eql(u8, cat, "medical")) return .medical;
    return .material;
}

/// Parses `data/items.json` into owned `ItemDef` entries using `std.json`.
pub fn parseItemsJson(allocator: std.mem.Allocator, source: []const u8) ![]ItemDef {
    var parsed = try std.json.parseFromSlice(JsonItemsDoc, allocator, source, .{
        .ignore_unknown_fields = true,
    });
    defer parsed.deinit();

    var list: std.ArrayList(ItemDef) = .empty;
    errdefer {
        for (list.items) |*item| item.deinit(allocator);
        list.deinit(allocator);
    }

    for (parsed.value.items) |raw| {
        const id_copy = try allocator.dupe(u8, raw.id);
        errdefer allocator.free(id_copy);
        const name_copy = try allocator.dupe(u8, raw.name);
        errdefer allocator.free(name_copy);

        try list.append(allocator, .{
            .id = id_copy,
            .name = name_copy,
            .category = parseCategory(raw.category),
            .weight = raw.weight,
            .hunger_restore = raw.hunger_restore,
            .thirst_restore = raw.thirst_restore,
            .heal = raw.heal,
            .stops_bleeding = raw.stops_bleeding,
            .points = raw.points,
        });
    }

    return list.toOwnedSlice(allocator);
}

fn asFloat(val: std.json.Value, fallback: f32) f32 {
    return switch (val) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => fallback,
    };
}

fn asInt(val: std.json.Value, fallback: i32) i32 {
    return switch (val) {
        .integer => |i| @intCast(i),
        .float => |f| @intFromFloat(f),
        else => fallback,
    };
}

fn asU32(val: std.json.Value, fallback: u32) u32 {
    return switch (val) {
        .integer => |i| @intCast(@max(0, i)),
        .float => |f| @intFromFloat(@max(0.0, f)),
        else => fallback,
    };
}

fn asString(val: std.json.Value) ?[]const u8 {
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

/// Parses `data/recipes.toml` into owned `RecipeDef` entries via `TomlService`.
pub fn parseRecipesToml(allocator: std.mem.Allocator, source: []const u8) ![]RecipeDef {
    const raw_table = try toml_format.TomlService.parseTable(allocator, source);
    defer toml_format.TomlService.freeTable(allocator, raw_table);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json_root = try toml_format.tableToJsonValue(arena.allocator(), raw_table);
    const root_obj = switch (json_root) {
        .object => |o| o,
        else => return error.InvalidRecipesRoot,
    };

    var recipes: std.ArrayList(RecipeDef) = .empty;
    errdefer {
        for (recipes.items) |*r| r.deinit(allocator);
        recipes.deinit(allocator);
    }

    if (root_obj.get("recipes")) |arr_val| {
        if (arr_val == .array) {
            for (arr_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const id_s = if (obj.get("id")) |v| asString(v) orelse continue else continue;
                const in_a = if (obj.get("input_a")) |v| asString(v) orelse continue else continue;
                const in_b = if (obj.get("input_b")) |v| asString(v) orelse "" else "";
                const out_s = if (obj.get("output_item")) |v| asString(v) orelse continue else continue;

                const id_copy = try allocator.dupe(u8, id_s);
                errdefer allocator.free(id_copy);
                const a_copy = try allocator.dupe(u8, in_a);
                errdefer allocator.free(a_copy);
                const b_copy = if (in_b.len > 0) try allocator.dupe(u8, in_b) else "";
                errdefer if (b_copy.len > 0) allocator.free(b_copy);
                const out_copy = try allocator.dupe(u8, out_s);

                try recipes.append(allocator, .{
                    .id = id_copy,
                    .input_a = a_copy,
                    .count_a = if (obj.get("count_a")) |v| asU32(v, 1) else 1,
                    .input_b = b_copy,
                    .count_b = if (obj.get("count_b")) |v| asU32(v, 0) else 0,
                    .output_item = out_copy,
                    .output_count = if (obj.get("output_count")) |v| asU32(v, 1) else 1,
                });
            }
        }
    }

    return recipes.toOwnedSlice(allocator);
}

/// Parses a sector `.toml` file into owned `WorldData` via `TomlService`.
pub fn parseWorldToml(allocator: std.mem.Allocator, source: []const u8) !WorldData {
    const raw_table = try toml_format.TomlService.parseTable(allocator, source);
    defer toml_format.TomlService.freeTable(allocator, raw_table);

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const json_root = try toml_format.tableToJsonValue(arena.allocator(), raw_table);
    const root_obj = switch (json_root) {
        .object => |o| o,
        else => return error.InvalidWorldRoot,
    };

    var title: []const u8 = "Untitled Sector";
    var half_extent: f32 = 11.5;
    var player_speed: f32 = 5.4;
    var dash_speed: f32 = 11.5;
    var max_hp: i32 = 100;
    var start_hour: f32 = 9.5;
    var hours_per_minute: f32 = 3.0;
    var entry_script_slice: []const u8 = "";

    if (root_obj.get("world")) |w_val| {
        if (w_val == .object) {
            const w = w_val.object;
            if (w.get("title")) |v| if (asString(v)) |s| {
                title = s;
            };
            if (w.get("half_extent")) |v| half_extent = asFloat(v, half_extent);
            if (w.get("player_speed")) |v| player_speed = asFloat(v, player_speed);
            if (w.get("dash_speed")) |v| dash_speed = asFloat(v, dash_speed);
            if (w.get("max_hp")) |v| max_hp = asInt(v, max_hp);
            if (w.get("start_hour")) |v| start_hour = asFloat(v, start_hour);
            if (w.get("hours_per_minute")) |v| hours_per_minute = asFloat(v, hours_per_minute);
            if (w.get("entry_script")) |v| if (asString(v)) |s| {
                entry_script_slice = s;
            };
        }
    }

    var spawn_x: f32 = -7.5;
    var spawn_z: f32 = 7.5;
    if (root_obj.get("spawn")) |sp_val| {
        if (sp_val == .object) {
            if (sp_val.object.get("x")) |v| spawn_x = asFloat(v, spawn_x);
            if (sp_val.object.get("z")) |v| spawn_z = asFloat(v, spawn_z);
        }
    }

    var extract_x: f32 = 8.5;
    var extract_z: f32 = -8.5;
    var extract_radius: f32 = 1.6;
    if (root_obj.get("extract")) |ex_val| {
        if (ex_val == .object) {
            if (ex_val.object.get("x")) |v| extract_x = asFloat(v, extract_x);
            if (ex_val.object.get("z")) |v| extract_z = asFloat(v, extract_z);
            if (ex_val.object.get("radius")) |v| extract_radius = asFloat(v, extract_radius);
        }
    }

    var structures: std.ArrayList(StructureDef) = .empty;
    errdefer structures.deinit(allocator);
    if (root_obj.get("structures")) |st_val| {
        if (st_val == .array) {
            for (st_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                try structures.append(allocator, .{
                    .x = if (obj.get("x")) |v| asFloat(v, 0.0) else 0.0,
                    .z = if (obj.get("z")) |v| asFloat(v, 0.0) else 0.0,
                    .w = if (obj.get("w")) |v| asFloat(v, 2.0) else 2.0,
                    .h = if (obj.get("h")) |v| asFloat(v, 2.2) else 2.2,
                    .d = if (obj.get("d")) |v| asFloat(v, 0.8) else 0.8,
                });
            }
        }
    }

    var loot: std.ArrayList(LootDef) = .empty;
    errdefer {
        for (loot.items) |*l| l.deinit(allocator);
        loot.deinit(allocator);
    }
    if (root_obj.get("loot")) |loot_val| {
        if (loot_val == .array) {
            for (loot_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const item_id = if (obj.get("item_id")) |v| asString(v) orelse "supply_crate" else "supply_crate";
                try loot.append(allocator, .{
                    .x = if (obj.get("x")) |v| asFloat(v, 0.0) else 0.0,
                    .z = if (obj.get("z")) |v| asFloat(v, 0.0) else 0.0,
                    .item_id = try allocator.dupe(u8, item_id),
                });
            }
        }
    }

    var hostiles: std.ArrayList(HostileDef) = .empty;
    errdefer hostiles.deinit(allocator);
    if (root_obj.get("hostiles")) |h_val| {
        if (h_val == .array) {
            for (h_val.array.items) |item| {
                if (item != .object) continue;
                const obj = item.object;
                const hx = if (obj.get("x")) |v| asFloat(v, 0.0) else 0.0;
                const hz = if (obj.get("z")) |v| asFloat(v, 0.0) else 0.0;
                try hostiles.append(allocator, .{
                    .x = hx,
                    .z = hz,
                    .patrol_x = if (obj.get("patrol_x")) |v| asFloat(v, hx + 3.0) else hx + 3.0,
                    .patrol_z = if (obj.get("patrol_z")) |v| asFloat(v, hz) else hz,
                    .speed = if (obj.get("speed")) |v| asFloat(v, 2.6) else 2.6,
                    .sight_radius = if (obj.get("sight_radius")) |v| asFloat(v, 4.5) else 4.5,
                    .noise_radius = if (obj.get("noise_radius")) |v| asFloat(v, 7.0) else 7.0,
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
        .half_extent = half_extent,
        .player_speed = player_speed,
        .dash_speed = dash_speed,
        .max_hp = max_hp,
        .start_hour = start_hour,
        .hours_per_minute = hours_per_minute,
        .entry_script = script_copy,
        .spawn_x = spawn_x,
        .spawn_z = spawn_z,
        .extract_x = extract_x,
        .extract_z = extract_z,
        .extract_radius = extract_radius,
        .structures = try structures.toOwnedSlice(allocator),
        .loot = try loot.toOwnedSlice(allocator),
        .hostiles = try hostiles.toOwnedSlice(allocator),
    };
}

test "parseItemsJson, parseRecipesToml, and parseWorldToml parse game data cleanly" {
    const items_json =
        \\{"items": [
        \\  {"id": "canned_food", "name": "Canned Ration", "category": "food", "weight": 0.7, "hunger_restore": 35.0},
        \\  {"id": "bandage", "name": "Bandage", "category": "medical", "weight": 0.2, "heal": 25, "stops_bleeding": true}
        \\]}
    ;
    const items = try parseItemsJson(std.testing.allocator, items_json);
    defer {
        for (items) |*it| @constCast(it).deinit(std.testing.allocator);
        std.testing.allocator.free(items);
    }
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expectEqual(ItemCategory.food, items[0].category);
    try std.testing.expect(items[1].stops_bleeding);

    const recipes_toml =
        \\[[recipes]]
        \\id = "craft_bandage"
        \\input_a = "scrap_cloth"
        \\count_a = 2
        \\output_item = "bandage"
        \\output_count = 1
    ;
    const recipes = try parseRecipesToml(std.testing.allocator, recipes_toml);
    defer {
        for (recipes) |*r| @constCast(r).deinit(std.testing.allocator);
        std.testing.allocator.free(recipes);
    }
    try std.testing.expectEqual(@as(usize, 1), recipes.len);
    try std.testing.expectEqual(@as(u32, 2), recipes[0].count_a);

    const world_toml =
        \\[world]
        \\title = "Sector Alpha"
        \\start_hour = 20.5
        \\[spawn]
        \\x = -3.0
        \\z = 4.0
        \\[[loot]]
        \\x = 1.0
        \\z = 2.0
        \\item_id = "canned_food"
    ;
    var wd = try parseWorldToml(std.testing.allocator, world_toml);
    defer wd.deinit(std.testing.allocator);
    try std.testing.expectEqualStrings("Sector Alpha", wd.title);
    try std.testing.expectApproxEqAbs(@as(f32, 20.5), wd.start_hour, 0.001);
    try std.testing.expectEqualStrings("canned_food", wd.loot[0].item_id);
}
