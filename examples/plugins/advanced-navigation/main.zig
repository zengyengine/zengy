//! Headless advanced navigation plugin contract: deterministic obstacle routing for many agents.

const std = @import("std");
const engine = @import("engine");

/// Width and height of the fixed-capacity navigation grid used by this example.
pub const GRID_SIDE: usize = 16;
/// Maximum number of cells represented by a navigation grid.
pub const CELL_COUNT: usize = GRID_SIDE * GRID_SIDE;

/// Integer cell coordinate in the navigation grid.
pub const Cell = struct { x: u8, y: u8 };

/// Obstacle map shared by all agents in the navigation world.
pub const NavigationGrid = struct {
    blocked: [CELL_COUNT]bool = @splat(false),
    revision: u64 = 0,

    /// Marks a cell blocked or traversable, returning false for out-of-bounds coordinates.
    pub fn setBlocked(self: *NavigationGrid, cell: Cell, value: bool) bool {
        const index = cellIndex(cell) orelse return false;
        if (self.blocked[index] != value) self.revision +%= 1;
        self.blocked[index] = value;
        return true;
    }
};

/// Per-agent route state. The route is fixed-capacity and deterministic.
pub const NavigationAgent = struct {
    position: Cell = .{ .x = 0, .y = 0 },
    goal: Cell = .{ .x = 0, .y = 0 },
    path: [CELL_COUNT]Cell = undefined,
    path_len: u16 = 0,
    path_cursor: u16 = 0,
    route_failed: bool = false,
    route_calculated: bool = false,
    planned_goal: Cell = .{ .x = 0, .y = 0 },
    planned_grid_revision: u64 = 0,
};

/// Registers the obstacle map, agent component, and fixed-update pathing system.
pub const AdvancedNavigationPlugin = struct {
    /// Stable plugin identity.
    pub const id = "examples.plugins.advanced_navigation";

    /// Installs the example's reusable navigation contracts.
    pub fn build(app: *engine.App) !void {
        _ = try app.registerComponent(NavigationAgent);
        try app.resources.insert(NavigationGrid, .{});
        try app.addSystem(.{
            .name = "examples.advanced_navigation.step_agents",
            .stage = .fixed_update,
            .reads = engine.access.resources(.{NavigationGrid}),
            .writes = engine.access.components(.{NavigationAgent}),
            .run = stepAgents,
        });
    }
};

/// Finds a shortest route using breadth-first search and a stable left/right/up/down neighbor order.
/// The output omits `start` and includes `goal`; null indicates invalid or unreachable endpoints.
pub fn findPath(grid: *const NavigationGrid, start: Cell, goal: Cell, output: *[CELL_COUNT]Cell) ?u16 {
    const start_index = cellIndex(start) orelse return null;
    const goal_index = cellIndex(goal) orelse return null;
    if (grid.blocked[start_index] or grid.blocked[goal_index]) return null;

    var queue: [CELL_COUNT]u16 = undefined;
    var parent: [CELL_COUNT]?u16 = @splat(null);
    var head: usize = 0;
    var tail: usize = 0;
    queue[tail] = @intCast(start_index);
    tail += 1;
    parent[start_index] = @intCast(start_index);

    const directions = [_]struct { x: i8, y: i8 }{
        .{ .x = -1, .y = 0 },
        .{ .x = 1, .y = 0 },
        .{ .x = 0, .y = -1 },
        .{ .x = 0, .y = 1 },
    };

    while (head < tail and parent[goal_index] == null) : (head += 1) {
        const current_index = queue[head];
        const current = cellFromIndex(current_index);
        for (directions) |direction| {
            const x = @as(i16, current.x) + direction.x;
            const y = @as(i16, current.y) + direction.y;
            if (x < 0 or y < 0 or x >= @as(i16, GRID_SIDE) or y >= @as(i16, GRID_SIDE)) continue;
            const next = Cell{ .x = @intCast(x), .y = @intCast(y) };
            const next_index = cellIndex(next).?;
            if (grid.blocked[next_index] or parent[next_index] != null) continue;
            parent[next_index] = current_index;
            queue[tail] = @intCast(next_index);
            tail += 1;
        }
    }

    if (parent[goal_index] == null) return null;
    var reversed: [CELL_COUNT]Cell = undefined;
    var reversed_len: usize = 0;
    var cursor: u16 = @intCast(goal_index);
    while (cursor != @as(u16, @intCast(start_index))) {
        reversed[reversed_len] = cellFromIndex(cursor);
        reversed_len += 1;
        cursor = parent[cursor].?;
    }
    for (0..reversed_len) |i| output[i] = reversed[reversed_len - i - 1];
    return @intCast(reversed_len);
}

fn cellIndex(cell: Cell) ?usize {
    if (@as(usize, cell.x) >= GRID_SIDE or @as(usize, cell.y) >= GRID_SIDE) return null;
    return @as(usize, cell.y) * GRID_SIDE + cell.x;
}

fn cellFromIndex(index: u16) Cell {
    const wide_index: usize = index;
    return .{ .x = @intCast(wide_index % GRID_SIDE), .y = @intCast(wide_index / GRID_SIDE) };
}

