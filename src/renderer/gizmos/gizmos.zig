//! Agnostic 3D Debug & Editor Gizmos (`official.gizmos`).
//!
//! Provides an immediate-mode per-frame 3D line drawing API (`GizmoService`,
//! capability `engine.gizmos/1`) with configurable styling:
//! - `GizmoLineConfig`: `width` (pixel thickness) and `style` (`.solid`, `.dotted`, `.dashed`).
//! - `GizmoArrowConfig`: `style` (`.chevron`, `.cone`, `.diamond`), `tip_length`, `double_ended`.
//! - `pushConfig()` / `popConfig()` stack for per-group or per-call styling.
//! - Depth-tested and X-ray (always-on-top) layers.
//! - Named groups (`defineGroup`, `beginGroup`, `endGroup`) that can be switched, tinted and moved between layers.
//! - World-space text from a built-in stroke font, facing the camera or oriented.
//! Runs deterministically headless when no GPU backend is attached.

const std = @import("std");
const engine = @import("engine");
const camera = @import("camera");
const stroke_font = @import("stroke_font.zig");

/// Module owner identifier for `official.gizmos`.
pub const MODULE_OWNER_ID: u64 = 2040;

const GizmoModuleOwnership = struct {
    owns_service: bool,
};

/// Single 3D gizmo line vertex (`28 bytes`, tightly packed for GPU upload).
pub const GizmoVertex = extern struct {
    pos: [3]f32,
    color: [4]f32,
};

/// Line pattern style for gizmos.
pub const GizmoLineStyle = union(enum) {
    solid,
    dotted,
    dashed: struct {
        gap_scale: f32 = 1.5,
        line_scale: f32 = 2.5,
    },
};

/// Line rendering configuration for gizmos.
pub const GizmoLineConfig = struct {
    width: f32 = 2.0,
    style: GizmoLineStyle = .solid,
};

/// Arrowhead geometry style.
pub const ArrowStyle = enum {
    chevron,
    cone,
    diamond,
};

/// Parameter `s` of the point on the axis line `origin + s * dir` that is closest to the pointer ray
/// `ray_origin + t * ray_dir`. Returns null when the two lines are parallel or a direction is degenerate, so a
/// drag along a view-aligned axis does nothing instead of producing a huge value.
pub fn closestAxisParameter(axis_origin: [3]f32, axis_dir: [3]f32, ray_origin: [3]f32, ray_dir: [3]f32) ?f32 {
    const a = dot3(axis_dir, axis_dir);
    const c = dot3(ray_dir, ray_dir);
    if (!(a > 1e-12) or !(c > 1e-12)) return null;
    const b = dot3(axis_dir, ray_dir);
    const w = .{ axis_origin[0] - ray_origin[0], axis_origin[1] - ray_origin[1], axis_origin[2] - ray_origin[2] };
    const d = dot3(axis_dir, w);
    const e = dot3(ray_dir, w);
    const denom = a * c - b * b;
    // Relative test: parallel lines leave a denominator near zero compared with the lengths involved.
    if (@abs(denom) <= 1e-9 * a * c) return null;
    const s = (b * e - c * d) / denom;
    return if (std.math.isFinite(s)) s else null;
}

/// Signed distance the object moves along `axis_dir` when the pointer ray moves from `start` to `now`, measured
/// on the axis through `axis_origin`. Null when either ray is parallel to the axis.
pub fn axisDragDelta(axis_origin: [3]f32, axis_dir: [3]f32, start: [2][3]f32, now: [2][3]f32) ?f32 {
    // normalize3 falls back to +Y for a zero vector, which would turn a degenerate axis into a real one.
    const len2 = dot3(axis_dir, axis_dir);
    if (!(len2 > 1e-12)) return null;
    const inv = 1.0 / @sqrt(len2);
    const unit = [3]f32{ axis_dir[0] * inv, axis_dir[1] * inv, axis_dir[2] * inv };
    const s0 = closestAxisParameter(axis_origin, unit, start[0], start[1]) orelse return null;
    const s1 = closestAxisParameter(axis_origin, unit, now[0], now[1]) orelse return null;
    return s1 - s0;
}

/// `axisDragDelta` for pointers in viewport coordinates, unprojected through `cam`. Null when either pointer
/// cannot be unprojected or the pointer rays are parallel to the axis, for example when the axis points at the camera.
pub fn axisDragFromViewport(cam: camera.Camera, axis_origin: [3]f32, axis_dir: [3]f32, start_px: [2]f32, now_px: [2]f32) ?f32 {
    const r0 = cam.viewportToWorld(start_px) orelse return null;
    const r1 = cam.viewportToWorld(now_px) orelse return null;
    return axisDragDelta(axis_origin, axis_dir, .{ r0.origin, r0.direction }, .{ r1.origin, r1.direction });
}

/// Drag state for one axis handle. The host calls `begin` on press, `update` on each pointer move with the active
/// camera, and `end` on release. `update` returns the object's new coordinate along the unit axis, measured from
/// `origin`, so the host sets its position to `origin + coordinate * unit_axis`.
pub const AxisDrag = struct {
    origin: [3]f32 = .{ 0, 0, 0 },
    axis: [3]f32 = .{ 1, 0, 0 },
    start_px: [2]f32 = .{ 0, 0 },
    start_coordinate: f32 = 0,
    active: bool = false,

    /// Starts a drag at `pointer_px`. `coordinate` is the object's current position along the unit axis.
    pub fn begin(self: *AxisDrag, origin: [3]f32, axis: [3]f32, pointer_px: [2]f32, coordinate: f32) void {
        self.origin = origin;
        self.axis = axis;
        self.start_px = pointer_px;
        self.start_coordinate = if (std.math.isFinite(coordinate)) coordinate else 0;
        self.active = true;
    }

    /// The object's new coordinate for `pointer_px`. Null when no drag is active, or when the pointer cannot be
    /// unprojected or its ray is parallel to the axis, in which case the host keeps the last good position.
    pub fn update(self: *const AxisDrag, cam: camera.Camera, pointer_px: [2]f32) ?f32 {
        if (!self.active) return null;
        const delta = axisDragFromViewport(cam, self.origin, self.axis, self.start_px, pointer_px) orelse return null;
        return self.start_coordinate + delta;
    }

    /// Ends the drag. Later `update` calls return null until `begin` runs again.
    pub fn end(self: *AxisDrag) void {
        self.active = false;
    }
};

/// One finished gizmo edit. The host stores `before` and can restore it to undo the drag.
pub const GizmoUndo = struct {
    axis: u8,
    before: f32,
    after: f32,
};

