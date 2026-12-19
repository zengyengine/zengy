//! Backend-independent CPU spatial primitives and ray intersection helpers.

const std = @import("std");

/// Axis-aligned 2D bounds.
pub const Aabb2 = struct {
    min: [2]f32,
    max: [2]f32,

    pub fn contains(self: Aabb2, point: [2]f32) bool {
        return point[0] >= self.min[0] and point[0] <= self.max[0] and point[1] >= self.min[1] and point[1] <= self.max[1];
    }

    pub fn intersects(self: Aabb2, other: Aabb2) bool {
        return self.min[0] <= other.max[0] and self.max[0] >= other.min[0] and self.min[1] <= other.max[1] and self.max[1] >= other.min[1];
    }
};

/// Axis-aligned 3D bounds.
pub const Aabb3 = struct {
    min: [3]f32,
    max: [3]f32,

    pub fn contains(self: Aabb3, point: [3]f32) bool {
        inline for (0..3) |axis| {
            if (!std.math.isFinite(point[axis]) or !std.math.isFinite(self.min[axis]) or !std.math.isFinite(self.max[axis])) return false;
            if (self.min[axis] > self.max[axis] or point[axis] < self.min[axis] or point[axis] > self.max[axis]) return false;
        }
        return true;
    }

    pub fn intersects(self: Aabb3, other: Aabb3) bool {
        inline for (0..3) |axis| {
            if (!std.math.isFinite(self.min[axis]) or !std.math.isFinite(self.max[axis]) or
                !std.math.isFinite(other.min[axis]) or !std.math.isFinite(other.max[axis])) return false;
            if (self.min[axis] > self.max[axis] or other.min[axis] > other.max[axis] or
                self.min[axis] > other.max[axis] or self.max[axis] < other.min[axis]) return false;
        }
        return true;
    }
};

test "Aabb3 rejects non-finite points and bounds" {
    const finite = Aabb3{ .min = .{ -1, -1, -1 }, .max = .{ 1, 1, 1 } };
    const nan = std.math.nan(f32);
    try std.testing.expect(!finite.contains(.{ nan, 0, 0 }));
    try std.testing.expect(!finite.intersects(.{ .min = .{ nan, 0, 0 }, .max = .{ 2, 2, 2 } }));
    try std.testing.expect(finite.contains(.{ 0, 0, 0 }));
    try std.testing.expect(!finite.intersects(.{ .min = .{ 2, 2, 2 }, .max = .{ 3, 3, 3 } }));
}

/// 2D ray whose direction need not be normalized; hit values are ray parameters `t`.
pub const Ray2 = struct { origin: [2]f32, direction: [2]f32 };

/// 3D sphere used by analytic spatial queries.
pub const Sphere3 = struct { center: [3]f32, radius: f32 };

/// Oriented box. Axes must be normalized and mutually orthogonal.
pub const Obb3 = struct { center: [3]f32, half_extents: [3]f32, axes: [3][3]f32 };

/// Plane using the equation `dot(normal, point) + distance = 0`.
pub const Plane3 = struct { normal: [3]f32, distance: f32 };

/// Ray whose direction need not be normalized; hit values are ray parameters `t`.
pub const Ray3 = struct { origin: [3]f32, direction: [3]f32 };

/// Returns the ray parameter where a ray crosses a plane, limited to `[0, max_t]`.
pub fn rayPlane3(ray: Ray3, plane: Plane3, max_t: f32) ?f32 {
    if (!std.math.isFinite(max_t) or max_t < 0 or !std.math.isFinite(plane.distance)) return null;
    for (0..3) |axis| if (!std.math.isFinite(ray.origin[axis]) or !std.math.isFinite(ray.direction[axis]) or !std.math.isFinite(plane.normal[axis])) return null;
    const denominator = dot3(ray.direction, plane.normal);
    if (@abs(denominator) <= 1e-8) return null;
    const t = -(dot3(ray.origin, plane.normal) + plane.distance) / denominator;
    return if (t >= 0 and t <= max_t) t else null;
}

