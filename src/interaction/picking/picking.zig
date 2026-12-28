//! Unified Pointer Picking & Input Focus (`official.picking`).
//!
//! Unifies mouse/touch interaction across UI, 2D, and 3D via pluggable
//! `PickingBackendVTable` providers (`engine.picking/1`) and tracks active
//! entity focus (`InputFocus`, `engine.input_focus/1`).
//!
//! Emits `PointerEnter`, `PointerLeave`, `PointerDown`, `PointerUp`, and
//! `PointerDrag` into `engine.EventBus`.

const std = @import("std");
const engine = @import("engine");
const camera = @import("camera");
const input = @import("input");
const render_3d = @import("render_3d");

/// Owner ID used when registering `official.picking` services.
pub const MODULE_OWNER_ID: u64 = 2043;
/// Capability identifier for game-owned interaction targeting.
pub const INTERACTION_CAPABILITY_ID = "engine.interaction";

/// Identifies which layer produced a picking hit.
pub const PickingBackendKind = enum(u8) {
    ui = 0,
    world_2d = 1,
    world_3d = 2,
    custom = 3,
};

/// Controls whether a hit stops the pointer or lets it reach what lies behind, in the same or a lower layer.
///
/// The pointer has one target at a time (see `PickingService.pickTop`), and only that target receives hover, focus
/// and pointer events.
pub const FocusPolicy = enum(u8) {
    /// The hit takes the pointer and hides everything behind it.
    block = 0,
    /// The hit yields to the first `block` hit behind it. It becomes the target only when nothing under the
    /// pointer blocks and no other `pass` hit is in front of it.
    pass = 1,
};

/// Tracks the currently focused and hovered entities (`engine.input_focus/1`).
pub const InputFocus = struct {
    focused_entity: ?engine.EntityHandle = null,
    hovered_entity: ?engine.EntityHandle = null,

    /// Sets focus to `entity` (or clears focus when `null`).
    pub fn setFocus(self: *InputFocus, entity: ?engine.EntityHandle) void {
        self.focused_entity = entity;
    }

    /// Clears the current entity focus.
    pub fn clearFocus(self: *InputFocus) void {
        self.focused_entity = null;
    }

    /// Returns `true` if `entity` currently holds input focus.
    pub fn isFocused(self: *const InputFocus, entity: engine.EntityHandle) bool {
        const f = self.focused_entity orelse return false;
        return f.index == entity.index and f.generation == entity.generation;
    }
};

/// ECS component enabling 3D raycast picking against a box that follows the entity.
///
/// The box uses the transform the entity renders with (`render_3d.RenderTransform`): an active
/// `PresentationTransform3D`, else `GlobalTransform3D`, else `Transform3D`. It turns, scales and shears with that
/// transform. An entity without any of them, or whose matrix is not finite, is never hit.
pub const Pickable3D = struct {
    /// Half size along each entity axis, multiplied by the entity's scale.
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    /// Box center relative to the entity, along the entity's axes and in world units (not scaled).
    offset: [3]f32 = .{ 0, 0, 0 },
    enabled: bool = true,
    focus_policy: FocusPolicy = .block,
    /// Bit field used by gameplay and editor ray queries.
    layers: u64 = 1,
};

/// Gameplay-owned interaction metadata. `prompt_id` is a stable game key, not UI text.
pub const Interactable = struct {
    prompt_id: u64 = 0,
    range: f32 = 3.0,
    priority: i32 = 0,
    layers: u64 = 1,
    enabled: bool = true,
    require_line_of_sight: bool = false,
};

/// Result of a successful target selection or confirmation. The game owns the
/// prompt text and validates the gameplay effect again when applying it.
pub const InteractionIntent = struct {
    target: engine.EntityHandle,
    prompt_id: u64,
    hit_world: [3]f32,
    distance: f32,
};

/// Optional provider hook for physics-backed visibility tests. Returning false
/// rejects the candidate; no physics package is required by picking itself. The
/// callback context is borrowed and must outlive its registration in the service.
pub const LineOfSightVTable = struct {
    ctx: ?*anyopaque = null,
    visible: *const fn (ctx: ?*anyopaque, origin: [3]f32, target: [3]f32, entity: engine.EntityHandle) bool,
};

