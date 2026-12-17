//! Headless inventory, item catalog, and data-driven crafting module (`src/sim/inventory.zig`).
//!
//! Notice how no specific item or recipe is hardcoded here: all definitions are populated
//! at startup from `data/items.json` and `data/recipes.toml`.

const std = @import("std");
const engine = @import("engine");
const data_loader = @import("data_loader.zig");
const survival = @import("survival.zig");

pub const MAX_SLOTS: usize = 16;

/// One stack inside a survivor's backpack.
pub const ItemStack = struct {
    item_id: []const u8,
    count: u32,
};

/// Engine resource holding all item definitions loaded from `data/items.json`.
pub const ItemCatalog = struct {
    allocator: std.mem.Allocator,
    items: []data_loader.ItemDef,

    pub fn deinit(self: *ItemCatalog) void {
        for (self.items) |*item| @constCast(item).deinit(self.allocator);
        self.allocator.free(self.items);
    }

    pub fn find(self: *const ItemCatalog, id: []const u8) ?*const data_loader.ItemDef {
        for (self.items) |*item| {
            if (std.mem.eql(u8, item.id, id)) return item;
        }
        return null;
    }
};

/// Engine resource holding all crafting recipes loaded from `data/recipes.toml`.
pub const RecipeCatalog = struct {
    allocator: std.mem.Allocator,
    recipes: []data_loader.RecipeDef,

    pub fn deinit(self: *RecipeCatalog) void {
        for (self.recipes) |*r| @constCast(r).deinit(self.allocator);
        self.allocator.free(self.recipes);
    }

    pub fn find(self: *const RecipeCatalog, id: []const u8) ?*const data_loader.RecipeDef {
        for (self.recipes) |*r| {
            if (std.mem.eql(u8, r.id, id)) return r;
        }
        return null;
    }
};

/// Backpack component storing stacked items and total carried weight.
pub const Inventory = struct {
    slots: [MAX_SLOTS]?ItemStack = @splat(null),
    max_weight: f32 = 18.0,

    pub fn clear(self: *Inventory) void {
        self.slots = @splat(null);
    }

    pub fn countItem(self: *const Inventory, item_id: []const u8) u32 {
        var total: u32 = 0;
        for (self.slots) |slot| {
            if (slot) |s| {
                if (std.mem.eql(u8, s.item_id, item_id)) total += s.count;
            }
        }
        return total;
    }

    pub fn totalWeight(self: *const Inventory, catalog: *const ItemCatalog) f32 {
        var w: f32 = 0.0;
        for (self.slots) |slot| {
            if (slot) |s| {
                const unit_w = if (catalog.find(s.item_id)) |def| def.weight else 0.5;
                w += unit_w * @as(f32, @floatFromInt(s.count));
            }
        }
        return w;
    }

    pub fn addItem(self: *Inventory, catalog: *const ItemCatalog, item_id: []const u8, count: u32) bool {
        if (count == 0) return false;
        const unit_w = if (catalog.find(item_id)) |def| def.weight else 0.5;
        if (self.totalWeight(catalog) + unit_w * @as(f32, @floatFromInt(count)) > self.max_weight) {
            return false;
        }
        const canonical_id = if (catalog.find(item_id)) |def| def.id else item_id;
        for (&self.slots) |*slot| {
            if (slot.*) |*s| {
                if (std.mem.eql(u8, s.item_id, canonical_id)) {
                    s.count += count;
                    return true;
                }
            }
        }
        for (&self.slots) |*slot| {
            if (slot.* == null) {
                slot.* = .{ .item_id = canonical_id, .count = count };
                return true;
            }
        }
        return false;
    }

    pub fn removeItem(self: *Inventory, item_id: []const u8, count: u32) bool {
        if (self.countItem(item_id) < count) return false;
        var remaining = count;
        for (&self.slots) |*slot| {
            if (slot.*) |*s| {
                if (std.mem.eql(u8, s.item_id, item_id)) {
                    if (s.count <= remaining) {
                        remaining -= s.count;
                        slot.* = null;
                    } else {
                        s.count -= remaining;
                        remaining = 0;
                    }
                    if (remaining == 0) return true;
                }
            }
        }
        return remaining == 0;
    }

    /// Moves a stack into an empty slot, merges stacks of the same `item_id`,
    /// or swaps two distinct slots. Returns `false` if indices are invalid or identical,
    /// or if the source slot is empty.
    pub fn moveOrSwapSlot(self: *Inventory, from_idx: usize, to_idx: usize) bool {
        if (from_idx >= MAX_SLOTS or to_idx >= MAX_SLOTS or from_idx == to_idx) return false;
        const src = self.slots[from_idx] orelse return false;

        if (self.slots[to_idx]) |*dst| {
            if (std.mem.eql(u8, src.item_id, dst.item_id)) {
                dst.count += src.count;
                self.slots[from_idx] = null;
                return true;
            }
            const tmp = dst.*;
            self.slots[to_idx] = src;
            self.slots[from_idx] = tmp;
            return true;
        } else {
            self.slots[to_idx] = src;
            self.slots[from_idx] = null;
            return true;
        }
    }

    /// Uses one unit directly from `idx` (`.food`, `.drink`, or `.medical`).
    /// Returns the canonical `item_id` on success, or `null` if empty/non-usable.
    pub fn useSlot(
        self: *Inventory,
        idx: usize,
        catalog: *const ItemCatalog,
        stats: *survival.SurvivalStats,
        hp: *i32,
        max_hp: i32,
    ) ?[]const u8 {
        if (idx >= MAX_SLOTS) return null;
        var slot = &(self.slots[idx] orelse return null);
        const def = catalog.find(slot.item_id) orelse return null;

        switch (def.category) {
            .food, .drink => {
                stats.hunger = @min(100.0, stats.hunger + def.hunger_restore);
                stats.thirst = @min(100.0, stats.thirst + def.thirst_restore);
            },
            .medical => {
                hp.* = @min(max_hp, hp.* + def.heal);
                if (def.stops_bleeding) stats.bleeding = false;
            },
            .material, .objective => return null,
        }

        if (slot.count <= 1) {
            self.slots[idx] = null;
        } else {
            slot.count -= 1;
        }
        return def.id;
    }

    /// Drops one unit from `idx` and returns its `item_id`, or `null` when invalid/empty.
    pub fn dropOneFromSlot(self: *Inventory, idx: usize) ?[]const u8 {
        if (idx >= MAX_SLOTS) return null;
        var slot = &(self.slots[idx] orelse return null);
        const id = slot.item_id;
        if (slot.count <= 1) {
            self.slots[idx] = null;
        } else {
            slot.count -= 1;
        }
        return id;
    }
};