/// Returns the ray parameter where a ray first enters an oriented box.
pub fn rayObb3(ray: Ray3, box: Obb3, max_t: f32) ?f32 {
    var local_ray: Ray3 = .{ .origin = .{ 0, 0, 0 }, .direction = .{ 0, 0, 0 } };
    for (0..3) |axis| {
        if (!std.math.isFinite(box.center[axis]) or !std.math.isFinite(box.half_extents[axis]) or box.half_extents[axis] < 0) return null;
        const offset = ray.origin[axis] - box.center[axis];
        for (0..3) |basis| {
            local_ray.origin[basis] += offset * box.axes[basis][axis];
            local_ray.direction[basis] += ray.direction[axis] * box.axes[basis][axis];
        }
    }
    const local_bounds = Aabb3{ .min = .{ -box.half_extents[0], -box.half_extents[1], -box.half_extents[2] }, .max = box.half_extents };
    return rayAabb3(local_ray, local_bounds, max_t);
}

/// Tests sphere/AABB overlap by clamping the sphere center to the box.
pub fn intersectsAabbSphere(bounds: Aabb3, sphere: Sphere3) bool {
    if (!std.math.isFinite(sphere.radius) or sphere.radius < 0) return false;
    var distance_squared: f32 = 0;
    for (0..3) |axis| {
        if (!std.math.isFinite(sphere.center[axis]) or !std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis]) or bounds.min[axis] > bounds.max[axis]) return false;
        const closest = std.math.clamp(sphere.center[axis], bounds.min[axis], bounds.max[axis]);
        const delta = sphere.center[axis] - closest;
        distance_squared += delta * delta;
    }
    return distance_squared <= sphere.radius * sphere.radius;
}

