//! Backend-neutral navigation mesh assets, queries, and provider contract.

const std = @import("std");

/// Three-component world-space position or direction in meters.
pub const Vec3 = [3]f32;
/// Stable identity assigned to a navigation backend implementation.
pub const BackendId = u128;
/// Runtime handle for one loaded navigation mesh.
pub const MeshHandle = struct { id: u64 = 0, generation: u32 = 0 };
/// Runtime handle for one dynamic navigation obstacle.
pub const ObstacleHandle = struct { id: u64 = 0, generation: u32 = 0 };

/// Physical dimensions and walkability limits shared by bake and query operations.
pub const AgentProfile = struct {
    /// Agent radius in meters.
    radius_m: f32 = 0.35,
    /// Full standing height in meters.
    height_m: f32 = 1.8,
    /// Maximum climbable step in meters.
    max_climb_m: f32 = 0.4,
    /// Maximum walkable ground angle in degrees.
    max_slope_degrees: f32 = 45.0,

    /// Rejects non-finite, non-positive, or out-of-range dimensions.
    pub fn validate(self: AgentProfile) !void {
        if (!std.math.isFinite(self.radius_m) or self.radius_m <= 0 or
            !std.math.isFinite(self.height_m) or self.height_m <= 0 or
            !std.math.isFinite(self.max_climb_m) or self.max_climb_m < 0 or
            !std.math.isFinite(self.max_slope_degrees) or self.max_slope_degrees < 0 or self.max_slope_degrees >= 90)
        {
            return error.InvalidAgentProfile;
        }
    }
};

/// Polygon inclusion, exclusion, and bounded-search settings for navigation queries.
pub const QueryFilter = struct {
    include_flags: u16 = 0xffff,
    exclude_flags: u16 = 0,
    /// Optional Recast area traversal costs indexed by area id; null keeps provider defaults.
    area_costs: ?[64]f32 = null,
    /// Maximum polygon nodes visited by one route query.
    max_nodes: u32 = 2048,
};

/// Result of projecting a world-space position to the nearest walkable polygon.
pub const ProjectionResult = struct {
    found: bool = false,
    position: Vec3 = .{ 0, 0, 0 },
};

/// Completeness of a route returned by a navigation provider.
pub const PathStatus = enum { complete, partial, unreachable_path };

/// Kind of point returned by a route query.
pub const WaypointKind = enum { walk, off_mesh_connection };

/// Walk point or game-owned transition point on a route.
pub const PathWaypoint = struct {
    /// World-space location on or adjacent to the route.
    position: Vec3,
    /// Off-mesh markers pause agent steering until game logic completes the action.
    kind: WaypointKind = .walk,
    /// User identifier authored on an off-mesh connection; zero for walk points.
    user_id: u32 = 0,
};

/// One edge of a loaded navmesh for caller-owned debug visualization buffers.
pub const DebugLineSegment = struct {
    /// First world-space endpoint in meters.
    start: Vec3,
    /// Second world-space endpoint in meters.
    end: Vec3,
};

/// Bounded navmesh debug extraction result. `complete` is false when the buffer filled first.
pub const DebugGeometryResult = struct {
    /// Number of line segments written, never greater than the caller's buffer length.
    lines_written: usize = 0,
    /// Whether every debug line for the loaded mesh fit in the supplied buffer.
    complete: bool = true,
};

/// Bounded straight-path output. `waypoints_written` never exceeds the caller's output slice.
pub const PathResult = struct {
    status: PathStatus,
    waypoints_written: usize = 0,
    corridor_polygons: usize = 0,
    mesh_revision: u64 = 0,
};

/// Axis-aligned or rotated dynamic obstacle passed to a provider that supports obstacle updates.
pub const ObstacleShape = union(enum) {
    cylinder: struct { center: Vec3, radius_m: f32, height_m: f32 },
    box: struct { center: Vec3, half_extents: Vec3, rotation_y_radians: f32 = 0 },
};

/// Borrowed backend payload and fingerprints used to validate cooked navigation assets.
pub const MeshAssetView = struct {
    backend_id: BackendId,
    backend_version: u32,
    agent_profile: AgentProfile,
    source_fingerprint: u128,
    settings_fingerprint: u128,
    payload: []const u8,
};