/// Stateful bridge from pointer picks to game-owned interaction intents.
/// Hover, explicit selection and confirmation are kept as separate states.
pub const InteractionService = struct {
    hovered: ?InteractionIntent = null,
    selected: ?InteractionIntent = null,
    last_confirmed: ?InteractionIntent = null,
    origin: [3]f32 = .{ 0, 0, 0 },
    max_range: f32 = 3,
    layer_mask: u64 = std.math.maxInt(u64),
    line_of_sight: ?LineOfSightVTable = null,

    /// Replaces the optional physics/provider visibility check.
    pub fn setLineOfSight(self: *InteractionService, check: ?LineOfSightVTable) void {
        self.line_of_sight = check;
    }

    /// Updates hover from the top ray hit. UI focus, non-3D hits, blockers,
    /// out-of-range targets, disabled targets, and layer mismatches clear it.
    pub fn updateHover(self: *InteractionService, world: *engine.World, hit: ?PickHit, origin: [3]f32, max_range: f32, layer_mask: u64, ui_blocked: bool) void {
        self.origin = origin;
        self.max_range = if (std.math.isFinite(max_range)) @max(0, max_range) else 0;
        self.layer_mask = layer_mask;
        self.hovered = null;
        if (ui_blocked) {
            self.selected = null;
            return;
        }
        const candidate = hit orelse return;
        if ((candidate.backend_kind != .world_3d and candidate.backend_kind != .custom) or !world.isAlive(candidate.entity)) return;
        const target = world.getConst(candidate.entity, Interactable) orelse return;
        const pickable = world.getConst(candidate.entity, Pickable3D);
        if (!target.enabled or target.range < 0 or !std.math.isFinite(target.range)) return;
        if (target.layers & layer_mask == 0) return;
        if (pickable) |p| if (!p.enabled or p.layers & layer_mask == 0) return;
        const distance = distance3(origin, candidate.hit_world);
        if (!std.math.isFinite(distance) or distance > @min(self.max_range, target.range)) return;
        if (target.require_line_of_sight) {
            const visibility = self.line_of_sight orelse return;
            if (!visibility.visible(visibility.ctx, origin, candidate.hit_world, candidate.entity)) return;
        }
        self.hovered = .{ .target = candidate.entity, .prompt_id = target.prompt_id, .hit_world = candidate.hit_world, .distance = distance };
    }

    /// Chooses from ray or proximity candidates by interaction priority, then
    /// nearest distance, then stable entity handle. A UI block clears all candidates.
    pub fn updateHoverCandidates(self: *InteractionService, world: *engine.World, candidates: []const PickHit, origin: [3]f32, max_range: f32, layer_mask: u64, ui_blocked: bool) void {
        self.hovered = null;
        self.origin = origin;
        self.max_range = if (std.math.isFinite(max_range)) @max(0, max_range) else 0;
        self.layer_mask = layer_mask;
        if (ui_blocked) {
            self.selected = null;
            return;
        }
        var best_priority: i32 = std.math.minInt(i32);
        var best: ?InteractionIntent = null;
        for (candidates) |candidate| {
            self.updateHover(world, candidate, origin, max_range, layer_mask, false);
            const intent = self.hovered orelse continue;
            const priority = world.getConst(intent.target, Interactable).?.priority;
            if (best == null or priority > best_priority or (priority == best_priority and precedes(intent, best.?))) {
                best = intent;
                best_priority = priority;
            }
        }
        self.hovered = best;
    }

    /// Selects the currently hovered target, or clears selection when none is valid.
    pub fn selectHovered(self: *InteractionService) void {
        self.selected = self.hovered;
    }

    /// Revalidates target lifetime, layer, visibility, and current origin-to-hit range.
    /// The game must still validate authoritative range and state at impact time.
    pub fn confirm(self: *InteractionService, world: *engine.World) ?InteractionIntent {
        var intent = self.selected orelse return null;
        if (!world.isAlive(intent.target)) {
            self.selected = null;
            return null;
        }
        const target = world.getConst(intent.target, Interactable) orelse {
            self.selected = null;
            return null;
        };
        if (!target.enabled or target.range < 0 or !std.math.isFinite(target.range) or target.layers & self.layer_mask == 0) {
            self.selected = null;
            return null;
        }
        if (world.getConst(intent.target, Pickable3D)) |pickable| {
            if (!pickable.enabled or pickable.layers & self.layer_mask == 0) {
                self.selected = null;
                return null;
            }
        }
        intent.distance = distance3(self.origin, intent.hit_world);
        if (!std.math.isFinite(intent.distance) or intent.distance > @min(self.max_range, target.range)) {
            self.selected = null;
            return null;
        }
        if (target.require_line_of_sight) {
            const visibility = self.line_of_sight orelse {
                self.selected = null;
                return null;
            };
            if (!visibility.visible(visibility.ctx, self.origin, intent.hit_world, intent.target)) {
                self.selected = null;
                return null;
            }
        }
        self.last_confirmed = intent;
        return intent;
    }
};

/// ECS component enabling 2D bounds picking in viewport coordinates.
pub const Pickable2D = struct {
    center: [2]f32 = .{ 0, 0 },
    half_extents: [2]f32 = .{ 32, 32 },
    z_order: f32 = 0.0,
    enabled: bool = true,
    focus_policy: FocusPolicy = .block,
    /// When set, a bounds hit is kept only if the sampled alpha is at least `alpha_cutoff`.
    /// Null keeps the previous axis-aligned test, including fully transparent texels.
    /// Ignored when `sprite` is set.
    alpha: ?AlphaMask = null,
    /// Sprite atlas sample. When set, picking reads the sprite texel with the atlas rectangle and flip.
    sprite: ?SpriteAlpha = null,
    /// Minimum alpha, in 0..1, that counts as a hit when `alpha` or `sprite` is set.
    alpha_cutoff: f32 = 0.5,
};