/// Interactive translate session over the public gizmo API. It picks an axis, drags, snaps, and returns undo data.
/// It does not draw and does not install a system, so a headless host can drive it.
pub const TransformGizmoSession = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    size: f32 = 1,
    snap: f32 = 0,
    drag: AxisDrag = .{},
    axis: u8 = 0,
    before: f32 = 0,

    /// Returns the axis under `pointer_px`, or 0. `view_proj` maps world positions to clip space.
    pub fn pickAxis(self: *const TransformGizmoSession, view_proj: [16]f32, viewport: [2]f32, pointer_px: [2]f32) u8 {
        const axes = [_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
        var best: u8 = 0;
        var best_dist: f32 = 12;
        for (axes, 0..) |axis, index| {
            const tip = [3]f32{
                self.center[0] + axis[0] * self.size,
                self.center[1] + axis[1] * self.size,
                self.center[2] + axis[2] * self.size,
            };
            const a = projectPoint(view_proj, viewport, self.center) orelse continue;
            const b = projectPoint(view_proj, viewport, tip) orelse continue;
            const dist = distanceToSegment(pointer_px, a, b);
            if (dist < best_dist) {
                best_dist = dist;
                best = @intCast(index + 1);
            }
        }
        return best;
    }

    /// Starts a drag on `axis` (`1=X, 2=Y, 3=Z`) from the current coordinate.
    pub fn begin(self: *TransformGizmoSession, cam: camera.Camera, axis: u8, pointer_px: [2]f32, coordinate: f32) void {
        const dirs = [_][3]f32{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
        if (axis < 1 or axis > 3) return;
        self.axis = axis;
        self.before = coordinate;
        self.drag.begin(self.center, dirs[axis - 1], pointer_px, coordinate);
        _ = cam;
    }

    /// Updated coordinate, snapped when `snap` is positive. Null when the drag cannot be resolved.
    pub fn update(self: *const TransformGizmoSession, cam: camera.Camera, pointer_px: [2]f32) ?f32 {
        const raw = self.drag.update(cam, pointer_px) orelse return null;
        if (self.snap > 0) return @round(raw / self.snap) * self.snap;
        return raw;
    }

    /// Ends the drag and returns the undo record. Null when no axis was active.
    pub fn end(self: *TransformGizmoSession, after: f32) ?GizmoUndo {
        if (self.axis == 0) return null;
        const undo = GizmoUndo{ .axis = self.axis, .before = self.before, .after = after };
        self.drag.end();
        self.axis = 0;
        return undo;
    }

    /// Cancels the drag and returns the coordinate from `begin`. Null when no axis was active.
    /// The host restores that coordinate. A later `update` returns null until `begin` runs again.
    pub fn cancel(self: *TransformGizmoSession) ?f32 {
        if (self.axis == 0) return null;
        const before = self.before;
        self.drag.end();
        self.axis = 0;
        return before;
    }
};

fn projectPoint(view_proj: [16]f32, viewport: [2]f32, point: [3]f32) ?[2]f32 {
    const x = view_proj[0] * point[0] + view_proj[4] * point[1] + view_proj[8] * point[2] + view_proj[12];
    const y = view_proj[1] * point[0] + view_proj[5] * point[1] + view_proj[9] * point[2] + view_proj[13];
    const w = view_proj[3] * point[0] + view_proj[7] * point[1] + view_proj[11] * point[2] + view_proj[15];
    if (!(w > 1e-6)) return null;
    return .{
        (x / w * 0.5 + 0.5) * viewport[0],
        (1.0 - (y / w * 0.5 + 0.5)) * viewport[1],
    };
}

fn distanceToSegment(p: [2]f32, a: [2]f32, b: [2]f32) f32 {
    const ab = [2]f32{ b[0] - a[0], b[1] - a[1] };
    const len2 = ab[0] * ab[0] + ab[1] * ab[1];
    if (len2 < 1e-8) return @sqrt((p[0] - a[0]) * (p[0] - a[0]) + (p[1] - a[1]) * (p[1] - a[1]));
    var t = ((p[0] - a[0]) * ab[0] + (p[1] - a[1]) * ab[1]) / len2;
    t = std.math.clamp(t, 0, 1);
    const dx = p[0] - (a[0] + ab[0] * t);
    const dy = p[1] - (a[1] + ab[1] * t);
    return @sqrt(dx * dx + dy * dy);
}

/// Editor transform gizmo mode (`translate`, `rotate`, `scale`).
pub const TransformGizmoMode = enum {
    translate,
    rotate,
    scale,
};

/// Arrowhead configuration for `arrow()` and `axes()`.
pub const GizmoArrowConfig = struct {
    style: ArrowStyle = .cone,
    /// Optional fixed tip length in world units (`null` = `min(len * tip_ratio, 0.35)`).
    tip_length: ?f32 = null,
    tip_ratio: f32 = 0.22,
    tip_width_ratio: f32 = 0.45,
    double_ended: bool = false,
};

/// Per-call override options for `arrowWith()`.
pub const ArrowOptions = struct {
    style: ?ArrowStyle = null,
    tip_length: ?f32 = null,
    double_ended: ?bool = null,
    xray: bool = false,
};

/// Global or scoped configuration for gizmo rendering.
pub const GizmoConfig = struct {
    enabled: bool = true,
    line: GizmoLineConfig = .{},
    arrow: GizmoArrowConfig = .{},
    xray_alpha: f32 = 0.85,
    depth_bias: f32 = 0.0,
};

/// Render parameters passed to `GizmoBackendVTable.submitGizmos`.
pub const GizmoSubmitParams = struct {
    view_proj: [16]f32,
    line_width: f32 = 2.0,
    depth_bias: f32 = 0.0,
    /// Line widths of `depth_lines`, in order. The counts add up to its length. Empty: `line_width` applies to all.
    depth_runs: []const GizmoLineRun = &.{},
    /// Same as `depth_runs`, for `xray_lines`.
    xray_runs: []const GizmoLineRun = &.{},
};

/// Consecutive line vertices drawn with one width.
pub const GizmoLineRun = struct {
    vertices: u32,
    width: f32,
};

/// Layer that the lines of a group are drawn in.
pub const GizmoGroupDepth = enum {
    /// Each call decides: plain calls are depth-tested, `*Xray` calls are on top.
    as_drawn,
    /// Everything is depth-tested.
    tested,
    /// Everything is drawn on top of the scene.
    always_on_top,
};

/// Settings that apply to everything drawn between `beginGroup` and `endGroup`. Solid shapes have no depth-tested
/// layer, so `depth` only moves lines and text.
pub const GizmoGroup = struct {
    /// Replaces the service config inside the group. `config.enabled = false` hides the group.
    config: GizmoConfig = .{},
    depth: GizmoGroupDepth = .as_drawn,
    /// Multiplied with every color.
    tint: [4]f32 = .{ 1, 1, 1, 1 },
};

/// Placement of gizmo text.
pub const GizmoTextOptions = struct {
    /// World-space height of an upper case letter.
    height: f32 = 0.2,
    /// Which part of each line sits at the given position. Lines after `\n` continue below.
    alignment: enum { left, center, right } = .center,
    xray: bool = false,
};

/// Backend vtable implemented by concrete renderers (e.g. `official.render.3d.gpu`).
pub const GizmoBackendVTable = struct {
    ctx: *anyopaque,
    submitGizmos: *const fn (
        ctx: *anyopaque,
        params: GizmoSubmitParams,
        depth_lines: []const GizmoVertex,
        xray_lines: []const GizmoVertex,
        solid_xray_tris: []const GizmoVertex,
    ) anyerror!void,
};

/// Resource & service (`engine.gizmos/1`) collecting per-frame 3D debug gizmos.
pub const GizmoService = struct {
    allocator: std.mem.Allocator,
    config: GizmoConfig = .{},
    config_stack: std.ArrayList(GizmoConfig) = .empty,
    backend: ?GizmoBackendVTable = null,
    depth_vertices: std.ArrayList(GizmoVertex) = .empty,
    xray_vertices: std.ArrayList(GizmoVertex) = .empty,
    solid_xray_vertices: std.ArrayList(GizmoVertex) = .empty,
    depth_runs: std.ArrayList(GizmoLineRun) = .empty,
    xray_runs: std.ArrayList(GizmoLineRun) = .empty,
    /// Text that faces the camera. It becomes lines during extraction, when the camera is known.
    billboards: std.ArrayList(Billboard) = .empty,
    billboard_text: std.ArrayList(u8) = .empty,
    groups: std.StringArrayHashMapUnmanaged(GizmoGroup) = .empty,
    group_stack: std.ArrayList(GroupScope) = .empty,
    /// `beginGroup` calls that could not be stored, so that `endGroup` stays balanced.
    unstored_groups: u32 = 0,
    group_depth: GizmoGroupDepth = .as_drawn,
    group_tint: [4]f32 = .{ 1, 1, 1, 1 },
    last_frame_depth_vertices: usize = 0,
    last_frame_xray_vertices: usize = 0,

    const GroupScope = struct { config: GizmoConfig, depth: GizmoGroupDepth, tint: [4]f32 };
    const Billboard = struct {
        position: [3]f32,
        color: [4]f32,
        options: GizmoTextOptions,
        width: f32,
        start: usize,
        len: usize,
    };

    /// Initializes an empty `GizmoService`.
    pub fn init(allocator: std.mem.Allocator) GizmoService {
        return .{ .allocator = allocator };
    }

    /// Releases queued vertex buffers and config stack.
    pub fn deinit(self: *GizmoService) void {
        self.depth_vertices.deinit(self.allocator);
        self.xray_vertices.deinit(self.allocator);
        self.solid_xray_vertices.deinit(self.allocator);
        self.config_stack.deinit(self.allocator);
        self.depth_vertices = .empty;
        self.xray_vertices = .empty;
        self.solid_xray_vertices = .empty;
        self.config_stack = .empty;
        self.depth_runs.deinit(self.allocator);
        self.xray_runs.deinit(self.allocator);
        self.billboards.deinit(self.allocator);
        self.billboard_text.deinit(self.allocator);
        for (self.groups.keys()) |name| self.allocator.free(name);
        self.groups.deinit(self.allocator);
        self.group_stack.deinit(self.allocator);
        self.depth_runs = .empty;
        self.xray_runs = .empty;
        self.billboards = .empty;
        self.billboard_text = .empty;
        self.groups = .empty;
        self.group_stack = .empty;
    }

    /// Creates the group `name`, or replaces its settings. The name is copied. Settings last until `removeGroup`.
    pub fn defineGroup(self: *GizmoService, name: []const u8, settings: GizmoGroup) !void {
        const entry = try self.groups.getOrPut(self.allocator, name);
        if (!entry.found_existing) {
            errdefer _ = self.groups.pop();
            entry.key_ptr.* = try self.allocator.dupe(u8, name);
        }
        entry.value_ptr.* = settings;
    }

    /// Settings of a group for reading or changing, or null when it does not exist. The pointer is valid until the
    /// next group is defined or removed.
    pub fn group(self: *GizmoService, name: []const u8) ?*GizmoGroup {
        return self.groups.getPtr(name);
    }

    /// Shows or hides a group. Returns false when it does not exist.
    pub fn setGroupEnabled(self: *GizmoService, name: []const u8, enabled: bool) bool {
        const settings = self.groups.getPtr(name) orelse return false;
        settings.config.enabled = enabled;
        return true;
    }

    /// Forgets a group. Lines already drawn this frame stay.
    pub fn removeGroup(self: *GizmoService, name: []const u8) bool {
        const removed = self.groups.fetchOrderedRemove(name) orelse return false;
        self.allocator.free(removed.key);
        return true;
    }

    /// Names of all groups in definition order, valid until the next group is defined or removed.
    pub fn groupNames(self: *const GizmoService) []const []const u8 {
        return self.groups.keys();
    }

    /// Draws everything up to the matching `endGroup` with the settings of `name`. A group nobody defined draws like
    /// the surrounding code and is not created. Groups nest: an inner group stays hidden while an outer one is, and
    /// tints multiply.
    pub fn beginGroup(self: *GizmoService, name: []const u8) void {
        self.group_stack.append(self.allocator, .{ .config = self.config, .depth = self.group_depth, .tint = self.group_tint }) catch {
            self.unstored_groups += 1;
            return;
        };
        const settings = self.groups.get(name) orelse return;
        const visible = self.config.enabled;
        self.config = settings.config;
        self.config.enabled = visible and settings.config.enabled;
        if (settings.depth != .as_drawn) self.group_depth = settings.depth;
        for (&self.group_tint, settings.tint) |*channel, factor| channel.* *= factor;
    }

    /// Restores the settings from before the matching `beginGroup`.
    pub fn endGroup(self: *GizmoService) void {
        if (self.unstored_groups > 0) {
            self.unstored_groups -= 1;
            return;
        }
        const previous = self.group_stack.pop() orelse return;
        self.config = previous.config;
        self.group_depth = previous.depth;
        self.group_tint = previous.tint;
    }

    fn tinted(self: *const GizmoService, color: [4]f32) [4]f32 {
        const t = self.group_tint;
        return .{ color[0] * t[0], color[1] * t[1], color[2] * t[2], color[3] * t[3] };
    }

    fn onTop(self: *const GizmoService, xray: bool) bool {
        return switch (self.group_depth) {
            .as_drawn => xray,
            .tested => false,
            .always_on_top => true,
        };
    }

    /// Pushes the current `config`, line width included, onto a stack and applies `next_config` for subsequent draws.
    pub fn pushConfig(self: *GizmoService, next_config: GizmoConfig) void {
        self.config_stack.append(self.allocator, self.config) catch return;
        self.config = next_config;
    }

    /// Restores the previous `GizmoConfig` pushed via `pushConfig()`.
    pub fn popConfig(self: *GizmoService) void {
        if (self.config_stack.items.len > 0) {
            self.config = self.config_stack.pop().?;
        }
    }

    /// Registers or clears the concrete GPU gizmo backend.
    pub fn setBackend(self: *GizmoService, backend: ?GizmoBackendVTable) void {
        self.backend = backend;
    }

    /// Appends a depth-tested 3D line segment (respecting `config.line.style`).
    pub fn line(self: *GizmoService, start: [3]f32, end: [3]f32, color: [4]f32) void {
        self.emitStyledSegment(start, end, color, false);
    }

    /// Appends an X-ray (always-on-top) 3D line segment (respecting `config.line.style`).
    pub fn lineXray(self: *GizmoService, start: [3]f32, end: [3]f32, color: [4]f32) void {
        const col = [4]f32{ color[0], color[1], color[2], color[3] * self.config.xray_alpha };
        self.emitStyledSegment(start, end, col, true);
    }

    fn emitRawSegment(self: *GizmoService, start: [3]f32, end: [3]f32, color: [4]f32, xray: bool) void {
        if (!self.config.enabled) return;
        self.appendSegment(start, end, self.tinted(color), self.onTop(xray), self.config.line.width);
    }

    /// Stores a segment as given. Vertices and runs grow together or not at all.
    fn appendSegment(self: *GizmoService, start: [3]f32, end: [3]f32, color: [4]f32, on_top: bool, width: f32) void {
        const list = if (on_top) &self.xray_vertices else &self.depth_vertices;
        const runs = if (on_top) &self.xray_runs else &self.depth_runs;
        list.ensureUnusedCapacity(self.allocator, 2) catch return;
        if (runs.items.len > 0 and runs.items[runs.items.len - 1].width == width) {
            runs.items[runs.items.len - 1].vertices += 2;
        } else {
            runs.append(self.allocator, .{ .vertices = 2, .width = width }) catch return;
        }
        list.appendAssumeCapacity(.{ .pos = start, .color = color });
        list.appendAssumeCapacity(.{ .pos = end, .color = color });
    }

    /// Draws text that faces the camera, centered on `position`, `height` world units tall. See `textWith`.
    pub fn text(self: *GizmoService, position: [3]f32, height: f32, color: [4]f32, string: []const u8) void {
        self.textWith(position, color, string, .{ .height = height });
    }

    /// Draws text that faces the camera, as lines from a built-in stroke font. It covers printable ASCII, with lower
    /// case as small capitals; other bytes appear as a box. `position` is on the baseline of the first line.
    pub fn textWith(self: *GizmoService, position: [3]f32, color: [4]f32, string: []const u8, options: GizmoTextOptions) void {
        if (!self.config.enabled or string.len == 0) return;
        const start = self.billboard_text.items.len;
        self.billboards.ensureUnusedCapacity(self.allocator, 1) catch return;
        self.billboard_text.appendSlice(self.allocator, string) catch return;
        var resolved = options;
        resolved.xray = self.onTop(options.xray);
        self.billboards.appendAssumeCapacity(.{
            .position = position,
            .color = self.tinted(self.layerColor(color, options.xray)),
            .options = resolved,
            .width = self.config.line.width,
            .start = start,
            .len = string.len,
        });
    }

    /// Draws text in the plane spanned by the unit vectors `right` and `up`, for example on a wall or the floor.
    pub fn textOriented(self: *GizmoService, position: [3]f32, right: [3]f32, up: [3]f32, color: [4]f32, string: []const u8, options: GizmoTextOptions) void {
        if (!self.config.enabled) return;
        const col = self.tinted(self.layerColor(color, options.xray));
        self.layoutText(position, right, up, col, string, options, self.onTop(options.xray), self.config.line.width);
    }

    fn layerColor(self: *const GizmoService, color: [4]f32, xray: bool) [4]f32 {
        return .{ color[0], color[1], color[2], if (xray) color[3] * self.config.xray_alpha else color[3] };
    }

    fn layoutText(self: *GizmoService, position: [3]f32, right: [3]f32, up: [3]f32, color: [4]f32, string: []const u8, options: GizmoTextOptions, on_top: bool, width: f32) void {
        const unit = options.height / stroke_font.cap_height;
        var baseline: f32 = 0;
        var lines = std.mem.splitScalar(u8, string, '\n');
        while (lines.next()) |row| : (baseline -= stroke_font.line_height) {
            if (row.len == 0) continue;
            // The last glyph has no trailing gap.
            const extent = @as(f32, @floatFromInt(row.len)) * stroke_font.advance - 2;
            var x: f32 = switch (options.alignment) {
                .left => 0,
                .center => -extent * 0.5,
                .right => -extent,
            };
            for (row) |byte| {
                const shape = stroke_font.glyph(byte);
                var segments: stroke_font.Segments = .{ .strokes = shape.strokes };
                while (segments.next()) |s| {
                    const a = offset3(position, right, (x + s[0] * shape.scale) * unit, up, (baseline + s[1] * shape.scale) * unit);
                    const b = offset3(position, right, (x + s[2] * shape.scale) * unit, up, (baseline + s[3] * shape.scale) * unit);
                    self.appendSegment(a, b, color, on_top, width);
                }
                x += stroke_font.advance;
            }
        }
    }

    /// Turns the frame's camera-facing text into lines. Extraction calls it with the axes of the active camera.
    pub fn expandBillboards(self: *GizmoService, camera_right: [3]f32, camera_up: [3]f32) void {
        for (self.billboards.items) |item| {
            const string = self.billboard_text.items[item.start..][0..item.len];
            self.layoutText(item.position, camera_right, camera_up, item.color, string, item.options, item.options.xray, item.width);
        }
        self.billboards.clearRetainingCapacity();
        self.billboard_text.clearRetainingCapacity();
    }

    /// Draws a wireframe capsule around the segment from `a` to `b`, the centers of its two half spheres.
    pub fn capsule(self: *GizmoService, a: [3]f32, b: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        const axis = if (dist3(a, b) < 1e-5) [3]f32{ 0, 1, 0 } else normalize3(.{ b[0] - a[0], b[1] - a[1], b[2] - a[2] });
        const basis = planeBasis(axis);
        self.tube(a, b, radius, segments, color);
        const arc = @max(segments / 4, 3);
        const down = scale3(axis, -1);
        for ([_][3]f32{ basis[0], basis[1] }) |side| {
            for ([_]f32{ 1, -1 }) |sign| {
                self.quarterArc(b, scale3(side, sign), axis, radius, arc, color);
                self.quarterArc(a, scale3(side, sign), down, radius, arc, color);
            }
        }
    }

    /// Draws a wireframe cylinder with its end caps centered at `a` and `b`.
    pub fn cylinder(self: *GizmoService, a: [3]f32, b: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        self.tube(a, b, radius, segments, color);
    }

    fn tube(self: *GizmoService, a: [3]f32, b: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        const axis = if (dist3(a, b) < 1e-5) [3]f32{ 0, 1, 0 } else normalize3(.{ b[0] - a[0], b[1] - a[1], b[2] - a[2] });
        const basis = planeBasis(axis);
        self.circle(a, axis, radius, segments, color);
        self.circle(b, axis, radius, segments, color);
        for ([_][3]f32{ basis[0], basis[1] }) |side| {
            for ([_]f32{ radius, -radius }) |distance| {
                const offset = scale3(side, distance);
                self.line(add3(a, offset), add3(b, offset), color);
            }
        }
    }

    /// Draws the edges of a frustum. Corners go around the near plane, then around the far plane in the same order.
    pub fn frustumCorners(self: *GizmoService, corners: [8][3]f32, color: [4]f32) void {
        for (0..4) |i| {
            const next = (i + 1) % 4;
            self.line(corners[i], corners[next], color);
            self.line(corners[4 + i], corners[4 + next], color);
            self.line(corners[i], corners[4 + i], color);
        }
    }

    /// Draws the view volume of a camera from its column-major `clip_from_world` matrix, with clip depth from 0 to 1.
    /// Works for perspective, orthographic and reversed depth. Returns false, drawing nothing, when the matrix has no
    /// inverse or the volume has no finite far plane; use `frustumCorners` then.
    pub fn frustum(self: *GizmoService, clip_from_world: [16]f32, color: [4]f32) bool {
        const inverse = inverse4(clip_from_world) orelse return false;
        const around = [4][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
        var corners: [8][3]f32 = undefined;
        for (&corners, 0..) |*corner, i| {
            const p = [4]f32{ around[i % 4][0], around[i % 4][1], if (i < 4) 0 else 1, 1 };
            var out: [4]f32 = undefined;
            for (&out, 0..) |*value, row| value.* = inverse[row] * p[0] + inverse[4 + row] * p[1] + inverse[8 + row] * p[2] + inverse[12 + row] * p[3];
            if (@abs(out[3]) < 1e-9) return false;
            corner.* = .{ out[0] / out[3], out[1] / out[3], out[2] / out[3] };
            for (corner) |value| if (!std.math.isFinite(value)) return false;
        }
        self.frustumCorners(corners, color);
        return true;
    }

    fn clearFrame(self: *GizmoService) void {
        self.depth_vertices.clearRetainingCapacity();
        self.xray_vertices.clearRetainingCapacity();
        self.solid_xray_vertices.clearRetainingCapacity();
        self.depth_runs.clearRetainingCapacity();
        self.xray_runs.clearRetainingCapacity();
        self.billboards.clearRetainingCapacity();
        self.billboard_text.clearRetainingCapacity();
    }

    fn emitStyledSegment(self: *GizmoService, start: [3]f32, end: [3]f32, color: [4]f32, xray: bool) void {
        if (!self.config.enabled) return;
        switch (self.config.line.style) {
            .solid => self.emitRawSegment(start, end, color, xray),
            .dotted => {
                const seg_len = dist3(start, end);
                if (seg_len < 1e-4) return;
                const unit = @max(self.config.line.width * 0.04, 0.06);
                const stride = unit * 2.5;
                const dot_len = unit * 0.85;
                var t: f32 = 0.0;
                var count: usize = 0;
                while (t < seg_len and count < 256) : ({
                    t += stride;
                    count += 1;
                }) {
                    const t0 = t / seg_len;
                    const t1 = @min((t + dot_len) / seg_len, 1.0);
                    self.emitRawSegment(lerp3(start, end, t0), lerp3(start, end, t1), color, xray);
                }
            },
            .dashed => |d| {
                const seg_len = dist3(start, end);
                if (seg_len < 1e-4) return;
                const base = @max(self.config.line.width * 0.05, 0.08);
                const dash_len = @max(d.line_scale, 0.25) * base;
                const gap_len = @max(d.gap_scale, 0.15) * base;
                const stride = dash_len + gap_len;
                var t: f32 = 0.0;
                var count: usize = 0;
                while (t < seg_len and count < 256) : ({
                    t += stride;
                    count += 1;
                }) {
                    const t0 = t / seg_len;
                    const t1 = @min((t + dash_len) / seg_len, 1.0);
                    self.emitRawSegment(lerp3(start, end, t0), lerp3(start, end, t1), color, xray);
                }
            },
        }
    }

    /// Draws a ray starting at `origin` with displacement `vector`.
    pub fn ray(self: *GizmoService, origin: [3]f32, vector: [3]f32, color: [4]f32) void {
        self.line(origin, .{
            origin[0] + vector[0],
            origin[1] + vector[1],
            origin[2] + vector[2],
        }, color);
    }

    /// Draws a depth-tested 3D arrow from `origin` along `vector`.
    pub fn arrow(self: *GizmoService, origin: [3]f32, vector: [3]f32, color: [4]f32) void {
        self.arrowWith(origin, vector, color, .{});
    }

    /// Draws an X-ray (always-on-top) 3D arrow from `origin` along `vector`.
    pub fn arrowXray(self: *GizmoService, origin: [3]f32, vector: [3]f32, color: [4]f32) void {
        self.arrowWith(origin, vector, color, .{ .xray = true });
    }

    /// Draws a 3D arrow with per-call style/tip overrides (falls back to `config.arrow`).
    pub fn arrowWith(self: *GizmoService, origin: [3]f32, vector: [3]f32, color: [4]f32, opts: ArrowOptions) void {
        const tip = [3]f32{
            origin[0] + vector[0],
            origin[1] + vector[1],
            origin[2] + vector[2],
        };
        const xray = opts.xray;
        const draw_col = if (xray) [4]f32{ color[0], color[1], color[2], color[3] * self.config.xray_alpha } else color;
        self.emitStyledSegment(origin, tip, draw_col, xray);

        const len = @sqrt(vector[0] * vector[0] + vector[1] * vector[1] + vector[2] * vector[2]);
        if (len < 1e-5) return;
        const dir = [3]f32{ vector[0] / len, vector[1] / len, vector[2] / len };
        const style = opts.style orelse self.config.arrow.style;
        const head_len = opts.tip_length orelse (self.config.arrow.tip_length orelse @min(len * self.config.arrow.tip_ratio, 0.35));
        const head_w = head_len * self.config.arrow.tip_width_ratio;
        const double_ended = opts.double_ended orelse self.config.arrow.double_ended;

        self.emitArrowHead(tip, dir, head_len, head_w, style, draw_col, xray);
        if (double_ended) {
            self.emitArrowHead(origin, .{ -dir[0], -dir[1], -dir[2] }, head_len, head_w, style, draw_col, xray);
        }
    }

    fn emitArrowHead(
        self: *GizmoService,
        tip: [3]f32,
        dir: [3]f32,
        head_len: f32,
        head_w: f32,
        style: ArrowStyle,
        col: [4]f32,
        xray: bool,
    ) void {
        const up: [3]f32 = if (@abs(dir[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const right = normalize3(cross3(dir, up));
        const ortho = cross3(right, dir);
        const base = [3]f32{
            tip[0] - dir[0] * head_len,
            tip[1] - dir[1] * head_len,
            tip[2] - dir[2] * head_len,
        };
        const offsets = [4][3]f32{
            .{ right[0] * head_w, right[1] * head_w, right[2] * head_w },
            .{ -right[0] * head_w, -right[1] * head_w, -right[2] * head_w },
            .{ ortho[0] * head_w, ortho[1] * head_w, ortho[2] * head_w },
            .{ -ortho[0] * head_w, -ortho[1] * head_w, -ortho[2] * head_w },
        };

        switch (style) {
            .chevron => {
                for (offsets) |o| {
                    self.emitRawSegment(tip, .{ base[0] + o[0], base[1] + o[1], base[2] + o[2] }, col, xray);
                }
            },
            .cone => {
                const segs: usize = 8;
                const step = (2.0 * std.math.pi) / @as(f32, @floatFromInt(segs));
                var prev = [3]f32{ base[0] + right[0] * head_w, base[1] + right[1] * head_w, base[2] + right[2] * head_w };
                for (1..segs + 1) |i| {
                    const ang = @as(f32, @floatFromInt(i)) * step;
                    const ca = @cos(ang) * head_w;
                    const sa = @sin(ang) * head_w;
                    const next = [3]f32{
                        base[0] + right[0] * ca + ortho[0] * sa,
                        base[1] + right[1] * ca + ortho[1] * sa,
                        base[2] + right[2] * ca + ortho[2] * sa,
                    };
                    self.emitRawSegment(tip, next, col, xray);
                    self.emitRawSegment(prev, next, col, xray);
                    prev = next;
                }
            },
            .diamond => {
                const tail = [3]f32{
                    tip[0] - dir[0] * (head_len * 1.6),
                    tip[1] - dir[1] * (head_len * 1.6),
                    tip[2] - dir[2] * (head_len * 1.6),
                };
                for (offsets) |o| {
                    const p = [3]f32{ base[0] + o[0], base[1] + o[1], base[2] + o[2] };
                    self.emitRawSegment(tip, p, col, xray);
                    self.emitRawSegment(tail, p, col, xray);
                }
            },
        }
    }

    /// Draws an axis-aligned wireframe cuboid centered at `center` with full `size`.
    pub fn cuboid(self: *GizmoService, center: [3]f32, size: [3]f32, color: [4]f32) void {
        self.cuboidInternal(center, size, color, false);
    }

    /// Draws an X-ray (always-on-top) wireframe cuboid centered at `center` with full `size`.
    pub fn cuboidXray(self: *GizmoService, center: [3]f32, size: [3]f32, color: [4]f32) void {
        const col = [4]f32{ color[0], color[1], color[2], color[3] * self.config.xray_alpha };
        self.cuboidInternal(center, size, col, true);
    }

    fn cuboidInternal(self: *GizmoService, center: [3]f32, size: [3]f32, color: [4]f32, xray: bool) void {
        const hx = size[0] * 0.5;
        const hy = size[1] * 0.5;
        const hz = size[2] * 0.5;
        const c = center;
        const p000 = [3]f32{ c[0] - hx, c[1] - hy, c[2] - hz };
        const p100 = [3]f32{ c[0] + hx, c[1] - hy, c[2] - hz };
        const p010 = [3]f32{ c[0] - hx, c[1] + hy, c[2] - hz };
        const p110 = [3]f32{ c[0] + hx, c[1] + hy, c[2] - hz };
        const p001 = [3]f32{ c[0] - hx, c[1] - hy, c[2] + hz };
        const p101 = [3]f32{ c[0] + hx, c[1] - hy, c[2] + hz };
        const p011 = [3]f32{ c[0] - hx, c[1] + hy, c[2] + hz };
        const p111 = [3]f32{ c[0] + hx, c[1] + hy, c[2] + hz };

        self.emitStyledSegment(p000, p100, color, xray);
        self.emitStyledSegment(p100, p110, color, xray);
        self.emitStyledSegment(p110, p010, color, xray);
        self.emitStyledSegment(p010, p000, color, xray);

        self.emitStyledSegment(p001, p101, color, xray);
        self.emitStyledSegment(p101, p111, color, xray);
        self.emitStyledSegment(p111, p011, color, xray);
        self.emitStyledSegment(p011, p001, color, xray);

        self.emitStyledSegment(p000, p001, color, xray);
        self.emitStyledSegment(p100, p101, color, xray);
        self.emitStyledSegment(p110, p111, color, xray);
        self.emitStyledSegment(p010, p011, color, xray);
    }

    /// Draws a 3D rounded wireframe cuboid with beveled/curved corner arcs.
    pub fn roundedCuboid(self: *GizmoService, center: [3]f32, size: [3]f32, radius: f32, color: [4]f32) void {
        const r = @min(radius, @min(size[0], @min(size[1], size[2])) * 0.45);
        const hx = size[0] * 0.5 - r;
        const hy = size[1] * 0.5 - r;
        const hz = size[2] * 0.5 - r;
        const ox = size[0] * 0.5;
        const oy = size[1] * 0.5;
        const oz = size[2] * 0.5;
        const c = center;

        // 24 straight face-border edges around the 6 flat faces.
        const sx = [2]f32{ -1, 1 };
        for (sx) |s1| {
            for (sx) |s2| {
                // Edges along X
                self.line(.{ c[0] - hx, c[1] + s1 * oy, c[2] + s2 * hz }, .{ c[0] + hx, c[1] + s1 * oy, c[2] + s2 * hz }, color);
                self.line(.{ c[0] - hx, c[1] + s1 * hy, c[2] + s2 * oz }, .{ c[0] + hx, c[1] + s1 * hy, c[2] + s2 * oz }, color);
                // Edges along Y
                self.line(.{ c[0] + s1 * ox, c[1] - hy, c[2] + s2 * hz }, .{ c[0] + s1 * ox, c[1] + hy, c[2] + s2 * hz }, color);
                self.line(.{ c[0] + s1 * hx, c[1] - hy, c[2] + s2 * oz }, .{ c[0] + s1 * hx, c[1] + hy, c[2] + s2 * oz }, color);
                // Edges along Z
                self.line(.{ c[0] + s1 * ox, c[1] + s2 * hy, c[2] - hz }, .{ c[0] + s1 * ox, c[1] + s2 * hy, c[2] + hz }, color);
                self.line(.{ c[0] + s1 * hx, c[1] + s2 * oy, c[2] - hz }, .{ c[0] + s1 * hx, c[1] + s2 * oy, c[2] + hz }, color);
            }
        }
        // 8 corner quarter-arc triplets.
        for (sx) |ix| {
            for (sx) |iy| {
                for (sx) |iz| {
                    const corner = [3]f32{ c[0] + ix * hx, c[1] + iy * hy, c[2] + iz * hz };
                    self.quarterArc(corner, .{ ix, 0, 0 }, .{ 0, iy, 0 }, r, 6, color);
                    self.quarterArc(corner, .{ ix, 0, 0 }, .{ 0, 0, iz }, r, 6, color);
                    self.quarterArc(corner, .{ 0, iy, 0 }, .{ 0, 0, iz }, r, 6, color);
                }
            }
        }
    }

    fn quarterArc(self: *GizmoService, origin: [3]f32, u: [3]f32, v: [3]f32, radius: f32, segs: u32, color: [4]f32) void {
        const step = (std.math.pi * 0.5) / @as(f32, @floatFromInt(segs));
        var prev = [3]f32{ origin[0] + u[0] * radius, origin[1] + u[1] * radius, origin[2] + u[2] * radius };
        for (1..segs + 1) |i| {
            const ang = @as(f32, @floatFromInt(i)) * step;
            const ca = @cos(ang) * radius;
            const sa = @sin(ang) * radius;
            const next = [3]f32{
                origin[0] + u[0] * ca + v[0] * sa,
                origin[1] + u[1] * ca + v[1] * sa,
                origin[2] + u[2] * ca + v[2] * sa,
            };
            self.line(prev, next, color);
            prev = next;
        }
    }

    /// Draws an X-ray solid filled cone at `tip` pointing along `dir`.
    pub fn coneSolidXray(self: *GizmoService, tip: [3]f32, dir: [3]f32, length: f32, radius: f32, segments: u32, color: [4]f32) void {
        if (!self.config.enabled) return;
        const col = self.tinted(self.layerColor(color, true));
        const d = normalize3(dir);
        const up: [3]f32 = if (@abs(d[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const right = normalize3(cross3(d, up));
        const ortho = cross3(right, d);
        const base = [3]f32{ tip[0] - d[0] * length, tip[1] - d[1] * length, tip[2] - d[2] * length };
        const segs = @max(segments, 6);
        const step = (2.0 * std.math.pi) / @as(f32, @floatFromInt(segs));
        var prev = [3]f32{ base[0] + right[0] * radius, base[1] + right[1] * radius, base[2] + right[2] * radius };
        for (1..segs + 1) |i| {
            const ang = @as(f32, @floatFromInt(i)) * step;
            const ca = @cos(ang) * radius;
            const sa = @sin(ang) * radius;
            const next = [3]f32{
                base[0] + right[0] * ca + ortho[0] * sa,
                base[1] + right[1] * ca + ortho[1] * sa,
                base[2] + right[2] * ca + ortho[2] * sa,
            };
            self.solid_xray_vertices.appendSlice(self.allocator, &.{
                .{ .pos = tip, .color = col },
                .{ .pos = prev, .color = col },
                .{ .pos = next, .color = col },
                .{ .pos = base, .color = col },
                .{ .pos = next, .color = col },
                .{ .pos = prev, .color = col },
            }) catch return;
            prev = next;
        }
    }

    /// Draws an X-ray solid filled cuboid centered at `center` with full `size`.
    pub fn cuboidSolidXray(self: *GizmoService, center: [3]f32, size: [3]f32, color: [4]f32) void {
        if (!self.config.enabled) return;
        const col = self.tinted(self.layerColor(color, true));
        const hx = size[0] * 0.5;
        const hy = size[1] * 0.5;
        const hz = size[2] * 0.5;
        const c = center;
        const v = [8][3]f32{
            .{ c[0] - hx, c[1] - hy, c[2] - hz },
            .{ c[0] + hx, c[1] - hy, c[2] - hz },
            .{ c[0] + hx, c[1] + hy, c[2] - hz },
            .{ c[0] - hx, c[1] + hy, c[2] - hz },
            .{ c[0] - hx, c[1] - hy, c[2] + hz },
            .{ c[0] + hx, c[1] - hy, c[2] + hz },
            .{ c[0] + hx, c[1] + hy, c[2] + hz },
            .{ c[0] - hx, c[1] + hy, c[2] + hz },
        };
        const tris = [12][3]usize{
            .{ 0, 1, 2 }, .{ 0, 2, 3 }, // -Z
            .{ 5, 4, 7 }, .{ 5, 7, 6 }, // +Z
            .{ 4, 0, 3 }, .{ 4, 3, 7 }, // -X
            .{ 1, 5, 6 }, .{ 1, 6, 2 }, // +X
            .{ 4, 5, 1 }, .{ 4, 1, 0 }, // -Y
            .{ 3, 2, 6 }, .{ 3, 6, 7 }, // +Y
        };
        for (tris) |tri| {
            self.solid_xray_vertices.append(self.allocator, .{ .pos = v[tri[0]], .color = col }) catch return;
            self.solid_xray_vertices.append(self.allocator, .{ .pos = v[tri[1]], .color = col }) catch return;
            self.solid_xray_vertices.append(self.allocator, .{ .pos = v[tri[2]], .color = col }) catch return;
        }
    }

    /// Draws an interactive editor transform gizmo (`translate` arrows, `rotate` rings, or `scale` solid cube-tipped handles).
    /// `active_axis`: `0=none, 1=X, 2=Y, 3=Z`.
    pub fn transformGizmo(self: *GizmoService, center: [3]f32, mode: TransformGizmoMode, size: f32, active_axis: u8) void {
        const x_col: [4]f32 = if (active_axis == 1) .{ 1.0, 1.0, 0.2, 1.0 } else .{ 1.0, 0.2, 0.2, 1.0 };
        const y_col: [4]f32 = if (active_axis == 2) .{ 1.0, 1.0, 0.2, 1.0 } else .{ 0.2, 1.0, 0.2, 1.0 };
        const z_col: [4]f32 = if (active_axis == 3) .{ 1.0, 1.0, 0.2, 1.0 } else .{ 0.2, 0.5, 1.0, 1.0 };
        switch (mode) {
            .translate => {
                if (self.config.arrow.style == .cone) {
                    const tip_l = size * 0.18;
                    const tip_r = tip_l * 0.36;
                    self.lineXray(center, .{ center[0] + size - tip_l, center[1], center[2] }, x_col);
                    self.coneSolidXray(.{ center[0] + size, center[1], center[2] }, .{ 1, 0, 0 }, tip_l, tip_r, 14, x_col);
                    self.lineXray(center, .{ center[0], center[1] + size - tip_l, center[2] }, y_col);
                    self.coneSolidXray(.{ center[0], center[1] + size, center[2] }, .{ 0, 1, 0 }, tip_l, tip_r, 14, y_col);
                    self.lineXray(center, .{ center[0], center[1], center[2] + size - tip_l }, z_col);
                    self.coneSolidXray(.{ center[0], center[1], center[2] + size }, .{ 0, 0, 1 }, tip_l, tip_r, 14, z_col);
                } else {
                    self.arrowXray(center, .{ size, 0, 0 }, x_col);
                    self.arrowXray(center, .{ 0, size, 0 }, y_col);
                    self.arrowXray(center, .{ 0, 0, size }, z_col);
                }
            },
            .rotate => {
                self.circleXray(center, .{ 1, 0, 0 }, size * 0.85, 40, x_col);
                self.circleXray(center, .{ 0, 1, 0 }, size * 0.85, 40, y_col);
                self.circleXray(center, .{ 0, 0, 1 }, size * 0.85, 40, z_col);
            },
            .scale => {
                const tip = size * 0.10;
                self.lineXray(center, .{ center[0] + size, center[1], center[2] }, x_col);
                self.cuboidSolidXray(.{ center[0] + size, center[1], center[2] }, .{ tip, tip, tip }, x_col);
                self.lineXray(center, .{ center[0], center[1] + size, center[2] }, y_col);
                self.cuboidSolidXray(.{ center[0], center[1] + size, center[2] }, .{ tip, tip, tip }, y_col);
                self.lineXray(center, .{ center[0], center[1], center[2] + size }, z_col);
                self.cuboidSolidXray(.{ center[0], center[1], center[2] + size }, .{ tip, tip, tip }, z_col);
                self.cuboidSolidXray(center, .{ tip * 1.15, tip * 1.15, tip * 1.15 }, .{ 0.95, 0.95, 0.95, 1.0 });
            },
        }
    }

    /// Draws RGB X/Y/Z coordinate axes at `origin` with length `scale`.
    pub fn axes(self: *GizmoService, origin: [3]f32, scale: f32) void {
        self.arrow(origin, .{ scale, 0, 0 }, .{ 1.0, 0.2, 0.2, 1.0 });
        self.arrow(origin, .{ 0, scale, 0 }, .{ 0.2, 1.0, 0.2, 1.0 });
        self.arrow(origin, .{ 0, 0, scale }, .{ 0.2, 0.5, 1.0, 1.0 });
    }

    /// Draws a depth-tested 3D circle in the plane perpendicular to `normal`.
    pub fn circle(self: *GizmoService, center: [3]f32, normal: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        self.circleInternal(center, normal, radius, segments, color, false);
    }

    /// Draws an X-ray (always-on-top) 3D circle in the plane perpendicular to `normal`.
    pub fn circleXray(self: *GizmoService, center: [3]f32, normal: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        const col = [4]f32{ color[0], color[1], color[2], color[3] * self.config.xray_alpha };
        self.circleInternal(center, normal, radius, segments, col, true);
    }

    fn circleInternal(self: *GizmoService, center: [3]f32, normal: [3]f32, radius: f32, segments: u32, color: [4]f32, xray: bool) void {
        const segs = @max(segments, 6);
        const n = normalize3(normal);
        const ref: [3]f32 = if (@abs(n[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const u = normalize3(cross3(n, ref));
        const v = cross3(n, u);

        const step = (2.0 * std.math.pi) / @as(f32, @floatFromInt(segs));
        var prev = [3]f32{ center[0] + u[0] * radius, center[1] + u[1] * radius, center[2] + u[2] * radius };
        for (1..segs + 1) |i| {
            const ang = @as(f32, @floatFromInt(i)) * step;
            const ca = @cos(ang) * radius;
            const sa = @sin(ang) * radius;
            const next = [3]f32{
                center[0] + u[0] * ca + v[0] * sa,
                center[1] + u[1] * ca + v[1] * sa,
                center[2] + u[2] * ca + v[2] * sa,
            };
            self.emitStyledSegment(prev, next, color, xray);
            prev = next;
        }
    }

    /// Draws a wireframe sphere (3 orthogonal great circles).
    pub fn sphere(self: *GizmoService, center: [3]f32, radius: f32, segments: u32, color: [4]f32) void {
        self.circle(center, .{ 1, 0, 0 }, radius, segments, color);
        self.circle(center, .{ 0, 1, 0 }, radius, segments, color);
        self.circle(center, .{ 0, 0, 1 }, radius, segments, color);
    }

    /// Draws a 3D wireframe rectangle centered at `center` perpendicular to `normal`.
    pub fn rect(self: *GizmoService, center: [3]f32, normal: [3]f32, size: [2]f32, color: [4]f32) void {
        const n = normalize3(normal);
        const ref: [3]f32 = if (@abs(n[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const u = normalize3(cross3(n, ref));
        const v = cross3(n, u);
        const hx = size[0] * 0.5;
        const hy = size[1] * 0.5;
        const p0 = [3]f32{ center[0] - u[0] * hx - v[0] * hy, center[1] - u[1] * hx - v[1] * hy, center[2] - u[2] * hx - v[2] * hy };
        const p1 = [3]f32{ center[0] + u[0] * hx - v[0] * hy, center[1] + u[1] * hx - v[1] * hy, center[2] + u[2] * hx - v[2] * hy };
        const p2 = [3]f32{ center[0] + u[0] * hx + v[0] * hy, center[1] + u[1] * hx + v[1] * hy, center[2] + u[2] * hx + v[2] * hy };
        const p3 = [3]f32{ center[0] - u[0] * hx + v[0] * hy, center[1] - u[1] * hx + v[1] * hy, center[2] - u[2] * hx + v[2] * hy };
        self.line(p0, p1, color);
        self.line(p1, p2, color);
        self.line(p2, p3, color);
        self.line(p3, p0, color);
    }

    /// Draws a 3D cross (`+` along X/Y/Z) centered at `center` with half-extent `size`.
    pub fn cross(self: *GizmoService, center: [3]f32, size: f32, color: [4]f32) void {
        self.line(.{ center[0] - size, center[1], center[2] }, .{ center[0] + size, center[1], center[2] }, color);
        self.line(.{ center[0], center[1] - size, center[2] }, .{ center[0], center[1] + size, center[2] }, color);
        self.line(.{ center[0], center[1], center[2] - size }, .{ center[0], center[1], center[2] + size }, color);
    }

    /// Draws a tilted/oriented 3D grid centered at `center` perpendicular to `normal`.
    pub fn gridOriented(self: *GizmoService, center: [3]f32, normal: [3]f32, cell_count: [2]u32, spacing: [2]f32, color: [4]f32) void {
        const nx = @max(cell_count[0], 1);
        const ny = @max(cell_count[1], 1);
        const n = normalize3(normal);
        const ref: [3]f32 = if (@abs(n[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
        const u = normalize3(cross3(n, ref));
        const v = cross3(n, u);
        const hw = @as(f32, @floatFromInt(nx)) * spacing[0] * 0.5;
        const hh = @as(f32, @floatFromInt(ny)) * spacing[1] * 0.5;

        for (0..nx + 1) |ix| {
            const x = -hw + @as(f32, @floatFromInt(ix)) * spacing[0];
            const a = [3]f32{ center[0] + u[0] * x - v[0] * hh, center[1] + u[1] * x - v[1] * hh, center[2] + u[2] * x - v[2] * hh };
            const b = [3]f32{ center[0] + u[0] * x + v[0] * hh, center[1] + u[1] * x + v[1] * hh, center[2] + u[2] * x + v[2] * hh };
            self.line(a, b, color);
        }
        for (0..ny + 1) |iy| {
            const y = -hh + @as(f32, @floatFromInt(iy)) * spacing[1];
            const a = [3]f32{ center[0] - u[0] * hw + v[0] * y, center[1] - u[1] * hw + v[1] * y, center[2] - u[2] * hw + v[2] * y };
            const b = [3]f32{ center[0] + u[0] * hw + v[0] * y, center[1] + u[1] * hw + v[1] * y, center[2] + u[2] * hw + v[2] * y };
            self.line(a, b, color);
        }
    }

    /// Draws a ground grid on the XZ plane that follows `center`, snapped to `spacing` so the lines do not slide as
    /// the camera moves. Each line fades linearly with its distance from `center` and is not emitted once its alpha
    /// reaches zero, so the grid spans `half_cells * spacing` on each side and costs less far from the camera.
    /// `half_cells` is capped at 256 per side.
    pub fn infiniteGrid(self: *GizmoService, center: [3]f32, spacing: f32, half_cells: u32, fade_distance: f32, color: [4]f32) void {
        if (!std.math.isFinite(spacing) or spacing <= 0) return;
        if (!std.math.isFinite(fade_distance) or fade_distance <= 0) return;
        if (!std.math.isFinite(center[0]) or !std.math.isFinite(center[1]) or !std.math.isFinite(center[2])) return;
        const cells: i32 = @intCast(@min(half_cells, 256));
        const span = @as(f32, @floatFromInt(cells)) * spacing;
        const origin_x = @floor(center[0] / spacing) * spacing;
        const origin_z = @floor(center[2] / spacing) * spacing;

        var i: i32 = -cells;
        while (i <= cells) : (i += 1) {
            const offset = @as(f32, @floatFromInt(i)) * spacing;
            // Lines parallel to Z at a fixed x, then lines parallel to X at a fixed z.
            const x = origin_x + offset;
            const fade_x = 1.0 - @abs(x - center[0]) / fade_distance;
            if (fade_x > 0) {
                const col = [4]f32{ color[0], color[1], color[2], color[3] * fade_x };
                self.line(.{ x, center[1], origin_z - span }, .{ x, center[1], origin_z + span }, col);
            }
            const z = origin_z + offset;
            const fade_z = 1.0 - @abs(z - center[2]) / fade_distance;
            if (fade_z > 0) {
                const col = [4]f32{ color[0], color[1], color[2], color[3] * fade_z };
                self.line(.{ origin_x - span, center[1], z }, .{ origin_x + span, center[1], z }, col);
            }
        }
    }

    /// Draws an XZ ground grid centered at `center`.
    pub fn grid(self: *GizmoService, center: [3]f32, cell_count: [2]u32, spacing: [2]f32, color: [4]f32) void {
        const nx = @max(cell_count[0], 1);
        const nz = @max(cell_count[1], 1);
        const half_w = @as(f32, @floatFromInt(nx)) * spacing[0] * 0.5;
        const half_d = @as(f32, @floatFromInt(nz)) * spacing[1] * 0.5;

        for (0..nx + 1) |ix| {
            const x = center[0] - half_w + @as(f32, @floatFromInt(ix)) * spacing[0];
            self.line(.{ x, center[1], center[2] - half_d }, .{ x, center[1], center[2] + half_d }, color);
        }
        for (0..nz + 1) |iz| {
            const z = center[2] - half_d + @as(f32, @floatFromInt(iz)) * spacing[1];
            self.line(.{ center[0] - half_w, center[1], z }, .{ center[0] + half_w, center[1], z }, color);
        }
    }
};

fn dist3(a: [3]f32, b: [3]f32) f32 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    const dz = b[2] - a[2];
    return @sqrt(dx * dx + dy * dy + dz * dz);
}

fn lerp3(a: [3]f32, b: [3]f32, t: f32) [3]f32 {
    return .{
        a[0] + (b[0] - a[0]) * t,
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
    };
}

fn cross3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

fn add3(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

fn scale3(v: [3]f32, factor: f32) [3]f32 {
    return .{ v[0] * factor, v[1] * factor, v[2] * factor };
}

fn offset3(origin: [3]f32, u: [3]f32, x: f32, v: [3]f32, y: f32) [3]f32 {
    return add3(origin, add3(scale3(u, x), scale3(v, y)));
}

/// Two unit vectors perpendicular to the unit vector `axis` and to each other.
fn planeBasis(axis: [3]f32) [2][3]f32 {
    const ref: [3]f32 = if (@abs(axis[1]) < 0.9) .{ 0, 1, 0 } else .{ 1, 0, 0 };
    const u = normalize3(cross3(axis, ref));
    return .{ u, cross3(axis, u) };
}

/// Inverse of a column-major matrix by Gauss-Jordan elimination, or null when it is singular.
fn inverse4(m: [16]f32) ?[16]f32 {
    var a: [4][8]f64 = undefined;
    for (0..4) |row| for (0..4) |col| {
        a[row][col] = m[col * 4 + row];
        a[row][4 + col] = if (row == col) 1 else 0;
    };
    for (0..4) |col| {
        var pivot = col;
        for (col + 1..4) |row| if (@abs(a[row][col]) > @abs(a[pivot][col])) {
            pivot = row;
        };
        // Written so that NaN counts as singular.
        if (!(@abs(a[pivot][col]) > 1e-12)) return null;
        std.mem.swap([8]f64, &a[col], &a[pivot]);
        const divisor = a[col][col];
        for (&a[col]) |*value| value.* /= divisor;
        for (0..4) |row| if (row != col) {
            const factor = a[row][col];
            for (&a[row], a[col]) |*value, base| value.* -= factor * base;
        };
    }
    var out: [16]f32 = undefined;
    for (0..4) |row| for (0..4) |col| {
        out[col * 4 + row] = @floatCast(a[row][4 + col]);
    };
    return out;
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn normalize3(v: [3]f32) [3]f32 {
    const len = @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
    if (len < 1e-6) return .{ 0, 1, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

fn extractGizmosSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(GizmoService) orelse return;
    defer {
        svc.last_frame_depth_vertices = svc.depth_vertices.items.len;
        svc.last_frame_xray_vertices = svc.xray_vertices.items.len + svc.solid_xray_vertices.items.len;
        svc.clearFrame();
    }

    if (!svc.config.enabled) return;
    if (svc.depth_vertices.items.len == 0 and svc.xray_vertices.items.len == 0 and
        svc.solid_xray_vertices.items.len == 0 and svc.billboards.items.len == 0) return;

    const be = svc.backend orelse return;
    const cam_svc = ctx.resources.get(camera.CameraService) orelse return;
    const active = cam_svc.sortedActiveCameras();
    if (active.len == 0) return;
    const computed = &active[active.len - 1].computed;
    const vp = computed.clip_from_world;
    const world_from_view = computed.world_from_view;
    svc.expandBillboards(world_from_view[0..3].*, world_from_view[4..7].*);

    try be.submitGizmos(be.ctx, .{
        .view_proj = vp,
        .line_width = svc.config.line.width,
        .depth_bias = svc.config.depth_bias,
        .depth_runs = svc.depth_runs.items,
        .xray_runs = svc.xray_runs.items,
    }, svc.depth_vertices.items, svc.xray_vertices.items, svc.solid_xray_vertices.items);
}

fn buildGizmosModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const owns_service = !app.resources.contains(GizmoService);
    if (owns_service) {
        var service = GizmoService.init(app.allocator);
        var transferred = false;
        errdefer if (!transferred) service.deinit();
        try app.resources.insert(GizmoService, service);
        transferred = true;
    }
    var ownership_transferred = false;
    errdefer {
        if (owns_service and !ownership_transferred) _ = app.resources.remove(GizmoService);
    }
    try app.resources.insert(GizmoModuleOwnership, .{ .owns_service = owns_service });
    ownership_transferred = true;

    const svc = app.resources.get(GizmoService).?;
    try app.services.register(.{
        .capability = "engine.gizmos",
        .major_version = 1,
        .provider_id = "official.gizmos",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(GizmoService),
    });
    try app.addSystem(.{
        .name = "gizmos.extract",
        .stage = .render_extract,
        .run = extractGizmosSystem,
    });
}

fn stopGizmosModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    if (app.resources.get(GizmoModuleOwnership)) |ownership| {
        const owns_service = ownership.owns_service;
        _ = app.resources.remove(GizmoModuleOwnership);
        if (owns_service) _ = app.resources.remove(GizmoService);
    }
}

/// Returns the `official.gizmos` module providing `engine.gizmos/1`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.gizmos",
            .version = "0.1.0",
            .provides_capabilities = &.{"engine.gizmos/1"},
            .required_capabilities = &.{"engine.camera/1"},
        },
        .build = buildGizmosModule,
        .rollback = stopGizmosModule,
        .stop = stopGizmosModule,
    };
}

test "gizmos module shutdown preserves a service it did not create" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.resources.insert(GizmoService, GizmoService.init(app.allocator));
    const original = app.resources.get(GizmoService).?;
    try buildGizmosModule(&app);
    stopGizmosModule(&app);

    try std.testing.expect(app.resources.get(GizmoService) == original);
}

test "gizmos module shutdown releases a service it created" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try buildGizmosModule(&app);
    try std.testing.expect(app.resources.contains(GizmoService));
    stopGizmosModule(&app);

    try std.testing.expect(!app.resources.contains(GizmoService));
}