/// Current portable envelope version for cooked navigation assets. Other versions are rejected.
pub const cooked_asset_version: u32 = 1;
/// Maximum accepted encoded or decoded navigation asset size.
pub const max_cooked_asset_bytes: usize = 512 * 1024 * 1024;
const cooked_magic = "ZENGYNAV";
const checksum_size = @sizeOf(u64);

/// Owned navigation asset decoded from its versioned portable envelope.
pub const CookedMeshAsset = struct {
    allocator: std.mem.Allocator,
    backend_id: BackendId,
    backend_version: u32,
    agent_profile: AgentProfile,
    source_fingerprint: u128,
    settings_fingerprint: u128,
    payload: []u8,

    /// Releases the decoded backend payload.
    pub fn deinit(self: *CookedMeshAsset) void {
        self.allocator.free(self.payload);
        self.* = undefined;
    }

    /// Returns a borrowed view valid until this asset is deinitialized.
    pub fn view(self: *const CookedMeshAsset) MeshAssetView {
        return .{
            .backend_id = self.backend_id,
            .backend_version = self.backend_version,
            .agent_profile = self.agent_profile,
            .source_fingerprint = self.source_fingerprint,
            .settings_fingerprint = self.settings_fingerprint,
            .payload = self.payload,
        };
    }
};

/// Encodes provider data with source/settings fingerprints and a corruption checksum.
pub fn encodeCookedMesh(allocator: std.mem.Allocator, asset: MeshAssetView) ![]u8 {
    if (asset.backend_id == 0 or asset.backend_version == 0 or asset.source_fingerprint == 0 or asset.settings_fingerprint == 0) return error.InvalidCookedMeshMetadata;
    try asset.agent_profile.validate();
    if (asset.payload.len > max_cooked_asset_bytes) return error.CookedMeshSizeLimitExceeded;
    var bytes: std.ArrayList(u8) = .empty;
    errdefer bytes.deinit(allocator);
    try append(allocator, &bytes, cooked_magic);
    try appendInt(allocator, &bytes, cooked_asset_version);
    try appendInt(allocator, &bytes, asset.backend_id);
    try appendInt(allocator, &bytes, asset.backend_version);
    try appendFloat(allocator, &bytes, asset.agent_profile.radius_m);
    try appendFloat(allocator, &bytes, asset.agent_profile.height_m);
    try appendFloat(allocator, &bytes, asset.agent_profile.max_climb_m);
    try appendFloat(allocator, &bytes, asset.agent_profile.max_slope_degrees);
    try appendInt(allocator, &bytes, asset.source_fingerprint);
    try appendInt(allocator, &bytes, asset.settings_fingerprint);
    try appendInt(allocator, &bytes, @as(u64, @intCast(asset.payload.len)));
    try append(allocator, &bytes, asset.payload);
    try appendInt(allocator, &bytes, checksum(bytes.items));
    return bytes.toOwnedSlice(allocator);
}

/// Decodes a cooked mesh and optionally verifies the backend identity expected by the caller.
pub fn decodeCookedMesh(allocator: std.mem.Allocator, bytes: []const u8, expected_backend: ?BackendId) !CookedMeshAsset {
    if (bytes.len > max_cooked_asset_bytes or bytes.len < cooked_magic.len + 4 + 16 + 4 + 16 + 16 + 16 + 8 + checksum_size) return error.CookedMeshSizeLimitExceeded;
    if (!std.mem.eql(u8, bytes[0..cooked_magic.len], cooked_magic)) return error.InvalidCookedMeshHeader;
    if (checksum(bytes[0 .. bytes.len - checksum_size]) != readChecksum(bytes)) return error.CookedMeshChecksumMismatch;
    var reader = Reader{ .data = bytes[0 .. bytes.len - checksum_size], .cursor = cooked_magic.len };
    if (try reader.readInt(u32) != cooked_asset_version) return error.UnsupportedCookedMeshVersion;
    const backend_id = try reader.readInt(BackendId);
    const backend_version = try reader.readInt(u32);
    const agent_profile = AgentProfile{
        .radius_m = try reader.readFloat(),
        .height_m = try reader.readFloat(),
        .max_climb_m = try reader.readFloat(),
        .max_slope_degrees = try reader.readFloat(),
    };
    try agent_profile.validate();
    const source_fingerprint = try reader.readInt(u128);
    const settings_fingerprint = try reader.readInt(u128);
    if (backend_id == 0 or backend_version == 0 or source_fingerprint == 0 or settings_fingerprint == 0) return error.InvalidCookedMeshMetadata;
    if (expected_backend) |expected| if (backend_id != expected) return error.UnsupportedNavigationBackend;
    const payload_len_u64 = try reader.readInt(u64);
    const payload_len = std.math.cast(usize, payload_len_u64) orelse return error.CookedMeshSizeLimitExceeded;
    if (payload_len > max_cooked_asset_bytes or reader.cursor > reader.data.len or reader.data.len - reader.cursor != payload_len) return error.InvalidCookedMeshLength;
    const payload = try allocator.dupe(u8, reader.data[reader.cursor .. reader.cursor + payload_len]);
    return .{
        .allocator = allocator,
        .backend_id = backend_id,
        .backend_version = backend_version,
        .agent_profile = agent_profile,
        .source_fingerprint = source_fingerprint,
        .settings_fingerprint = settings_fingerprint,
        .payload = payload,
    };
}