/// CPU sprite image used by 2D picking. `pixels` is borrowed RGBA8 of the whole atlas.
/// `retained_alpha` is one byte per texel and stays valid after `pixels` is discarded.
/// Copy the same `uv_min`/`uv_max` the sprite draws, including swapped UVs for a flip.
/// `flip_x`/`flip_y` mirror the sample after that UV mapping.
pub const SpriteAlpha = struct {
    width: u32,
    height: u32,
    pixels: []const u8 = &.{},
    /// Alpha plane kept for picking after the source pixels leave RAM. Empty means unused.
    retained_alpha: []const u8 = &.{},
    uv_min: [2]f32 = .{ 0, 0 },
    uv_max: [2]f32 = .{ 1, 1 },
    flip_x: bool = false,
    flip_y: bool = false,
};

/// Atlas sample for a drawn sprite. `uv_min` and `uv_max` are the UVs extraction queues for drawing.
pub fn spriteAlphaFromDrawnUvs(width: u32, height: u32, pixels: []const u8, retained_alpha: []const u8, uv_min: [2]f32, uv_max: [2]f32) SpriteAlpha {
    return .{
        .width = width,
        .height = height,
        .pixels = pixels,
        .retained_alpha = retained_alpha,
        .uv_min = uv_min,
        .uv_max = uv_max,
    };
}

/// CPU alpha image used by 2D picking. `pixels` is tightly packed RGBA8 and is borrowed.
pub const AlphaMask = struct {
    width: u32,
    height: u32,
    pixels: []const u8,
};

/// Samples the alpha of `mask` at a point inside the pickable bounds. Outside the image returns 0.
pub fn samplePickAlpha(mask: AlphaMask, local_x: f32, local_y: f32, half_extents: [2]f32) f32 {
    if (mask.width == 0 or mask.height == 0 or mask.pixels.len < mask.width * mask.height * 4) return 0;
    if (half_extents[0] <= 0 or half_extents[1] <= 0) return 0;
    const u = (local_x + half_extents[0]) / (half_extents[0] * 2);
    const v = (local_y + half_extents[1]) / (half_extents[1] * 2);
    if (u < 0 or v < 0 or u > 1 or v > 1) return 0;
    const px: u32 = @min(mask.width - 1, @as(u32, @intFromFloat(u * @as(f32, @floatFromInt(mask.width)))));
    const py: u32 = @min(mask.height - 1, @as(u32, @intFromFloat(v * @as(f32, @floatFromInt(mask.height)))));
    const index = (@as(usize, py) * mask.width + px) * 4 + 3;
    return @as(f32, @floatFromInt(mask.pixels[index])) / 255.0;
}

/// Copies the alpha plane of RGBA8 `pixels` into `out`. Call this before the source texture leaves RAM.
/// `out` must hold `width * height` bytes. A short `pixels` slice leaves the remaining alpha at 0.
pub fn retainSpriteAlpha(pixels: []const u8, width: u32, height: u32, out: []u8) void {
    const count = @as(usize, width) * height;
    const n = @min(count, out.len);
    for (0..n) |i| {
        const src = i * 4 + 3;
        out[i] = if (src < pixels.len) pixels[src] else 0;
    }
}

/// Samples sprite alpha at a point inside the pickable bounds, honoring atlas UVs and flip.
/// After `pixels` is discarded, the same texel is read from `retained_alpha`. A missing sample returns 0.
pub fn sampleSpriteAlpha(sprite: SpriteAlpha, local_x: f32, local_y: f32, half_extents: [2]f32) f32 {
    if (sprite.width == 0 or sprite.height == 0) return 0;
    if (half_extents[0] <= 0 or half_extents[1] <= 0) return 0;
    var u = (local_x + half_extents[0]) / (half_extents[0] * 2);
    var v = (local_y + half_extents[1]) / (half_extents[1] * 2);
    if (u < 0 or v < 0 or u > 1 or v > 1) return 0;
    if (sprite.flip_x) u = 1 - u;
    if (sprite.flip_y) v = 1 - v;
    const atlas_u = sprite.uv_min[0] + u * (sprite.uv_max[0] - sprite.uv_min[0]);
    const atlas_v = sprite.uv_min[1] + v * (sprite.uv_max[1] - sprite.uv_min[1]);
    if (atlas_u < 0 or atlas_v < 0 or atlas_u > 1 or atlas_v > 1) return 0;
    const px: u32 = @min(sprite.width - 1, @as(u32, @intFromFloat(atlas_u * @as(f32, @floatFromInt(sprite.width)))));
    const py: u32 = @min(sprite.height - 1, @as(u32, @intFromFloat(atlas_v * @as(f32, @floatFromInt(sprite.height)))));
    const texel = @as(usize, py) * sprite.width + px;
    if (sprite.pixels.len >= (texel + 1) * 4) {
        return @as(f32, @floatFromInt(sprite.pixels[texel * 4 + 3])) / 255.0;
    }
    if (sprite.retained_alpha.len > texel) {
        return @as(f32, @floatFromInt(sprite.retained_alpha[texel])) / 255.0;
    }
    return 0;
}