/// Consumes the first carried item matching `.food` or `.drink`, updating `SurvivalStats`.
pub fn consumeSustenance(inv: *Inventory, catalog: *const ItemCatalog, stats: *survival.SurvivalStats) ?[]const u8 {
    for (inv.slots) |slot| {
        const s = slot orelse continue;
        const def = catalog.find(s.item_id) orelse continue;
        if (def.category != .food and def.category != .drink) continue;
        if (inv.removeItem(def.id, 1)) {
            stats.hunger = @min(100.0, stats.hunger + def.hunger_restore);
            stats.thirst = @min(100.0, stats.thirst + def.thirst_restore);
            return def.id;
        }
    }
    return null;
}

/// Applies the first carried `.medical` item, healing HP and stopping bleeding if applicable.
pub fn useMedical(inv: *Inventory, catalog: *const ItemCatalog, stats: *survival.SurvivalStats, hp: *i32, max_hp: i32) ?[]const u8 {
    for (inv.slots) |slot| {
        const s = slot orelse continue;
        const def = catalog.find(s.item_id) orelse continue;
        if (def.category != .medical) continue;
        if (inv.removeItem(def.id, 1)) {
            hp.* = @min(max_hp, hp.* + def.heal);
            if (def.stops_bleeding) stats.bleeding = false;
            return def.id;
        }
    }
    return null;
}

/// Crafts `recipe_id` if ingredients are present in `inv`, emitting `game.item_crafted` on `events`.
pub fn tryCraft(
    inv: *Inventory,
    items: *const ItemCatalog,
    recipes: *const RecipeCatalog,
    events: *engine.events.EventBus,
    recipe_id: []const u8,
) !bool {
    const rec = recipes.find(recipe_id) orelse return false;
    if (inv.countItem(rec.input_a) < rec.count_a) return false;
    if (rec.input_b.len > 0 and inv.countItem(rec.input_b) < rec.count_b) return false;

    if (!inv.removeItem(rec.input_a, rec.count_a)) return false;
    if (rec.input_b.len > 0 and rec.count_b > 0) {
        if (!inv.removeItem(rec.input_b, rec.count_b)) return false;
    }
    if (!inv.addItem(items, rec.output_item, rec.output_count)) return false;

    try events.post(.{ .name = "game.item_crafted", .payload = rec.output_item });
    return true;
}