/// Backend vtable for loading cooked meshes and executing bounded spatial/path queries.
pub const NavigationVTable = struct {
    backend_id: BackendId,
    backend_version: u32,
    load_mesh: *const fn (*anyopaque, std.mem.Allocator, MeshAssetView) anyerror!MeshHandle,
    unload_mesh: *const fn (*anyopaque, MeshHandle) void,
    project_point: *const fn (*anyopaque, MeshHandle, Vec3, Vec3, AgentProfile, QueryFilter) anyerror!ProjectionResult,
    find_path: *const fn (*anyopaque, MeshHandle, Vec3, Vec3, AgentProfile, QueryFilter, []PathWaypoint) anyerror!PathResult,
    mesh_revision: *const fn (*anyopaque, MeshHandle) ?u64,
    add_obstacle: ?*const fn (*anyopaque, MeshHandle, ObstacleShape) anyerror!ObstacleHandle = null,
    remove_obstacle: ?*const fn (*anyopaque, MeshHandle, ObstacleHandle) anyerror!void = null,
    /// Optional bounded extraction of resident navmesh polygon edges for debug views.
    debug_mesh_edges: ?*const fn (*anyopaque, MeshHandle, []DebugLineSegment) anyerror!DebugGeometryResult = null,
};

/// Borrowed navigation capability. Its provider owns context and all loaded mesh state.
pub const NavigationService = struct {
    context: *anyopaque,
    vtable: *const NavigationVTable,

    /// Loads an asset whose encoded backend identity matches this provider.
    /// The provider must copy or otherwise retain any borrowed payload before returning.
    pub fn loadMesh(self: NavigationService, allocator: std.mem.Allocator, encoded_asset: []const u8) !MeshHandle {
        var asset = try decodeCookedMesh(allocator, encoded_asset, self.vtable.backend_id);
        defer asset.deinit();
        if (asset.backend_version != self.vtable.backend_version) return error.UnsupportedNavigationBackendVersion;
        const handle = try self.vtable.load_mesh(self.context, allocator, asset.view());
        if (handle.id == 0 or handle.generation == 0) {
            self.vtable.unload_mesh(self.context, handle);
            return error.InvalidNavigationMeshHandle;
        }
        return handle;
    }

    /// Releases a previously loaded mesh handle; stale handles are provider-defined no-ops.
    pub fn unloadMesh(self: NavigationService, mesh: MeshHandle) void {
        if (!isValidMesh(mesh)) return;
        self.vtable.unload_mesh(self.context, mesh);
    }

    /// Projects `position` onto the nearest walkable polygon within `extents`.
    pub fn projectPoint(self: NavigationService, mesh: MeshHandle, position: Vec3, extents: Vec3, profile: AgentProfile, filter: QueryFilter) !ProjectionResult {
        if (!isValidMesh(mesh)) return error.InvalidNavigationMeshHandle;
        try profile.validate();
        try validateVec(position);
        try validatePositiveExtents(extents);
        try validateFilter(filter);
        const result = try self.vtable.project_point(self.context, mesh, position, extents, profile, filter);
        if (result.found) try validateVec(result.position);
        return result;
    }

    /// Writes a bounded straight path; partial routes remain usable and distinguishable from failures.
    pub fn findPath(self: NavigationService, mesh: MeshHandle, start: Vec3, goal: Vec3, profile: AgentProfile, filter: QueryFilter, output: []PathWaypoint) !PathResult {
        if (!isValidMesh(mesh)) return error.InvalidNavigationMeshHandle;
        try profile.validate();
        try validateVec(start);
        try validateVec(goal);
        try validateFilter(filter);
        if (output.len == 0) return error.InvalidNavigationQuery;
        const result = try self.vtable.find_path(self.context, mesh, start, goal, profile, filter, output);
        if (result.waypoints_written > output.len) return error.InvalidNavigationProviderResult;
        for (output[0..result.waypoints_written]) |waypoint| try validateVec(waypoint.position);
        if (result.status == .unreachable_path and result.waypoints_written != 0) return error.InvalidNavigationProviderResult;
        return result;
    }

    /// Returns the current revision, or null when the mesh handle has become stale.
    pub fn meshRevision(self: NavigationService, mesh: MeshHandle) ?u64 {
        if (!isValidMesh(mesh)) return null;
        return self.vtable.mesh_revision(self.context, mesh);
    }

    /// Adds an obstacle when supported and returns an opaque provider-owned handle.
    pub fn addObstacle(self: NavigationService, mesh: MeshHandle, shape: ObstacleShape) !ObstacleHandle {
        if (!isValidMesh(mesh)) return error.InvalidNavigationMeshHandle;
        const add = self.vtable.add_obstacle orelse return error.UnsupportedNavigationCapability;
        const obstacle = try add(self.context, mesh, shape);
        if (obstacle.id == 0 or obstacle.generation == 0) return error.InvalidNavigationObstacleHandle;
        return obstacle;
    }

    /// Removes an obstacle and invalidates any path whose mesh revision changed.
    pub fn removeObstacle(self: NavigationService, mesh: MeshHandle, obstacle: ObstacleHandle) !void {
        if (!isValidMesh(mesh) or obstacle.id == 0 or obstacle.generation == 0) return error.InvalidNavigationObstacleHandle;
        const remove = self.vtable.remove_obstacle orelse return error.UnsupportedNavigationCapability;
        try remove(self.context, mesh, obstacle);
    }

    /// Copies resident navmesh edges into caller-owned debug storage when the provider supports it.
    /// This is an explicit diagnostic query and is never run by the navigation agent system.
    pub fn writeMeshDebugEdges(self: NavigationService, mesh: MeshHandle, output: []DebugLineSegment) !DebugGeometryResult {
        if (!isValidMesh(mesh)) return error.InvalidNavigationMeshHandle;
        const extract = self.vtable.debug_mesh_edges orelse return error.UnsupportedNavigationCapability;
        const result = try extract(self.context, mesh, output);
        if (result.lines_written > output.len) return error.InvalidNavigationProviderResult;
        for (output[0..result.lines_written]) |line| {
            try validateVec(line.start);
            try validateVec(line.end);
        }
        return result;
    }
};