/// Deterministic broad-phase index for 2D entity bounds. IDs are caller-defined stable `u64`s.
pub const SpatialHash2D = struct {
    allocator: std.mem.Allocator,
    cell_size: f32,
    max_cells_per_item: usize,
    cells: std.AutoHashMapUnmanaged(CellCoord, std.ArrayList(u64)) = .empty,
    items: std.AutoHashMapUnmanaged(u64, Aabb2) = .empty,
    /// Entries removed from `cells` / `items` since their last tombstone purge (see `purgeTombstones`).
    cell_tombstones: usize = 0,
    item_tombstones: usize = 0,

    const CellCoord = struct { x: i32, y: i32 };
    const CellRange = struct { min_x: i32, max_x: i32, min_y: i32, max_y: i32 };

    /// Creates an index. `max_cells_per_item` bounds accidental huge insertions.
    pub fn init(allocator: std.mem.Allocator, cell_size: f32, max_cells_per_item: usize) !SpatialHash2D {
        if (!std.math.isFinite(cell_size) or cell_size <= 0 or max_cells_per_item == 0) return error.InvalidSpatialHashConfig;
        return .{ .allocator = allocator, .cell_size = cell_size, .max_cells_per_item = max_cells_per_item };
    }

    /// Releases indexed bounds and cell lists.
    pub fn deinit(self: *SpatialHash2D) void {
        var values = self.cells.valueIterator();
        while (values.next()) |bucket| bucket.deinit(self.allocator);
        self.cells.deinit(self.allocator);
        self.items.deinit(self.allocator);
    }

    /// Number of distinct items currently indexed.
    pub fn count(self: *const SpatialHash2D) usize {
        return self.items.count();
    }

    /// Inserts or updates an item. Capacity is reserved before memberships change, so OOM leaves
    /// the previous index contents intact. Bounds include their maximum edges.
    pub fn insert(self: *SpatialHash2D, id: u64, bounds: Aabb2) !void {
        const range = try self.cellRange(bounds);
        const cell_count = try self.rangeCount(range);
        if (cell_count > self.max_cells_per_item) return error.ItemCoversTooManyCells;
        const coords = try self.allocator.alloc(CellCoord, cell_count);
        defer self.allocator.free(coords);
        fillCoords(range, coords);
        const is_new_item = !self.items.contains(id);
        if (is_new_item) try self.items.ensureUnusedCapacity(self.allocator, 1);
        const extra_cells = std.math.cast(u32, cell_count) orelse return error.CellCountOverflow;
        try self.cells.ensureUnusedCapacity(self.allocator, extra_cells);
        // Purge before any lookup below takes a pointer; rehashing keeps the capacity reserved above.
        purgeTombstones(CellCoord, std.ArrayList(u64), &self.cells, &self.cell_tombstones);
        if (is_new_item) purgeTombstones(u64, Aabb2, &self.items, &self.item_tombstones);
        var created = try self.allocator.alloc(CellCoord, cell_count);
        defer self.allocator.free(created);
        var created_count: usize = 0;
        errdefer self.rollbackCreated(created[0..created_count]);

        // Reserve every bucket before appending to any of them.
        for (coords) |coord| {
            const entry = self.cells.getOrPutAssumeCapacity(coord);
            if (!entry.found_existing) {
                entry.value_ptr.* = .empty;
                created[created_count] = coord;
                created_count += 1;
            }
            if (!containsId(entry.value_ptr.items, id)) try entry.value_ptr.ensureUnusedCapacity(self.allocator, 1);
        }

        for (coords) |coord| {
            const bucket = self.cells.getPtr(coord).?;
            if (!containsId(bucket.items, id)) bucket.appendAssumeCapacity(id);
        }
        if (self.items.get(id)) |old_bounds| self.removeOldCells(id, try self.cellRange(old_bounds), range);
        self.items.putAssumeCapacity(id, bounds);
    }

    /// Removes an item and all of its cell memberships. Returns false for an unknown ID.
    pub fn remove(self: *SpatialHash2D, id: u64) bool {
        const bounds = self.items.fetchRemove(id) orelse return false;
        self.item_tombstones += 1;
        self.removeOldCells(id, self.cellRange(bounds.value) catch return false, null);
        return true;
    }

    /// Appends each intersecting item once, sorted by ID for deterministic processing.
    pub fn query(self: *const SpatialHash2D, bounds: Aabb2, output: *std.ArrayList(u64)) !void {
        const range = try self.cellRange(bounds);
        if (try self.rangeCount(range) > self.max_cells_per_item) return error.QueryCoversTooManyCells;
        var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
        defer seen.deinit(self.allocator);
        const start = output.items.len;
        var y: i64 = range.min_y;
        while (y <= range.max_y) : (y += 1) {
            var x: i64 = range.min_x;
            while (x <= range.max_x) : (x += 1) {
                const bucket = self.cells.get(.{ .x = @intCast(x), .y = @intCast(y) }) orelse continue;
                for (bucket.items) |id| {
                    const item = self.items.get(id) orelse continue;
                    if (!item.intersects(bounds) or seen.contains(id)) continue;
                    try seen.put(self.allocator, id, {});
                    try output.append(self.allocator, id);
                }
            }
        }
        sortIds(output.items[start..]);
    }

    fn cellRange(self: *const SpatialHash2D, bounds: Aabb2) !CellRange {
        for (0..2) |axis| {
            if (!std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis]) or bounds.min[axis] > bounds.max[axis]) return error.InvalidBounds;
        }
        return .{
            .min_x = try self.coordinate(bounds.min[0]),
            .max_x = try self.coordinate(bounds.max[0]),
            .min_y = try self.coordinate(bounds.min[1]),
            .max_y = try self.coordinate(bounds.max[1]),
        };
    }

    fn coordinate(self: *const SpatialHash2D, value: f32) !i32 {
        const cell = @floor(@as(f64, value) / @as(f64, self.cell_size));
        if (cell < @as(f64, @floatFromInt(std.math.minInt(i32))) or cell > @as(f64, @floatFromInt(std.math.maxInt(i32)))) return error.CellCoordinateOverflow;
        return @intFromFloat(cell);
    }

    fn rangeCount(self: *const SpatialHash2D, range: CellRange) !usize {
        _ = self;
        const width: u64 = @intCast(@as(i64, range.max_x) - range.min_x + 1);
        const height: u64 = @intCast(@as(i64, range.max_y) - range.min_y + 1);
        const total = std.math.mul(u64, width, height) catch return error.CellCountOverflow;
        return std.math.cast(usize, total) orelse error.CellCountOverflow;
    }

    fn fillCoords(range: CellRange, output: []CellCoord) void {
        var index: usize = 0;
        var y: i64 = range.min_y;
        while (y <= range.max_y) : (y += 1) {
            var x: i64 = range.min_x;
            while (x <= range.max_x) : (x += 1) {
                output[index] = .{ .x = @intCast(x), .y = @intCast(y) };
                index += 1;
            }
        }
    }

    fn removeOldCells(self: *SpatialHash2D, id: u64, old: CellRange, keep: ?CellRange) void {
        var y: i64 = old.min_y;
        while (y <= old.max_y) : (y += 1) {
            var x: i64 = old.min_x;
            while (x <= old.max_x) : (x += 1) {
                const coord = CellCoord{ .x = @intCast(x), .y = @intCast(y) };
                if (keep) |range| if (containsCoord(range, coord)) continue;
                const bucket = self.cells.getPtr(coord) orelse continue;
                for (bucket.items, 0..) |candidate, index| if (candidate == id) {
                    _ = bucket.swapRemove(index);
                    break;
                };
                if (bucket.items.len == 0) {
                    const removed = self.cells.fetchRemove(coord).?;
                    self.cell_tombstones += 1;
                    var empty = removed.value;
                    empty.deinit(self.allocator);
                }
            }
        }
    }

    fn rollbackCreated(self: *SpatialHash2D, coords: []const CellCoord) void {
        for (coords) |coord| {
            if (self.cells.fetchRemove(coord)) |removed| {
                self.cell_tombstones += 1;
                var empty = removed.value;
                empty.deinit(self.allocator);
            }
        }
    }
};

