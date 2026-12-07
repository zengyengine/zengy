//! Headless procedural-world plugin contract for deterministic chunk generation and streaming.

const std = @import("std");
const engine = @import("engine");

/// Chunk width and height in generated sample cells.
pub const CHUNK_SIDE: usize = 8;
/// Number of generated sample cells in a chunk.
pub const CHUNK_CELL_COUNT: usize = CHUNK_SIDE * CHUNK_SIDE;
/// Maximum streaming radius accepted by this bounded example.
pub const MAX_STREAM_RADIUS: u8 = 4;
const MAX_TRACKED_CHUNKS: usize = (MAX_STREAM_RADIUS * 2 + 1) * (MAX_STREAM_RADIUS * 2 + 1);

const ChunkRecord = struct { entity: engine.EntityHandle, coord: ChunkCoord, seed: u64 };

/// Integer coordinate of one world chunk.
pub const ChunkCoord = struct { x: i32, y: i32 };

/// One generated chunk stored as an ECS component.
pub const ProceduralChunk = struct {
    coord: ChunkCoord,
    seed: u64,
    heights: [CHUNK_CELL_COUNT]u8,
};

/// Streaming state shared by the procedural-world plugin.
pub const WorldStream = struct {
    center: ChunkCoord = .{ .x = 0, .y = 0 },
    radius: u8 = 1,
    seed: u64 = 0x5a454e4759,
    chunks_created: u64 = 0,
    chunks_removed: u64 = 0,
};

/// Registers chunk data and its streaming configuration resource.
pub const ProceduralWorldPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.plugins.procedural_world";

    /// Installs the ECS chunk contract used by game-owned terrain adapters.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(ProceduralChunk);
        try app.resources.insert(WorldStream, .{});
    }
};

/// Generates deterministic cell heights for `coord` from a stable little-endian seed key.
pub fn generateChunk(seed: u64, coord: ChunkCoord) ProceduralChunk {
    var chunk = ProceduralChunk{ .coord = coord, .seed = seed, .heights = undefined };
    for (0..CHUNK_CELL_COUNT) |index| {
        var key: [16]u8 = undefined;
        std.mem.writeInt(u64, key[0..8], seed, .little);
        std.mem.writeInt(i32, key[8..12], coord.x, .little);
        std.mem.writeInt(i32, key[12..16], coord.y, .little);
        var hasher = std.hash.Wyhash.init(seed);
        hasher.update(&key);
        var cell_key: [4]u8 = undefined;
        std.mem.writeInt(u32, &cell_key, @intCast(index), .little);
        hasher.update(&cell_key);
        chunk.heights[index] = @truncate(hasher.final() >> 24);
    }
    return chunk;
}

/// Keeps exactly the chunks within `WorldStream.radius` of `center` alive in the ECS world.
pub fn streamAround(app: *engine.App, center: ChunkCoord) !void {
    const stream = app.resources.get(WorldStream) orelse return error.WorldStreamMissing;
    const radius = @min(stream.radius, MAX_STREAM_RADIUS);
    const desired = try makeWindow(center, radius);

    var existing: [MAX_TRACKED_CHUNKS]ChunkRecord = undefined;
    var existing_count: usize = 0;
    {
        var query = try app.world.query(.{ .read = .{ProceduralChunk} });
        defer query.deinit();
        while (query.next()) |row| {
            if (existing_count == existing.len) return error.StreamCapacityExceeded;
            const chunk = row.read(ProceduralChunk);
            existing[existing_count] = .{ .entity = row.entity, .coord = chunk.coord, .seed = chunk.seed };
            existing_count += 1;
        }
    }

    const seed = stream.seed;
    var spawned: [MAX_TRACKED_CHUNKS]engine.EntityHandle = undefined;
    var spawned_count: usize = 0;
    errdefer for (spawned[0..spawned_count]) |entity| {
        _ = app.world.despawn(entity) catch false;
    };

    var removed_count: u64 = 0;
    for (existing[0..existing_count]) |record| {
        if (!containsWindow(&desired, record.coord) or record.seed != seed) removed_count += 1;
    }

    var expected_spawned_count: usize = 0;
    for (desired.coords[0..desired.count]) |coord| {
        if (!hasChunk(existing[0..existing_count], coord, seed)) expected_spawned_count += 1;
    }
    try app.world.reserveDespawns(expected_spawned_count + @as(usize, @intCast(removed_count)));

    for (desired.coords[0..desired.count]) |coord| {
        if (hasChunk(existing[0..existing_count], coord, seed)) continue;
        spawned[spawned_count] = try spawnChunk(app, generateChunk(seed, coord));
        spawned_count += 1;
    }

    for (existing[0..existing_count]) |record| {
        if (containsWindow(&desired, record.coord) and record.seed == seed) continue;
        _ = try app.world.despawn(record.entity);
    }

    stream.center = center;
    stream.radius = radius;
    stream.chunks_created += spawned_count;
    stream.chunks_removed += removed_count;
}

