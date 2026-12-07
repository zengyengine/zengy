//! UI surface handles, modes, generational surface registry, planar UV mapping, and 3D world-planar raycasting.

const std = @import("std");
const ui_core = @import("ui_core.zig");

/// Generational handle identifying a UI surface in `UiSurfaceRegistry`.
pub const UiSurfaceId = packed struct(u64) {
    /// Slot index in the surface registry.
    index: u32,
    /// Generational counter for ABA-safe handle validation.
    generation: u32,
};

/// Rendering and coordinate space mode for a UI surface.
pub const UiSurfaceMode = enum {
    /// Full-screen 2D overlay surface.
    screen,
    /// Surface bound to a specific camera viewport.
    camera_viewport,
    /// Offscreen render-target surface.
    offscreen,
    /// Planar 3D world-space surface.
    world_planar,
};

/// Configuration descriptor for creating a `UiSurface`.
pub const UiSurfaceConfig = struct {
    /// Coordinate and presentation mode of this surface.
    mode: UiSurfaceMode = .screen,
    /// Logical width of the surface in UI units.
    width: f32 = 1280.0,
    /// Logical height of the surface in UI units.
    height: f32 = 720.0,
    /// DPI scale factor applied to this surface.
    dpi_scale: f32 = 1.0,
    /// Whether the surface is initially active for layout, hit testing, and rendering.
    active: bool = true,
    /// Optional non-owning pointer to the `UiTree` rendered onto this surface.
    tree: ?*ui_core.UiTree = null,
    /// Backend texture identifier for offscreen or world-planar render targets (`0` if none).
    render_target_texture_id: u64 = 0,
    /// World-space center of a `world_planar` quad.
    world_origin: [3]f32 = .{ 0, 0, 0 },
    /// World-space right basis vector of a `world_planar` quad (points along +U).
    world_right: [3]f32 = .{ 1, 0, 0 },
    /// World-space up basis vector of a `world_planar` quad (points along -V, i.e. top edge).
    world_up: [3]f32 = .{ 0, 1, 0 },
    /// Physical width of a `world_planar` quad in world units.
    world_width: f32 = 1.0,
    /// Physical height of a `world_planar` quad in world units.
    world_height: f32 = 1.0,
};

/// Retained descriptor and runtime state for a UI surface.
pub const UiSurface = struct {
    /// Generational handle of this surface.
    id: UiSurfaceId,
    /// Coordinate and presentation mode of this surface.
    mode: UiSurfaceMode,
    /// Logical width of the surface in UI units.
    width: f32,
    /// Logical height of the surface in UI units.
    height: f32,
    /// DPI scale factor applied to this surface.
    dpi_scale: f32 = 1.0,
    /// Whether the surface is currently active for layout, hit testing, and rendering.
    active: bool = true,
    /// Optional non-owning pointer to the `UiTree` rendered onto this surface.
    tree: ?*ui_core.UiTree = null,
    /// Backend texture identifier for offscreen or world-planar render targets (`0` if none).
    render_target_texture_id: u64 = 0,
    /// World-space center of a `world_planar` quad.
    world_origin: [3]f32 = .{ 0, 0, 0 },
    /// World-space right basis vector of a `world_planar` quad (points along +U).
    world_right: [3]f32 = .{ 1, 0, 0 },
    /// World-space up basis vector of a `world_planar` quad (points along -V, i.e. top edge).
    world_up: [3]f32 = .{ 0, 1, 0 },
    /// Physical width of a `world_planar` quad in world units.
    world_width: f32 = 1.0,
    /// Physical height of a `world_planar` quad in world units.
    world_height: f32 = 1.0,
};

/// Result of a 3D raycast hitting a `world_planar` UI surface.
pub const PlanarRaycastHit = struct {
    /// Normalized horizontal UV coordinate in `[0, 1]` (left to right).
    u: f32,
    /// Normalized vertical UV coordinate in `[0, 1]` (top to bottom).
    v: f32,
    /// Local surface X coordinate in `[0, surface.width]`.
    local_x: f32,
    /// Local surface Y coordinate in `[0, surface.height]`.
    local_y: f32,
    /// Euclidean distance from `ray_origin` to the intersection point along the normalized ray direction.
    distance: f32,
};