/// Zig's hash map leaves a tombstone for every removal and does not regrow for them. Cell coordinates of a moving
/// item and caller IDs are often never reused, so churn would turn every free slot into a tombstone and each lookup
/// of an absent key (an empty cell visited by `query`, a new ID) would probe the whole table. Before inserting, the
/// map is rehashed in place (no allocation, same capacity) once tombstones reach half of the slots without a live
/// entry, which keeps the amortized cost per removal O(1). Invalidates pointers into `map`.
fn purgeTombstones(comptime K: type, comptime V: type, map: *std.AutoHashMapUnmanaged(K, V), tombstones: *usize) void {
    if (tombstones.* == 0) return;
    if (tombstones.* * 2 >= map.capacity() - map.count()) {
        map.rehash(std.hash_map.AutoContext(K){});
        tombstones.* = 0;
    }
}

fn containsId(items: []const u64, id: u64) bool {
    for (items) |item| if (item == id) return true;
    return false;
}

fn containsCoord(range: SpatialHash2D.CellRange, coord: SpatialHash2D.CellCoord) bool {
    return coord.x >= range.min_x and coord.x <= range.max_x and coord.y >= range.min_y and coord.y <= range.max_y;
}

fn sortIds(items: []u64) void {
    if (items.len < 2) return;
    var start = items.len / 2;
    while (start > 0) {
        start -= 1;
        siftDown(items, start, items.len);
    }
    var end = items.len;
    while (end > 1) {
        end -= 1;
        std.mem.swap(u64, &items[0], &items[end]);
        siftDown(items, 0, end);
    }
}

fn siftDown(items: []u64, start: usize, end: usize) void {
    var root = start;
    while (root * 2 + 1 < end) {
        var child = root * 2 + 1;
        if (child + 1 < end and items[child] < items[child + 1]) child += 1;
        if (items[root] >= items[child]) return;
        std.mem.swap(u64, &items[root], &items[child]);
        root = child;
    }
}

test "ray intersections handle parallel axes, inside origins, and bounded hits" {
    try std.testing.expectApproxEqAbs(@as(f32, 1), rayAabb2(.{ .origin = .{ 0, 0 }, .direction = .{ 2, 0 } }, .{ .min = .{ 2, -1 }, .max = .{ 3, 1 } }, 2).?, 1e-6);
    const aabb = Aabb3{ .min = .{ 2, -1, -1 }, .max = .{ 3, 1, 1 } };
    try std.testing.expectApproxEqAbs(@as(f32, 1), rayAabb3(.{ .origin = .{ 0, 0, 0 }, .direction = .{ 2, 0, 0 } }, aabb, 2).?, 1e-6);
    try std.testing.expect(rayAabb3(.{ .origin = .{ 0, 2, 0 }, .direction = .{ 1, 0, 0 } }, aabb, 10) == null);
    try std.testing.expectEqual(@as(?f32, 0), rayAabb3(.{ .origin = .{ 2.5, 0, 0 }, .direction = .{ 1, 0, 0 } }, aabb, 10));
    try std.testing.expectApproxEqAbs(@as(f32, 1), raySphere3(.{ .origin = .{ 0, 0, 0 }, .direction = .{ 1, 0, 0 } }, .{ .center = .{ 2, 0, 0 }, .radius = 1 }, 4).?, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1), rayPlane3(.{ .origin = .{ 0, 2, 0 }, .direction = .{ 0, -2, 0 } }, .{ .normal = .{ 0, 1, 0 }, .distance = 0 }, 3).?, 1e-6);
    const obb = Obb3{ .center = .{ 2, 0, 0 }, .half_extents = .{ 1, 1, 1 }, .axes = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } } };
    try std.testing.expectApproxEqAbs(@as(f32, 1), rayObb3(.{ .origin = .{ 0, 0, 0 }, .direction = .{ 1, 0, 0 } }, obb, 4).?, 1e-6);
    try std.testing.expect(intersectsAabbSphere(aabb, .{ .center = .{ 1.5, 0, 0 }, .radius = 0.5 }));
}