fn stepAgents(ctx: *engine.SystemContext) !void {
    const grid = ctx.resources.get(NavigationGrid) orelse return error.NavigationGridMissing;
    var query = try ctx.query(.{ .write = .{NavigationAgent} });
    defer query.deinit();
    while (query.next()) |row| {
        const agent = row.write(NavigationAgent);
        if (!agent.route_calculated or
            !std.meta.eql(agent.planned_goal, agent.goal) or
            agent.planned_grid_revision != grid.revision)
        {
            agent.path_len = 0;
            agent.path_cursor = 0;
            agent.route_failed = false;
            agent.route_calculated = true;
            agent.planned_goal = agent.goal;
            agent.planned_grid_revision = grid.revision;
            if (findPath(grid, agent.position, agent.goal, &agent.path)) |length| {
                agent.path_len = length;
            } else {
                agent.route_failed = true;
            }
        }
        if (agent.path_cursor < agent.path_len) {
            agent.position = agent.path[agent.path_cursor];
            agent.path_cursor += 1;
        }
    }
}

/// Runs a many-agent pathing sample through the normal headless App lifecycle.
pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    var app = engine.App.init(gpa.allocator(), .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(AdvancedNavigationPlugin);
    try app.initialize();

    const grid = app.resources.get(NavigationGrid).?;
    for (2..14) |y| _ = grid.setBlocked(.{ .x = 7, .y = @intCast(y) }, true);
    _ = grid.setBlocked(.{ .x = 7, .y = 8 }, false);

    for (0..128) |i| {
        const entity = try app.world.spawn();
        try app.world.set(entity, NavigationAgent, .{
            .position = .{ .x = 1, .y = @intCast(i % GRID_SIDE) },
            .goal = .{ .x = 14, .y = @intCast((i * 3) % GRID_SIDE) },
        });
    }
    for (0..24) |_| try app.tickFixed();
    std.debug.print("Advanced navigation stepped 128 agents along deterministic obstacle routes.\n", .{});
}

test "advanced navigation routes around obstacles and rejects blocked destinations" {
    var grid = NavigationGrid{};
    for (0..GRID_SIDE) |y| _ = grid.setBlocked(.{ .x = 4, .y = @intCast(y) }, true);
    _ = grid.setBlocked(.{ .x = 4, .y = 6 }, false);
    var path: [CELL_COUNT]Cell = undefined;
    const length = findPath(&grid, .{ .x = 1, .y = 1 }, .{ .x = 8, .y = 1 }, &path).?;
    try std.testing.expect(length > 7);
    for (path[0..length]) |cell| try std.testing.expect(!grid.blocked[cellIndex(cell).?]);
    try std.testing.expectEqual(Cell{ .x = 8, .y = 1 }, path[length - 1]);

    _ = grid.setBlocked(.{ .x = 8, .y = 1 }, true);
    try std.testing.expect(findPath(&grid, .{ .x = 1, .y = 1 }, .{ .x = 8, .y = 1 }, &path) == null);
}

test "advanced navigation plugin advances a crowd of ECS agents" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(AdvancedNavigationPlugin);
    try app.initialize();
    const agent_count = 96;
    var entities: [agent_count]engine.EntityHandle = undefined;
    for (0..agent_count) |i| {
        entities[i] = try app.world.spawn();
        try app.world.set(entities[i], NavigationAgent, .{
            .position = .{ .x = 0, .y = @intCast(i % GRID_SIDE) },
            .goal = .{ .x = 3, .y = @intCast(i % GRID_SIDE) },
        });
    }
    for (0..4) |_| try app.tickFixed();
    for (entities) |entity| try std.testing.expectEqual(@as(u8, 3), app.world.get(entity, NavigationAgent).?.position.x);
}

test "advanced navigation recalculates when the goal changes" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(AdvancedNavigationPlugin);
    try app.initialize();

    const entity = try app.world.spawn();
    try app.world.set(entity, NavigationAgent, .{ .goal = .{ .x = 4, .y = 0 } });
    try app.tickFixed();
    try std.testing.expectEqual(@as(u8, 1), app.world.get(entity, NavigationAgent).?.position.x);

    app.world.get(entity, NavigationAgent).?.goal = .{ .x = 0, .y = 4 };
    try app.tickFixed();
    const agent = app.world.get(entity, NavigationAgent).?;
    try std.testing.expectEqual(Cell{ .x = 0, .y = 0 }, agent.position);
    try std.testing.expectEqual(Cell{ .x = 0, .y = 4 }, agent.path[agent.path_len - 1]);
}

test "advanced navigation retries failed routes after the grid changes" {
    var app = engine.App.init(std.testing.allocator, .{ .fixed_dt = 1.0, .max_frames = 0 });
    defer app.deinit();
    try app.addPlugin(AdvancedNavigationPlugin);
    try app.initialize();
    const grid = app.resources.get(NavigationGrid).?;
    for (0..GRID_SIDE) |y| _ = grid.setBlocked(.{ .x = 1, .y = @intCast(y) }, true);

    const entity = try app.world.spawn();
    try app.world.set(entity, NavigationAgent, .{
        .position = .{ .x = 0, .y = 0 },
        .goal = .{ .x = 2, .y = 0 },
    });
    try app.tickFixed();
    try std.testing.expect(app.world.get(entity, NavigationAgent).?.route_failed);

    _ = grid.setBlocked(.{ .x = 1, .y = 8 }, false);
    try app.tickFixed();
    const agent = app.world.get(entity, NavigationAgent).?;
    try std.testing.expect(!agent.route_failed);
    try std.testing.expect(agent.path_len > 0);
}