/// Internal slot storing a surface entry and its generational state.
const SurfaceSlot = struct {
    surface: UiSurface,
    generation: u32,
    alive: bool,
};

/// Generational registry managing `UiSurface` instances.
pub const UiSurfaceRegistry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(SurfaceSlot),
    free_indices: std.ArrayList(u32),

    /// Initialize an empty `UiSurfaceRegistry`.
    pub fn init(allocator: std.mem.Allocator) UiSurfaceRegistry {
        return .{
            .allocator = allocator,
            .slots = .empty,
            .free_indices = .empty,
        };
    }

    /// Release all memory owned by the registry.
    pub fn deinit(self: *UiSurfaceRegistry) void {
        self.slots.deinit(self.allocator);
        self.free_indices.deinit(self.allocator);
    }

    /// Create a new `UiSurface` with the given mode, dimensions, and DPI scale, returning its generational `UiSurfaceId`.
    pub fn create(self: *UiSurfaceRegistry, mode: UiSurfaceMode, width: f32, height: f32, dpi_scale: f32) !UiSurfaceId {
        return self.createWithConfig(.{
            .mode = mode,
            .width = width,
            .height = height,
            .dpi_scale = dpi_scale,
        });
    }

    /// Create a new `UiSurface` from a full `UiSurfaceConfig`, pre-reserving `free_indices` capacity so
    /// subsequent `destroy()` calls never allocate or fail.
    pub fn createWithConfig(self: *UiSurfaceRegistry, config: UiSurfaceConfig) !UiSurfaceId {
        // Keep free_indices able to hold every slot so destroy() can always appendAssumeCapacity.
        try self.free_indices.ensureTotalCapacity(self.allocator, self.slots.items.len + 1);
        if (self.free_indices.items.len == 0) {
            try self.slots.ensureUnusedCapacity(self.allocator, 1);
        }

        if (self.free_indices.pop()) |idx| {
            var slot = &self.slots.items[idx];
            slot.alive = true;
            const id = UiSurfaceId{ .index = idx, .generation = slot.generation };
            slot.surface = surfaceFromConfig(id, config);
            return id;
        }

        const idx: u32 = @intCast(self.slots.items.len);
        const gen: u32 = 1;
        const id = UiSurfaceId{ .index = idx, .generation = gen };
        self.slots.appendAssumeCapacity(.{
            .surface = surfaceFromConfig(id, config),
            .generation = gen,
            .alive = true,
        });
        return id;
    }

    fn surfaceFromConfig(id: UiSurfaceId, config: UiSurfaceConfig) UiSurface {
        return .{
            .id = id,
            .mode = config.mode,
            .width = config.width,
            .height = config.height,
            .dpi_scale = config.dpi_scale,
            .active = config.active,
            .tree = config.tree,
            .render_target_texture_id = config.render_target_texture_id,
            .world_origin = config.world_origin,
            .world_right = config.world_right,
            .world_up = config.world_up,
            .world_width = config.world_width,
            .world_height = config.world_height,
        };
    }

    /// Destroy the surface identified by `id`, invalidating future lookups with that handle.
    pub fn destroy(self: *UiSurfaceRegistry, id: UiSurfaceId) void {
        if (id.index >= self.slots.items.len) return;
        var slot = &self.slots.items[id.index];
        if (!slot.alive or slot.generation != id.generation) return;
        slot.alive = false;
        slot.generation +%= 1;
        if (slot.generation == 0) slot.generation = 1;
        self.free_indices.appendAssumeCapacity(id.index);
    }

    /// Resolve a `UiSurfaceId` to a mutable `UiSurface` pointer, or `null` if stale or invalid.
    pub fn resolve(self: *UiSurfaceRegistry, id: UiSurfaceId) ?*UiSurface {
        if (id.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[id.index];
        if (!slot.alive or slot.generation != id.generation) return null;
        return &slot.surface;
    }

    /// Resolve a `UiSurfaceId` to a const `UiSurface` pointer, or `null` if stale or invalid.
    pub fn resolveConst(self: *const UiSurfaceRegistry, id: UiSurfaceId) ?*const UiSurface {
        if (id.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[id.index];
        if (!slot.alive or slot.generation != id.generation) return null;
        return &slot.surface;
    }

    /// Update the logical dimensions and DPI scale of the surface identified by `id`.
    /// Returns `true` if the surface was found and updated, or `false` if `id` is invalid.
    pub fn resize(self: *UiSurfaceRegistry, id: UiSurfaceId, width: f32, height: f32, dpi_scale: f32) bool {
        const surf = self.resolve(id) orelse return false;
        surf.width = width;
        surf.height = height;
        surf.dpi_scale = dpi_scale;
        return true;
    }

    /// Intersect a 3D ray `(ray_origin, ray_dir)` with an active `world_planar` surface quad
    /// centered at `world_origin` with axes `world_right` (+U) and `world_up` (-V).
    /// Returns `null` if the surface is missing, inactive, not `world_planar`, has degenerate
    /// geometry/ray, or the ray misses or hits behind `ray_origin`.
    pub fn raycastWorldPlanar(
        self: *const UiSurfaceRegistry,
        surface_handle: UiSurfaceId,
        ray_origin: [3]f32,
        ray_dir: [3]f32,
    ) ?PlanarRaycastHit {
        const surf = self.resolveConst(surface_handle) orelse return null;
        if (!surf.active or surf.mode != .world_planar) return null;
        if (surf.world_width <= 0.0 or surf.world_height <= 0.0) return null;
        if (!std.math.isFinite(surf.world_width) or !std.math.isFinite(surf.world_height)) return null;

        const right = normalize3(surf.world_right) orelse return null;
        const up = normalize3(surf.world_up) orelse return null;
        const normal = normalize3(cross3(right, up)) orelse return null;
        const dir = normalize3(ray_dir) orelse return null;

        const denom = dot3(dir, normal);
        if (@abs(denom) <= 1e-6) return null;

        const to_plane = sub3(surf.world_origin, ray_origin);
        const t = dot3(to_plane, normal) / denom;
        if (t < 0.0 or !std.math.isFinite(t)) return null;

        const hit_point = add3(ray_origin, scale3(dir, t));
        const delta = sub3(hit_point, surf.world_origin);
        const x_world = dot3(delta, right);
        const y_world = dot3(delta, up);

        const u = (x_world / surf.world_width) + 0.5;
        const v = 0.5 - (y_world / surf.world_height);
        if (u < 0.0 or u > 1.0 or v < 0.0 or v > 1.0) return null;

        const local = mapPlanarUvToLocal(u, v, surf.width, surf.height);
        return .{
            .u = u,
            .v = v,
            .local_x = local.x,
            .local_y = local.y,
            .distance = t,
        };
    }
};

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn sub3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

fn add3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn scale3(v: [3]f32, s: f32) [3]f32 {
    return .{ v[0] * s, v[1] * s, v[2] * s };
}

fn normalize3(v: [3]f32) ?[3]f32 {
    const len_sq = dot3(v, v);
    if (len_sq <= 1e-12 or !std.math.isFinite(len_sq)) return null;
    const inv_len = 1.0 / @sqrt(len_sq);
    return scale3(v, inv_len);
}

/// Map normalized planar UV coordinates `(u, v)` in `[0, 1]` to local surface coordinates `(x, y)`.
/// Inputs outside `[0, 1]` are clamped to the surface bounds.
pub fn mapPlanarUvToLocal(u: f32, v: f32, surface_w: f32, surface_h: f32) struct { x: f32, y: f32 } {
    const cu = std.math.clamp(u, 0.0, 1.0);
    const cv = std.math.clamp(v, 0.0, 1.0);
    return .{
        .x = cu * @max(0.0, surface_w),
        .y = cv * @max(0.0, surface_h),
    };
}