test "spatial hash deduplicates candidates and updates memberships" {
    var index = try SpatialHash2D.init(std.testing.allocator, 10, 32);
    defer index.deinit();
    try index.insert(9, .{ .min = .{ -1, -1 }, .max = .{ 11, 11 } });
    try index.insert(2, .{ .min = .{ 2, 2 }, .max = .{ 4, 4 } });
    var found: std.ArrayList(u64) = .empty;
    defer found.deinit(std.testing.allocator);
    try index.query(.{ .min = .{ -5, -5 }, .max = .{ 15, 15 } }, &found);
    try std.testing.expectEqualSlices(u64, &.{ 2, 9 }, found.items);
    try index.insert(9, .{ .min = .{ 20, 20 }, .max = .{ 21, 21 } });
    found.clearRetainingCapacity();
    try index.query(.{ .min = .{ -5, -5 }, .max = .{ 15, 15 } }, &found);
    try std.testing.expectEqualSlices(u64, &.{2}, found.items);
    found.clearRetainingCapacity();
    try index.query(.{ .min = .{ 20, 20 }, .max = .{ 21, 21 } }, &found);
    try std.testing.expectEqualSlices(u64, &.{9}, found.items);
    try std.testing.expect(index.remove(9));
    try std.testing.expectEqual(@as(usize, 1), index.count());
}

test "spatial hash insertion allocation failures preserve the index" {
    var fail_offset: usize = 0;
    while (fail_offset < 8) : (fail_offset += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{});
        var index = try SpatialHash2D.init(failing.allocator(), 1, 64);
        defer index.deinit();
        failing.fail_index = failing.alloc_index + fail_offset;
        index.insert(7, .{ .min = .{ -1, -1 }, .max = .{ 1, 1 } }) catch |err| {
            try std.testing.expect(err == error.OutOfMemory);
            try std.testing.expectEqual(@as(usize, 0), index.count());
            var results: std.ArrayList(u64) = .empty;
            defer results.deinit(std.testing.allocator);
            try index.query(.{ .min = .{ -2, -2 }, .max = .{ 2, 2 } }, &results);
            try std.testing.expectEqual(@as(usize, 0), results.items.len);
            continue;
        };
        try std.testing.expectEqual(@as(usize, 1), index.count());
    }
}

/// Returns the first non-negative ray parameter that intersects `bounds`, within `max_t`.
pub fn rayAabb3(ray: Ray3, bounds: Aabb3, max_t: f32) ?f32 {
    if (!std.math.isFinite(max_t) or max_t < 0) return null;
    for (0..3) |axis| {
        if (!std.math.isFinite(ray.origin[axis]) or !std.math.isFinite(ray.direction[axis]) or
            !std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis]) or bounds.min[axis] > bounds.max[axis]) return null;
    }
    var near: f32 = 0;
    var far = max_t;
    for (0..3) |axis| {
        const origin = ray.origin[axis];
        const direction = ray.direction[axis];
        if (@abs(direction) <= 1e-8) {
            if (origin < bounds.min[axis] or origin > bounds.max[axis]) return null;
            continue;
        }
        const inv = 1 / direction;
        var a = (bounds.min[axis] - origin) * inv;
        var b = (bounds.max[axis] - origin) * inv;
        if (a > b) std.mem.swap(f32, &a, &b);
        near = @max(near, a);
        far = @min(far, b);
        if (near > far) return null;
    }
    return near;
}