const ChunkWindow = struct {
    coords: [MAX_TRACKED_CHUNKS]ChunkCoord = undefined,
    count: usize = 0,
};

fn makeWindow(center: ChunkCoord, radius: u8) !ChunkWindow {
    const radius_i64: i64 = radius;
    const min_x = @as(i64, center.x) - radius_i64;
    const max_x = @as(i64, center.x) + radius_i64;
    const min_y = @as(i64, center.y) - radius_i64;
    const max_y = @as(i64, center.y) + radius_i64;
    if (min_x < std.math.minInt(i32) or max_x > std.math.maxInt(i32) or
        min_y < std.math.minInt(i32) or max_y > std.math.maxInt(i32))
        return error.CoordinateOutOfRange;

    var window = ChunkWindow{};
    var y = min_y;
    while (y <= max_y) : (y += 1) {
        var x = min_x;
        while (x <= max_x) : (x += 1) {
            window.coords[window.count] = .{ .x = @intCast(x), .y = @intCast(y) };
            window.count += 1;
        }
    }
    return window;
}

fn containsWindow(window: *const ChunkWindow, coord: ChunkCoord) bool {
    for (window.coords[0..window.count]) |desired| {
        if (sameCoord(desired, coord)) return true;
    }
    return false;
}

fn hasChunk(records: []const ChunkRecord, coord: ChunkCoord, seed: u64) bool {
    for (records) |record| {
        if (record.seed == seed and sameCoord(record.coord, coord)) return true;
    }
    return false;
}

fn spawnChunk(app: *engine.App, chunk: ProceduralChunk) !engine.EntityHandle {
    const entity = try app.world.spawn();
    errdefer {
        _ = app.world.despawn(entity) catch false;
    }
    try app.world.set(entity, ProceduralChunk, chunk);
    return entity;
}

fn sameCoord(a: ChunkCoord, b: ChunkCoord) bool {
    return a.x == b.x and a.y == b.y;
}

fn countChunks(world: *engine.World) !usize {
    var query = try world.query(.{ .read = .{ProceduralChunk} });
    defer query.deinit();
    var count: usize = 0;
    while (query.next()) |_| count += 1;
    return count;
}

/// Generates, streams, then moves the active chunk window to demonstrate deterministic reuse.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{});
    defer app.deinit();
    try app.addPlugin(ProceduralWorldPlugin);
    try app.initialize();
    try streamAround(&app, .{ .x = 0, .y = 0 });
    const before = try countChunks(&app.world);
    try streamAround(&app, .{ .x = 1, .y = 0 });
    const after = try countChunks(&app.world);
    std.debug.print("Procedural world streamed chunks: {d} active after generation, {d} after moving window.\n", .{ before, after });
}

test "procedural chunks are deterministic across runs and coordinates" {
    const a = generateChunk(1234, .{ .x = -7, .y = 12 });
    const b = generateChunk(1234, .{ .x = -7, .y = 12 });
    const other_seed = generateChunk(5678, .{ .x = -7, .y = 12 });
    try std.testing.expectEqual(a, b);
    try std.testing.expect(!std.mem.eql(u8, &a.heights, &other_seed.heights));
}

