//! Spatial query descriptors, filters, and zero-allocation result types.

const engine = @import("engine");
const components = @import("../components.zig");

/// Filter applied to spatial queries (`raycast`, `raycastAll`, `shapeCast`, `overlapSphere`, etc.).
pub const QueryFilter = struct {
    /// Optional body entity ignored by the query (e.g., the casting player/projectile).
    exclude_entity: ?engine.EntityHandle = null,
    /// Optional specific collider entity ignored by the query.
    exclude_collider: ?engine.EntityHandle = null,
    /// Bitmask of collision layers eligible to match.
    layers: u32 = 0xFFFF_FFFF,
    /// When false, colliders marked `Sensor` are ignored by the query.
    include_sensors: bool = false,
    /// When false, dynamic bodies are ignored by the query.
    include_dynamic: bool = true,
    /// When false, static bodies are ignored by the query.
    include_static: bool = true,
    /// When false, kinematic bodies are ignored by the query.
    include_kinematic: bool = true,
    /// Optional custom predicate `(ctx, body_entity, collider_entity) -> bool` to accept hits.
    predicate: ?*const fn (?*anyopaque, engine.EntityHandle, engine.EntityHandle) bool = null,
    predicate_ctx: ?*anyopaque = null,
};

/// Parameters for a world-space raycast query against physics colliders.
pub const RaycastDesc = struct {
    origin: [3]f32,
    direction: [3]f32,
    max_distance: f32,
    filter: QueryFilter = .{},
};

/// Closest or individual hit returned by raycast queries.
pub const RaycastHit = struct {
    entity: engine.EntityHandle,
    collider_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    distance: f32,
    point: [3]f32,
    normal: [3]f32,
};

/// Summary returned by `raycastAll` using a caller-provided hit buffer.
pub const RaycastAllResult = struct {
    /// Number of hits written into the caller slice.
    count: usize,
    /// True when the backend found more hits than fit into the caller slice.
    truncated: bool,
};

/// Parameters for a swept shape cast query.
pub const ShapeCastDesc = struct {
    shape: components.ColliderShape,
    origin: [3]f32,
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    direction: [3]f32,
    max_distance: f32,
    filter: QueryFilter = .{},
};

/// Hit returned by a swept shape cast query.
pub const ShapeCastHit = struct {
    entity: engine.EntityHandle,
    collider_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    distance: f32,
    point: [3]f32,
    normal: [3]f32,
};

/// Summary returned by `shapeCastAll` using a caller-provided hit buffer.
pub const ShapeCastAllResult = struct {
    /// Number of hits written into the caller slice.
    count: usize,
    /// True when the backend found more hits than fit into the caller slice.
    truncated: bool,
};

/// Individual body/collider hit written by volumetric overlap queries.
pub const OverlapHit = struct {
    entity: engine.EntityHandle,
    collider_entity: engine.EntityHandle = engine.EntityHandle.invalid,
};

/// Parameters for an arbitrary-shape volumetric overlap query (`overlapShape`).
pub const OverlapShapeDesc = struct {
    shape: components.ColliderShape,
    position: [3]f32,
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
    filter: QueryFilter = .{},
};

/// Closest-point query hit against a collider surface.
pub const ClosestPointResult = struct {
    entity: engine.EntityHandle,
    collider_entity: engine.EntityHandle = engine.EntityHandle.invalid,
    point: [3]f32,
    normal: [3]f32,
    distance: f32,
    is_inside: bool = false,
};

/// World-space position and orientation for standalone shape queries (`intersects`).
pub const ShapeTransform = struct {
    position: [3]f32 = .{ 0, 0, 0 },
    rotation: [4]f32 = .{ 0, 0, 0, 1 },
};

/// Summary returned by volumetric overlap queries using a caller-provided hit buffer.
pub const OverlapResult = struct {
    /// Number of overlapping hits written into the caller slice.
    count: usize,
    /// True when more colliders overlapped than fit into the caller slice.
    truncated: bool,
};