/// Returns the first non-negative 2D ray parameter that intersects `bounds`, within `max_t`.
pub fn rayAabb2(ray: Ray2, bounds: Aabb2, max_t: f32) ?f32 {
    if (!std.math.isFinite(max_t) or max_t < 0) return null;
    for (0..2) |axis| {
        if (!std.math.isFinite(ray.origin[axis]) or !std.math.isFinite(ray.direction[axis]) or
            !std.math.isFinite(bounds.min[axis]) or !std.math.isFinite(bounds.max[axis]) or bounds.min[axis] > bounds.max[axis]) return null;
    }
    var near: f32 = 0;
    var far = max_t;
    for (0..2) |axis| {
        const origin = ray.origin[axis];
        const direction = ray.direction[axis];
        if (@abs(direction) <= 1e-8) {
            if (origin < bounds.min[axis] or origin > bounds.max[axis]) return null;
            continue;
        }
        const inv = 1 / direction;
        var a = (bounds.min[axis] - origin) * inv;
        var b = (bounds.max[axis] - origin) * inv;
        if (a > b) std.mem.swap(f32, &a, &b);
        near = @max(near, a);
        far = @min(far, b);
        if (near > far) return null;
    }
    return near;
}

/// Returns the first non-negative ray parameter that intersects `sphere`, within `max_t`.
pub fn raySphere3(ray: Ray3, sphere: Sphere3, max_t: f32) ?f32 {
    if (!std.math.isFinite(max_t) or max_t < 0 or !std.math.isFinite(sphere.radius) or sphere.radius < 0) return null;
    for (0..3) |axis| if (!std.math.isFinite(ray.origin[axis]) or !std.math.isFinite(ray.direction[axis]) or !std.math.isFinite(sphere.center[axis])) return null;
    const ox = ray.origin[0] - sphere.center[0];
    const oy = ray.origin[1] - sphere.center[1];
    const oz = ray.origin[2] - sphere.center[2];
    const a = dot3(ray.direction, ray.direction);
    if (a <= 1e-16) return null;
    const half_b = ox * ray.direction[0] + oy * ray.direction[1] + oz * ray.direction[2];
    const c = ox * ox + oy * oy + oz * oz - sphere.radius * sphere.radius;
    const discriminant = half_b * half_b - a * c;
    if (discriminant < 0) return null;
    const root = @sqrt(discriminant);
    var t = (-half_b - root) / a;
    if (t < 0) t = (-half_b + root) / a;
    return if (t >= 0 and t <= max_t) t else null;
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// Test helper: counts never-used slots in a hash map's metadata (neither live entries nor tombstones).
fn freeSlotCount(map: anytype) usize {
    const metadata = map.metadata orelse return 0;
    var free: usize = 0;
    for (metadata[0..map.capacity()]) |slot| {
        if (slot.isFree()) free += 1;
    }
    return free;
}

test "spatial hash churn keeps free slots in its cell and item indexes" {
    var index = try SpatialHash2D.init(std.testing.allocator, 1, 16);
    defer index.deinit();
    // A few items keep their places, so neither map ever becomes empty.
    for (0..4) |i| {
        const y: f32 = @floatFromInt(-10 - @as(i32, @intCast(i)) * 4);
        try index.insert(1_000 + i, .{ .min = .{ 0.25, y }, .max = .{ 0.75, y + 0.5 } });
    }
    // A moving item enters a new cell on every update, and short-lived items get fresh IDs. Both keys are never
    // reused, so each update removes a cell and an item for good.
    for (0..4_000) |step| {
        const x: f32 = @floatFromInt(step);
        try index.insert(1, .{ .min = .{ x + 0.25, 0.25 }, .max = .{ x + 0.75, 0.75 } });
        try index.insert(10_000 + step, .{ .min = .{ x + 0.25, 3.25 }, .max = .{ x + 0.75, 3.75 } });
        try std.testing.expect(index.remove(10_000 + step));
    }
    try std.testing.expectEqual(@as(usize, 5), index.count());
    var found: std.ArrayList(u64) = .empty;
    defer found.deinit(std.testing.allocator);
    try index.query(.{ .min = .{ 3_999.1, 0.1 }, .max = .{ 3_999.9, 0.9 } }, &found);
    try std.testing.expectEqualSlices(u64, &.{1}, found.items);
    // Tombstones must not take over the free slots, or every lookup of an empty cell (most cells a query visits)
    // and of an unknown ID probes the whole table. Tombstones are purged before inserts once they reach half of the
    // slots without a live entry, so at least about a quarter of those slots stays free.
    inline for (.{ &index.cells, &index.items }) |map| {
        try std.testing.expect(freeSlotCount(map) * 4 >= map.capacity() - map.count());
    }
}