/// Resource form used by scheduled navigation systems to reach a registered provider.
///
/// It borrows the provider context; remove it before destroying the provider.
pub const NavigationServiceResource = struct {
    service: NavigationService,
};

/// Computes a stable 128-bit fingerprint for source geometry or other canonical bytes.
pub fn fingerprint(bytes: []const u8) u128 {
    const high = std.hash.Wyhash.hash(0xa4093822299f31d0, bytes);
    const low = std.hash.Wyhash.hash(0x082efa98ec4e6c89, bytes);
    const result = (@as(u128, high) << 64) | low;
    return if (result == 0) 1 else result;
}

fn isValidMesh(mesh: MeshHandle) bool {
    return mesh.id != 0 and mesh.generation != 0;
}

fn validateVec(value: Vec3) !void {
    for (value) |component| if (!std.math.isFinite(component)) return error.InvalidNavigationQuery;
}

fn validatePositiveExtents(extents: Vec3) !void {
    try validateVec(extents);
    for (extents) |component| if (component <= 0) return error.InvalidNavigationQuery;
}

fn validateFilter(filter: QueryFilter) !void {
    if (filter.max_nodes == 0) return error.InvalidNavigationQuery;
    if (filter.area_costs) |costs| for (costs) |cost| {
        if (!std.math.isFinite(cost) or cost <= 0) return error.InvalidNavigationQuery;
    };
}

