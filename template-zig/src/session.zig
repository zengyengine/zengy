//! The town owns the inventory and clock, while the farm region owns its planted beds.
const std = @import("std");
const persistence = @import("persistence");

pub const Session = struct {
    day: u8 = 1,
    seeds: [3]u8 = .{ 9, 6, 3 },
    planted: [3]u8 = .{ 0, 0, 0 },
};

const clock_id = persistence.stableId("starter", "clock-and-inventory");
const farm_id = persistence.stableId("starter", "farm");

pub fn save(allocator: std.mem.Allocator, io: std.Io, root: []const u8, session: Session) !void {
    var store = try persistence.Store.init(allocator, root, .{});
    defer store.deinit();
    const clock = [_]u8{ session.day, session.seeds[0], session.seeds[1], session.seeds[2] };
    var regions = persistence.RegionStore.init(allocator);
    defer regions.deinit();
    try regions.put(.{ .id = farm_id, .payload = &session.planted });
    _ = try store.save(io, "garden", .{
        .metadata = .{ .game_version = "1", .saved_at_unix_ms = @intCast(@max(0, std.Io.Timestamp.now(io, .real).toMilliseconds())), .playtime_ms = 0 },
        .world_payload = "",
        .resources = &.{.{ .id = clock_id, .schema_version = 1, .payload = &clock }},
        .regions = regions.snapshots(),
    });
}

pub fn load(allocator: std.mem.Allocator, io: std.Io, root: []const u8) !Session {
    var store = try persistence.Store.init(allocator, root, .{});
    defer store.deinit();
    var saved = try store.load(io, "garden");
    defer saved.deinit();
    var session = Session{};
    var clock_found = false;
    var farm_found = false;
    for (saved.resources) |resource| {
        if (resource.id != clock_id) continue;
        if (resource.schema_version != 1 or resource.payload.len != 4) return error.InvalidGardenSave;
        session.day = resource.payload[0];
        session.seeds = resource.payload[1..4].*;
        clock_found = true;
    }
    for (saved.regions) |region| {
        if (region.id != farm_id) continue;
        if (region.schema_version != 1 or region.payload.len != 3) return error.InvalidGardenSave;
        session.planted = region.payload[0..3].*;
        farm_found = true;
    }
    if (!clock_found or !farm_found) return error.InvalidGardenSave;
    return session;
}

test "reopen the slot with a fresh store after leaving the farm" {
    var directory = std.testing.tmpDir(.{});
    defer directory.cleanup();
    const root = try std.fs.path.join(std.testing.allocator, &.{ ".zig-cache/tmp", &directory.sub_path });
    defer std.testing.allocator.free(root);
    const original = Session{ .day = 4, .seeds = .{ 8, 6, 2 }, .planted = .{ 1, 0, 1 } };
    try save(std.testing.allocator, std.testing.io, root, original);
    try std.testing.expectEqualDeep(original, try load(std.testing.allocator, std.testing.io, root));
}