test "chunk streaming reuses overlap and despawns chunks outside the active window" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(ProceduralWorldPlugin);
    try app.initialize();
    try streamAround(&app, .{ .x = 0, .y = 0 });
    try std.testing.expectEqual(@as(usize, 9), try countChunks(&app.world));
    const stream = app.resources.get(WorldStream).?;
    try std.testing.expectEqual(@as(u64, 9), stream.chunks_created);

    try streamAround(&app, .{ .x = 1, .y = 0 });
    try std.testing.expectEqual(@as(usize, 9), try countChunks(&app.world));
    try std.testing.expectEqual(@as(u64, 12), stream.chunks_created);
    try std.testing.expectEqual(@as(u64, 3), stream.chunks_removed);
}

test "changing the world seed regenerates every active chunk" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(ProceduralWorldPlugin);
    try app.initialize();
    try streamAround(&app, .{ .x = 0, .y = 0 });

    const stream = app.resources.get(WorldStream).?;
    stream.seed +%= 1;
    try streamAround(&app, .{ .x = 0, .y = 0 });
    try std.testing.expectEqual(@as(u64, 18), stream.chunks_created);
    try std.testing.expectEqual(@as(u64, 9), stream.chunks_removed);

    var query = try app.world.query(.{ .read = .{ProceduralChunk} });
    defer query.deinit();
    while (query.next()) |row| try std.testing.expectEqual(stream.seed, row.read(ProceduralChunk).seed);
}

test "out of range chunk windows fail without changing streaming state" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();
    try app.addPlugin(ProceduralWorldPlugin);
    try app.initialize();
    try streamAround(&app, .{ .x = 0, .y = 0 });
    const stream = app.resources.get(WorldStream).?;
    const created_before = stream.chunks_created;
    const removed_before = stream.chunks_removed;
    const center_before = stream.center;

    try std.testing.expectError(error.CoordinateOutOfRange, streamAround(&app, .{ .x = std.math.maxInt(i32), .y = 0 }));
    try std.testing.expectEqual(created_before, stream.chunks_created);
    try std.testing.expectEqual(removed_before, stream.chunks_removed);
    try std.testing.expectEqual(center_before, stream.center);
    try std.testing.expectEqual(@as(usize, 9), try countChunks(&app.world));
}

test "chunk streaming rolls back partially generated windows on allocation failure" {
    var fail_after: usize = 0;
    var completed = false;
    while (fail_after < 24) : (fail_after += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var app = engine.App.init(failing.allocator(), .{});
        defer app.deinit();
        try app.addPlugin(ProceduralWorldPlugin);
        try app.initialize();
        try app.world.enableChangeTracking(ProceduralChunk);
        try streamAround(&app, .{ .x = 0, .y = 0 });
        const stream = app.resources.get(WorldStream).?;
        const created_before = stream.chunks_created;
        const removed_before = stream.chunks_removed;
        const entity_count_before = app.world.entity_count;
        const center_before = stream.center;

        failing.fail_index = failing.alloc_index + fail_after;
        const result = streamAround(&app, .{ .x = 1, .y = 0 });
        failing.fail_index = std.math.maxInt(usize);
        if (result) |_| {
            try std.testing.expectEqual(@as(usize, 9), try countChunks(&app.world));
            try std.testing.expectEqual(@as(u64, 12), stream.chunks_created);
            try std.testing.expectEqual(@as(u64, 3), stream.chunks_removed);
            completed = true;
            break;
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            try std.testing.expectEqual(@as(usize, 9), try countChunks(&app.world));
            try std.testing.expectEqual(entity_count_before, app.world.entity_count);
            try std.testing.expectEqual(created_before, stream.chunks_created);
            try std.testing.expectEqual(removed_before, stream.chunks_removed);
            try std.testing.expectEqual(center_before, stream.center);
        }
    }
    try std.testing.expect(completed);
}