fn checksum(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0x243f6a8885a308d3, bytes);
}

fn readChecksum(bytes: []const u8) u64 {
    return std.mem.readInt(u64, bytes[bytes.len - checksum_size ..][0..checksum_size], .little);
}

fn append(allocator: std.mem.Allocator, list: *std.ArrayList(u8), bytes: []const u8) !void {
    if (list.items.len > max_cooked_asset_bytes or bytes.len > max_cooked_asset_bytes - list.items.len) return error.CookedMeshSizeLimitExceeded;
    try list.appendSlice(allocator, bytes);
}

fn appendInt(allocator: std.mem.Allocator, list: *std.ArrayList(u8), value: anytype) !void {
    const T = @TypeOf(value);
    var encoded: [@sizeOf(T)]u8 = undefined;
    std.mem.writeInt(T, &encoded, value, .little);
    try append(allocator, list, &encoded);
}

fn appendFloat(allocator: std.mem.Allocator, list: *std.ArrayList(u8), value: f32) !void {
    try appendInt(allocator, list, @as(u32, @bitCast(value)));
}

const Reader = struct {
    data: []const u8,
    cursor: usize,

    fn readInt(self: *Reader, comptime T: type) !T {
        if (self.cursor > self.data.len or self.data.len - self.cursor < @sizeOf(T)) return error.CookedMeshTruncated;
        const value = std.mem.readInt(T, self.data[self.cursor..][0..@sizeOf(T)], .little);
        self.cursor += @sizeOf(T);
        return value;
    }

    fn readFloat(self: *Reader) !f32 {
        return @bitCast(try self.readInt(u32));
    }
};

test "cooked navmesh envelope roundtrips metadata and rejects old or corrupt formats" {
    const testing = std.testing;
    const encoded = try encodeCookedMesh(testing.allocator, .{
        .backend_id = 0x123,
        .backend_version = 2,
        .agent_profile = .{},
        .source_fingerprint = 0x456,
        .settings_fingerprint = 0x789,
        .payload = "detour-tile-bytes",
    });
    defer testing.allocator.free(encoded);

    var decoded = try decodeCookedMesh(testing.allocator, encoded, 0x123);
    defer decoded.deinit();
    try testing.expectEqual(@as(BackendId, 0x123), decoded.backend_id);
    try testing.expectEqual(@as(u128, 0x456), decoded.source_fingerprint);
    try testing.expectEqual(@as(u128, 0x789), decoded.settings_fingerprint);
    try testing.expectEqualStrings("detour-tile-bytes", decoded.payload);
    try testing.expectError(error.UnsupportedNavigationBackend, decodeCookedMesh(testing.allocator, encoded, 0x321));

    const corrupt = try testing.allocator.dupe(u8, encoded);
    defer testing.allocator.free(corrupt);
    corrupt[corrupt.len - 9] ^= 0x40;
    try testing.expectError(error.CookedMeshChecksumMismatch, decodeCookedMesh(testing.allocator, corrupt, null));

    const old_version = try testing.allocator.dupe(u8, encoded);
    defer testing.allocator.free(old_version);
    std.mem.writeInt(u32, old_version[8..12], cooked_asset_version + 1, .little);
    std.mem.writeInt(u64, old_version[old_version.len - checksum_size ..][0..checksum_size], checksum(old_version[0 .. old_version.len - checksum_size]), .little);
    try testing.expectError(error.UnsupportedCookedMeshVersion, decodeCookedMesh(testing.allocator, old_version, null));
}

test "agent profiles and query inputs reject invalid numbers and bounds" {
    const testing = std.testing;
    try testing.expectError(error.InvalidAgentProfile, (AgentProfile{ .radius_m = std.math.nan(f32) }).validate());
    try testing.expectError(error.InvalidAgentProfile, (AgentProfile{ .max_slope_degrees = 90 }).validate());
    try testing.expectError(error.InvalidNavigationQuery, validatePositiveExtents(.{ 1, 0, 1 }));
    try testing.expect(fingerprint("") != 0);
}