/// ECS component enabling UI-layer bounds picking (`x, y, width, height`).
pub const PickableUi = struct {
    rect: [4]f32 = .{ 0, 0, 100, 32 },
    z_order: f32 = 100.0,
    enabled: bool = true,
    focus_policy: FocusPolicy = .block,
};

/// Single hit candidate produced by a `PickingBackendVTable`.
pub const PickHit = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    priority: i32 = 0,
    depth: f32 = 0.0,
    focus_policy: FocusPolicy = .block,
    hit_world: [3]f32 = .{ 0, 0, 0 },
    hit_normal: [3]f32 = .{ 0, 1, 0 },
};

/// Pointer enter event emitted when a pointer moves onto an entity.
pub const PointerEnter = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    position: [2]f32,
    hit_world: [3]f32,
    hit_normal: [3]f32,
};

/// Pointer leave event emitted when a pointer moves off an entity.
pub const PointerLeave = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    position: [2]f32,
};

/// Pointer press event emitted when the primary button is pressed on an entity.
pub const PointerDown = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    position: [2]f32,
    hit_world: [3]f32,
    hit_normal: [3]f32,
    /// 1 for a single press, 2 for a double press, and so on. A press counts as a repeat when it lands on the
    /// same entity within `PickingService.multi_click_seconds` and `multi_click_radius` of the previous press.
    click_count: u8 = 1,
};

/// Pointer release event emitted when the primary button is released.
pub const PointerUp = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    position: [2]f32,
    hit_world: [3]f32,
    hit_normal: [3]f32,
};

/// Pointer drag event emitted while holding the primary button on a pressed entity.
pub const PointerDrag = struct {
    entity: engine.EntityHandle,
    backend_kind: PickingBackendKind,
    position: [2]f32,
    delta: [2]f32,
    hit_world: [3]f32,
    hit_normal: [3]f32,
};

/// Pluggable picking backend interface.
pub const PickingBackendVTable = struct {
    id: []const u8,
    kind: PickingBackendKind,
    priority: i32 = 0,
    ctx: ?*anyopaque = null,
    hit_test: *const fn (
        ctx: ?*anyopaque,
        world: *engine.World,
        resources: *engine.ResourceRegistry,
        pointer_pos: [2]f32,
        allocator: std.mem.Allocator,
        out_hits: *std.ArrayList(PickHit),
    ) anyerror!void,
};

fn sameEntity(a: ?engine.EntityHandle, b: ?engine.EntityHandle) bool {
    if (a == null and b == null) return true;
    if (a == null or b == null) return false;
    return a.?.index == b.?.index and a.?.generation == b.?.generation;
}

fn distance3(a: [3]f32, b: [3]f32) f32 {
    const x = a[0] - b[0];
    const y = a[1] - b[1];
    const z = a[2] - b[2];
    return @sqrt(x * x + y * y + z * z);
}

fn precedes(a: InteractionIntent, b: InteractionIntent) bool {
    if (a.distance != b.distance) return a.distance < b.distance;
    if (a.target.index != b.target.index) return a.target.index < b.target.index;
    return a.target.generation < b.target.generation;
}

fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// World box as unit axes (columns), half sizes along them and a center. The axes are orthogonal unless the entity's
/// matrix shears, in which case the box is a parallelepiped.
const OrientedBox = struct {
    axes: [3][3]f32,
    half: [3]f32,
    center: [3]f32,

    /// Returns `null` when a transform value is not finite or the axes span no volume.
    fn init(world: *const engine.World, entity: engine.EntityHandle, pickable: *const Pickable3D) ?OrientedBox {
        const transform = render_3d.RenderTransform.ofEntity(world, entity) orelse return null;
        for (transform.model.m) |v| if (!std.math.isFinite(v)) return null;

        var out: OrientedBox = undefined;
        if (transform.source == .transform_3d) {
            // The component stores rotation and scale apart, so mirrored and zero scales leave the axes intact.
            var rotation = world.getConst(entity, render_3d.Transform3D).?.*;
            const scale = rotation.scale;
            rotation.scale = .{ 1, 1, 1 };
            const m = rotation.toModelMatrix().m;
            inline for (0..3) |i| {
                out.axes[i] = .{ m[i * 4], m[i * 4 + 1], m[i * 4 + 2] };
                out.half[i] = pickable.half_extents[i] * @abs(scale[i]);
            }
        } else {
            var flat: [3]bool = undefined;
            var flat_count: usize = 0;
            inline for (0..3) |i| {
                const column = transform.model.m[i * 4 ..][0..3].*;
                const scale = @sqrt(dot3(column, column));
                flat[i] = !(scale > 1e-12);
                flat_count += @intFromBool(flat[i]);
                out.half[i] = pickable.half_extents[i] * scale;
                out.axes[i] = if (flat[i]) .{ 0, 0, 0 } else .{ column[0] / scale, column[1] / scale, column[2] / scale };
            }
            completeAxes(&out.axes, flat, flat_count);
        }
        inline for (0..3) |i| {
            out.center[i] = transform.position[i] + (out.axes[0][i] * pickable.offset[0] +
                out.axes[1][i] * pickable.offset[1] + out.axes[2][i] * pickable.offset[2]);
        }
        return out;
    }

    /// Replaces the axes of zero-scaled columns with unit vectors perpendicular to the remaining ones, so a flattened
    /// box is a plane and a doubly flattened one is a segment.
    fn completeAxes(axes: *[3][3]f32, flat: [3]bool, flat_count: usize) void {
        if (flat_count == 0) return;
        if (flat_count == 3) {
            axes.* = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
            return;
        }
        var missing: usize = 0;
        while (!flat[missing]) missing += 1;
        const next = (missing + 1) % 3;
        const last = (missing + 2) % 3;
        if (flat_count == 2) {
            // Only one axis is known: take any perpendicular for the second, then finish as below.
            const known: usize = if (flat[next]) last else next;
            const k = axes[known];
            const helper: [3]f32 = if (@abs(k[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
            axes[if (known == next) last else next] = unit3(cross3(k, helper));
        }
        axes[missing] = unit3(cross3(axes[next], axes[last]));
    }

    /// Entry point of the ray, with `t` in units of `dir` and the unit axis of the hit face in world space.
    /// A ray that starts inside hits at `t = 0`.
    fn intersect(self: *const OrientedBox, origin: [3]f32, dir: [3]f32) ?RayHit {
        // Rows of the inverse axis matrix take world vectors to box coordinates without changing `t`.
        const a = self.axes;
        var rows = [3][3]f32{ cross3(a[1], a[2]), cross3(a[2], a[0]), cross3(a[0], a[1]) };
        const det = dot3(a[0], rows[0]);
        if (!(@abs(det) > 1e-6)) return null;
        for (&rows) |*row| {
            for (row) |*v| v.* /= det;
        }
        var o: [3]f32 = undefined;
        var d: [3]f32 = undefined;
        var min_b: [3]f32 = undefined;
        var max_b: [3]f32 = undefined;
        inline for (0..3) |i| {
            o[i] = dot3(rows[i], origin);
            d[i] = dot3(rows[i], dir);
            const c = dot3(rows[i], self.center);
            min_b[i] = c - self.half[i];
            max_b[i] = c + self.half[i];
        }
        const hit = intersectRayAabbNormal(o, d, min_b, max_b) orelse return null;
        // Plane normals follow the inverse transpose: the row of the hit axis.
        var normal: [3]f32 = .{ 0, 0, 0 };
        inline for (0..3) |i| {
            if (hit.normal[i] != 0) {
                const n = unit3(rows[i]);
                normal = .{ n[0] * hit.normal[i], n[1] * hit.normal[i], n[2] * hit.normal[i] };
            }
        }
        return .{ .t = hit.t, .normal = normal };
    }
};

fn unit3(v: [3]f32) [3]f32 {
    const len = @sqrt(dot3(v, v));
    return if (len > 0) .{ v[0] / len, v[1] / len, v[2] / len } else v;
}

const RayHit = struct { t: f32, normal: [3]f32 };

fn intersectRayAabbNormal(
    origin: [3]f32,
    dir: [3]f32,
    min_b: [3]f32,
    max_b: [3]f32,
) ?RayHit {
    var tmin: f32 = 0.0;
    var tmax: f32 = 1e6;
    var hit_axis: usize = 0;
    var hit_sign: f32 = -1.0;

    inline for (0..3) |i| {
        if (@abs(dir[i]) < 1e-6) {
            if (origin[i] < min_b[i] or origin[i] > max_b[i]) return null;
        } else {
            const inv = 1.0 / dir[i];
            var t1 = (min_b[i] - origin[i]) * inv;
            var t2 = (max_b[i] - origin[i]) * inv;
            var s: f32 = if (inv >= 0.0) -1.0 else 1.0;
            if (t1 > t2) {
                const tmp = t1;
                t1 = t2;
                t2 = tmp;
                s = -s;
            }
            if (t1 > tmin) {
                tmin = t1;
                hit_axis = i;
                hit_sign = s;
            }
            tmax = @min(tmax, t2);
            if (tmin > tmax) return null;
        }
    }
    var n = [3]f32{ 0, 0, 0 };
    n[hit_axis] = hit_sign;
    return .{ .t = tmin, .normal = n };
}

fn hitTestUi(
    _: ?*anyopaque,
    world: *engine.World,
    _: *engine.ResourceRegistry,
    pointer_pos: [2]f32,
    allocator: std.mem.Allocator,
    out_hits: *std.ArrayList(PickHit),
) !void {
    var q = try world.query(.{ .read = .{PickableUi} });
    defer q.deinit();
    while (q.next()) |row| {
        const ui = row.read(PickableUi);
        if (!ui.enabled) continue;
        const x0 = ui.rect[0];
        const y0 = ui.rect[1];
        const x1 = x0 + ui.rect[2];
        const y1 = y0 + ui.rect[3];
        if (pointer_pos[0] >= x0 and pointer_pos[0] <= x1 and pointer_pos[1] >= y0 and pointer_pos[1] <= y1) {
            try out_hits.append(allocator, .{
                .entity = row.entity,
                .backend_kind = .ui,
                .priority = 300,
                .depth = -ui.z_order,
                .focus_policy = ui.focus_policy,
                .hit_world = .{ pointer_pos[0], pointer_pos[1], ui.z_order },
                .hit_normal = .{ 0, 0, 1 },
            });
        }
    }
}

fn hitTest2D(
    _: ?*anyopaque,
    world: *engine.World,
    _: *engine.ResourceRegistry,
    pointer_pos: [2]f32,
    allocator: std.mem.Allocator,
    out_hits: *std.ArrayList(PickHit),
) !void {
    var q = try world.query(.{ .read = .{Pickable2D} });
    defer q.deinit();
    while (q.next()) |row| {
        const p2d = row.read(Pickable2D);
        if (!p2d.enabled) continue;
        if (@abs(pointer_pos[0] - p2d.center[0]) <= p2d.half_extents[0] and
            @abs(pointer_pos[1] - p2d.center[1]) <= p2d.half_extents[1])
        {
            const local_x = pointer_pos[0] - p2d.center[0];
            const local_y = pointer_pos[1] - p2d.center[1];
            if (p2d.sprite) |sprite| {
                if (sampleSpriteAlpha(sprite, local_x, local_y, p2d.half_extents) < p2d.alpha_cutoff) continue;
            } else if (p2d.alpha) |mask| {
                const alpha = samplePickAlpha(mask, local_x, local_y, p2d.half_extents);
                if (alpha < p2d.alpha_cutoff) continue;
            }
            try out_hits.append(allocator, .{
                .entity = row.entity,
                .backend_kind = .world_2d,
                .priority = 200,
                .depth = -p2d.z_order,
                .focus_policy = p2d.focus_policy,
                .hit_world = .{ pointer_pos[0], pointer_pos[1], p2d.z_order },
                .hit_normal = .{ 0, 0, 1 },
            });
        }
    }
}

fn hitTest3D(
    _: ?*anyopaque,
    world: *engine.World,
    resources: *engine.ResourceRegistry,
    pointer_pos: [2]f32,
    allocator: std.mem.Allocator,
    out_hits: *std.ArrayList(PickHit),
) !void {
    const cam_svc = resources.get(camera.CameraService) orelse return;
    const active_cams = cam_svc.sortedActiveCameras();
    if (active_cams.len == 0) return;
    const cam = world.get(active_cams[0].entity, camera.Camera) orelse return;
    const ray = cam.viewportToWorld(pointer_pos) orelse return;

    var q = try world.query(.{ .read = .{Pickable3D} });
    defer q.deinit();
    while (q.next()) |row| {
        const p3d = row.read(Pickable3D);
        if (!p3d.enabled) continue;
        const box = OrientedBox.init(world, row.entity, p3d) orelse continue;

        if (box.intersect(ray.origin, ray.direction)) |hit| {
            try out_hits.append(allocator, .{
                .entity = row.entity,
                .backend_kind = .world_3d,
                .priority = 100,
                .depth = hit.t,
                .focus_policy = p3d.focus_policy,
                .hit_world = .{
                    ray.origin[0] + ray.direction[0] * hit.t,
                    ray.origin[1] + ray.direction[1] * hit.t,
                    ray.origin[2] + ray.direction[2] * hit.t,
                },
                .hit_normal = hit.normal,
            });
        }
    }
}

/// Manages pluggable picking backends and unified pointer interaction state (`engine.picking/1`).
pub const PickingService = struct {
    allocator: std.mem.Allocator,
    backends: std.ArrayList(PickingBackendVTable),
    hovered: ?PickHit = null,
    pressed: ?PickHit = null,
    auto_focus_on_press: bool = true,
    /// Seconds on the caller's clock. `pickingUpdateSystem` advances it by the frame time; set it directly in tests.
    now_seconds: f64 = 0,
    /// Largest gap between presses that still counts as a multi-click.
    multi_click_seconds: f64 = 0.4,
    /// Largest distance in pixels between presses that still counts as a multi-click.
    multi_click_radius: f32 = 4.0,
    /// Click count of the last press, or 0 after a press on empty space.
    click_count: u8 = 0,
    last_press_entity: ?engine.EntityHandle = null,
    last_press_time: f64 = 0,
    last_press_position: [2]f32 = .{ 0, 0 },

    /// Initializes `PickingService` with built-in UI, 2D, and 3D backends.
    pub fn init(allocator: std.mem.Allocator) !PickingService {
        var svc = PickingService{
            .allocator = allocator,
            .backends = .empty,
        };
        errdefer svc.deinit();
        try svc.registerBackend(.{ .id = "official.picking.ui", .kind = .ui, .priority = 300, .hit_test = hitTestUi });
        try svc.registerBackend(.{ .id = "official.picking.2d", .kind = .world_2d, .priority = 200, .hit_test = hitTest2D });
        try svc.registerBackend(.{ .id = "official.picking.3d", .kind = .world_3d, .priority = 100, .hit_test = hitTest3D });
        return svc;
    }

    /// Frees registered backend list.
    pub fn deinit(self: *PickingService) void {
        self.backends.deinit(self.allocator);
    }

    /// Registers an additional picking backend.
    pub fn registerBackend(self: *PickingService, backend: PickingBackendVTable) !void {
        try self.backends.append(self.allocator, backend);
    }

    /// Evaluates all backends at `pointer_pos` and returns the pointer's target, or `null` when nothing is hit.
    ///
    /// Hits are ordered by priority (highest first), then depth (closest first), then entity handle. The target is
    /// the first hit with `FocusPolicy.block`. When every hit has `FocusPolicy.pass`, it is the first hit.
    pub fn pickTop(
        self: *PickingService,
        world: *engine.World,
        resources: *engine.ResourceRegistry,
        pointer_pos: [2]f32,
    ) !?PickHit {
        var hits = std.ArrayList(PickHit).empty;
        defer hits.deinit(self.allocator);

        for (self.backends.items) |b| {
            try b.hit_test(b.ctx, world, resources, pointer_pos, self.allocator, &hits);
        }
        if (hits.items.len == 0) return null;

        std.mem.sort(PickHit, hits.items, {}, struct {
            fn lessThan(_: void, a: PickHit, b: PickHit) bool {
                if (a.priority != b.priority) return a.priority > b.priority;
                if (a.depth != b.depth) return a.depth < b.depth;
                if (a.entity.index != b.entity.index) return a.entity.index < b.entity.index;
                return a.entity.generation < b.entity.generation;
            }
        }.lessThan);

        for (hits.items) |hit| {
            if (hit.focus_policy == .block) return hit;
        }
        return hits.items[0];
    }

    /// Counts this press against the previous one and records it. Presses on a different entity, too far away,
    /// or after `multi_click_seconds` start again at 1.
    fn nextClickCount(self: *PickingService, entity: engine.EntityHandle, pointer_pos: [2]f32) u8 {
        const same_entity = sameEntity(self.last_press_entity, entity);
        const in_time = std.math.isFinite(self.now_seconds) and self.now_seconds - self.last_press_time <= self.multi_click_seconds;
        const dx = pointer_pos[0] - self.last_press_position[0];
        const dy = pointer_pos[1] - self.last_press_position[1];
        const in_radius = dx * dx + dy * dy <= self.multi_click_radius * self.multi_click_radius;
        const clicks: u8 = if (same_entity and in_time and in_radius and self.click_count > 0 and self.click_count < 255)
            self.click_count + 1
        else
            1;
        self.click_count = clicks;
        self.last_press_entity = entity;
        self.last_press_time = self.now_seconds;
        self.last_press_position = pointer_pos;
        return clicks;
    }

    /// Runs hit-testing, updates hover/press/drag & `InputFocus`, and emits pointer events.
    pub fn updatePointer(
        self: *PickingService,
        world: *engine.World,
        resources: *engine.ResourceRegistry,
        events: *engine.EventBus,
        pointer_pos: [2]f32,
        delta: [2]f32,
        primary_down: bool,
        just_pressed: bool,
        just_released: bool,
    ) !?PickHit {
        const top = try self.pickTop(world, resources, pointer_pos);
        const top_ent: ?engine.EntityHandle = if (top) |h| h.entity else null;
        const prev_ent: ?engine.EntityHandle = if (self.hovered) |h| h.entity else null;

        if (!sameEntity(prev_ent, top_ent)) {
            if (self.hovered) |prev| {
                const ev = PointerLeave{
                    .entity = prev.entity,
                    .backend_kind = prev.backend_kind,
                    .position = pointer_pos,
                };
                try events.post(.{
                    .name = "picking.pointer_leave",
                    .payload = std.mem.asBytes(&ev),
                    .entity_handle = @bitCast(ev.entity),
                });
            }
            if (top) |cur| {
                const ev = PointerEnter{
                    .entity = cur.entity,
                    .backend_kind = cur.backend_kind,
                    .position = pointer_pos,
                    .hit_world = cur.hit_world,
                    .hit_normal = cur.hit_normal,
                };
                try events.post(.{
                    .name = "picking.pointer_enter",
                    .payload = std.mem.asBytes(&ev),
                    .entity_handle = @bitCast(ev.entity),
                });
            }
        }
        self.hovered = top;

        if (resources.get(InputFocus)) |focus| {
            focus.hovered_entity = top_ent;
            if (just_pressed and self.auto_focus_on_press) {
                focus.setFocus(top_ent);
            }
        }

        if (just_pressed) {
            if (top) |cur| {
                self.pressed = cur;
                const clicks = self.nextClickCount(cur.entity, pointer_pos);
                const ev = PointerDown{
                    .entity = cur.entity,
                    .backend_kind = cur.backend_kind,
                    .position = pointer_pos,
                    .hit_world = cur.hit_world,
                    .hit_normal = cur.hit_normal,
                    .click_count = clicks,
                };
                try events.post(.{
                    .name = "picking.pointer_down",
                    .payload = std.mem.asBytes(&ev),
                    .entity_handle = @bitCast(ev.entity),
                });
            } else {
                self.click_count = 0;
                self.last_press_entity = null;
            }
        }

        if (primary_down and !just_pressed and (delta[0] != 0.0 or delta[1] != 0.0)) {
            if (self.pressed) |p| {
                const ev = PointerDrag{
                    .entity = p.entity,
                    .backend_kind = p.backend_kind,
                    .position = pointer_pos,
                    .delta = delta,
                    .hit_world = if (top) |t| t.hit_world else p.hit_world,
                    .hit_normal = if (top) |t| t.hit_normal else p.hit_normal,
                };
                try events.post(.{
                    .name = "picking.pointer_drag",
                    .payload = std.mem.asBytes(&ev),
                    .entity_handle = @bitCast(ev.entity),
                });
            }
        }

        if (just_released) {
            if (self.pressed) |p| {
                const ev = PointerUp{
                    .entity = p.entity,
                    .backend_kind = p.backend_kind,
                    .position = pointer_pos,
                    .hit_world = if (top) |t| t.hit_world else p.hit_world,
                    .hit_normal = if (top) |t| t.hit_normal else p.hit_normal,
                };
                try events.post(.{
                    .name = "picking.pointer_up",
                    .payload = std.mem.asBytes(&ev),
                    .entity_handle = @bitCast(ev.entity),
                });
                self.pressed = null;
            }
        }

        return top;
    }
};

fn pickingUpdateSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(PickingService) orelse return;
    if (std.math.isFinite(ctx.dt) and ctx.dt > 0) svc.now_seconds += @as(f64, ctx.dt);
    const mouse = ctx.resources.get(input.MouseInput) orelse return;
    const motion = ctx.resources.get(input.AccumulatedMouseMotion) orelse return;

    _ = try svc.updatePointer(
        ctx.world,
        ctx.resources,
        ctx.events,
        motion.position(),
        motion.delta(),
        mouse.pressed(.left),
        mouse.justPressed(.left),
        mouse.justReleased(.left),
    );
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    errdefer stopModule(raw_app);
    try app.resources.insert(InputFocus, .{});
    const focus = app.resources.get(InputFocus).?;
    try app.resources.insert(InteractionService, .{});
    const interaction = app.resources.get(InteractionService).?;

    try app.resources.insert(PickingService, try PickingService.init(app.allocator));
    const svc = app.resources.get(PickingService).?;

    try app.services.register(.{
        .capability = "engine.input_focus",
        .major_version = 1,
        .provider_id = "official.picking",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = focus,
        .api_size = @sizeOf(InputFocus),
    });
    try app.services.register(.{
        .capability = "engine.picking",
        .major_version = 1,
        .provider_id = "official.picking",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(PickingService),
    });
    try app.services.register(.{
        .capability = INTERACTION_CAPABILITY_ID,
        .major_version = 1,
        .provider_id = "official.picking",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = interaction,
        .api_size = @sizeOf(InteractionService),
    });

    try app.addSystem(.{
        .name = "picking.update",
        .stage = .update,
        .run = pickingUpdateSystem,
    });
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    _ = app.resources.remove(InteractionService);
    _ = app.resources.remove(PickingService);
    _ = app.resources.remove(InputFocus);
}

/// Returns the `official.picking` module descriptor.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.picking",
            .version = "0.3.0",
            .provides_capabilities = &.{ "engine.picking/1", "engine.input_focus/1", "engine.interaction/1" },
            .required_capabilities = &.{},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}