test "inventory stacks items, consumes food/medical, and crafts recipes from TOML/JSON" {
    const items = try data_loader.parseItemsJson(std.testing.allocator,
        \\{"items": [
        \\  {"id": "scrap_cloth", "name": "Cloth", "category": "material", "weight": 0.2},
        \\  {"id": "bandage", "name": "Bandage", "category": "medical", "weight": 0.2, "heal": 25, "stops_bleeding": true},
        \\  {"id": "canned_food", "name": "Food", "category": "food", "weight": 0.7, "hunger_restore": 30.0}
        \\]}
    );
    var catalog = ItemCatalog{ .allocator = std.testing.allocator, .items = items };
    defer catalog.deinit();

    const recs = try data_loader.parseRecipesToml(std.testing.allocator,
        \\[[recipes]]
        \\id = "craft_bandage"
        \\input_a = "scrap_cloth"
        \\count_a = 2
        \\output_item = "bandage"
        \\output_count = 1
    );
    var recipe_cat = RecipeCatalog{ .allocator = std.testing.allocator, .recipes = recs };
    defer recipe_cat.deinit();

    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    var inv = Inventory{};
    try std.testing.expect(inv.addItem(&catalog, "scrap_cloth", 2));
    try std.testing.expect(inv.addItem(&catalog, "canned_food", 1));
    try std.testing.expect(try tryCraft(&inv, &catalog, &recipe_cat, &app.events, "craft_bandage"));
    try std.testing.expectEqual(@as(u32, 1), inv.countItem("bandage"));
    try std.testing.expectEqual(@as(u32, 0), inv.countItem("scrap_cloth"));

    var stats = survival.SurvivalStats{ .hunger = 40.0, .bleeding = true };
    var hp: i32 = 60;
    try std.testing.expect(consumeSustenance(&inv, &catalog, &stats) != null);
    try std.testing.expectApproxEqAbs(@as(f32, 70.0), stats.hunger, 0.001);

    try std.testing.expect(useMedical(&inv, &catalog, &stats, &hp, 100) != null);
    try std.testing.expectEqual(@as(i32, 85), hp);
    try std.testing.expect(!stats.bleeding);
}

test "inventory slot move, swap, merge, direct use, and drop" {
    const items = try data_loader.parseItemsJson(std.testing.allocator,
        \\{"items": [
        \\  {"id": "water_bottle", "name": "Water", "category": "drink", "weight": 0.5, "thirst_restore": 35.0},
        \\  {"id": "bandage", "name": "Bandage", "category": "medical", "weight": 0.2, "heal": 25, "stops_bleeding": true},
        \\  {"id": "scrap_cloth", "name": "Cloth", "category": "material", "weight": 0.2}
        \\]}
    );
    var catalog = ItemCatalog{ .allocator = std.testing.allocator, .items = items };
    defer catalog.deinit();

    var inv = Inventory{};
    inv.slots[0] = .{ .item_id = catalog.find("water_bottle").?.id, .count = 2 };
    inv.slots[1] = .{ .item_id = catalog.find("scrap_cloth").?.id, .count = 3 };
    inv.slots[4] = .{ .item_id = catalog.find("water_bottle").?.id, .count = 1 };

    // Swap distinct items between slot 0 and slot 1.
    try std.testing.expect(inv.moveOrSwapSlot(0, 1));
    try std.testing.expectEqualStrings("scrap_cloth", inv.slots[0].?.item_id);
    try std.testing.expectEqualStrings("water_bottle", inv.slots[1].?.item_id);

    // Move slot 0 into empty slot 7.
    try std.testing.expect(inv.moveOrSwapSlot(0, 7));
    try std.testing.expect(inv.slots[0] == null);
    try std.testing.expectEqualStrings("scrap_cloth", inv.slots[7].?.item_id);

    // Merge matching stacks (slot 1 water x2 + slot 4 water x1 -> slot 4 water x3).
    try std.testing.expect(inv.moveOrSwapSlot(1, 4));
    try std.testing.expect(inv.slots[1] == null);
    try std.testing.expectEqual(@as(u32, 3), inv.slots[4].?.count);

    // Direct slot use consumes drink, whereas material slot is rejected.
    var stats = survival.SurvivalStats{ .thirst = 20.0 };
    var hp: i32 = 80;
    try std.testing.expectEqualStrings("water_bottle", inv.useSlot(4, &catalog, &stats, &hp, 100).?);
    try std.testing.expectApproxEqAbs(@as(f32, 55.0), stats.thirst, 0.001);
    try std.testing.expectEqual(@as(u32, 2), inv.slots[4].?.count);
    try std.testing.expect(inv.useSlot(7, &catalog, &stats, &hp, 100) == null);

    // Drop one unit decrements stack and eventually clears slot.
    try std.testing.expectEqualStrings("water_bottle", inv.dropOneFromSlot(4).?);
    try std.testing.expectEqual(@as(u32, 1), inv.slots[4].?.count);
    try std.testing.expectEqualStrings("water_bottle", inv.dropOneFromSlot(4).?);
    try std.testing.expect(inv.slots[4] == null);
    try std.testing.expect(inv.dropOneFromSlot(4) == null);
}
