//! General 2D Retained-Command Canvas (`UiCanvas`) for `ui_core`.
//!
//! Provides a lightweight, stateful 2D drawing API that emits backend-neutral
//! `graphics.DrawCommand` entries into an `std.ArrayList(graphics.DrawCommand)`.
//! Mesh-based commands (`DrawCommand.mesh_2d`) allocate their vertex and index
//! slices from the canvas `allocator`, which is expected to outlive command
//! consumption (typically a per-frame arena).

const std = @import("std");
const graphics = @import("graphics");

/// Maximum number of nested `save()` / `restore()` states supported by `UiCanvas`.
pub const MAX_STATE_DEPTH: usize = 32;

/// Maximum tessellation segments per curve, arc, or line to prevent OOM or hangs.
pub const MAX_TESSELLATION_STEPS: usize = 512;

/// Default miter-length-to-half-width ratio before `LineJoin.miter` falls back to bevel.
const DEFAULT_MITER_LIMIT: f32 = 4.0;

/// Saved 2D affine transformation, opacity, and clip-depth state on `UiCanvas`.
pub const CanvasState = struct {
    /// 2D affine matrix `[a, b, c, d, tx, ty]` mapping `(x, y)` to
    /// `(a*x + c*y + tx, b*x + d*y + ty)`.
    matrix: [6]f32 = .{ 1.0, 0.0, 0.0, 1.0, 0.0, 0.0 },
    /// Multiplicative opacity in `[0.0, 1.0]`.
    opacity: f32 = 1.0,
    /// Number of active clip rectangles pushed at or below this state level.
    clip_depth: usize = 0,
    /// Clip depth recorded when this state was saved via `save()`.
    clip_depth_at_save: usize = 0,
};

/// Errors returned by `UiCanvas` state, clip stack, and path operations.
pub const CanvasError = error{
    /// `restore()` was called when the state stack was empty.
    StateStackUnderflow,
    /// `save()` exceeded the maximum state stack capacity.
    StateStackOverflow,
    /// `popClip()` was called when no clip rectangle was active above the current `save()` floor.
    ClipStackUnderflow,
} || std.mem.Allocator.Error;

/// Stroke endpoint cap style for `UiCanvas.strokePath`.
pub const LineCap = enum {
    butt,
    round,
    square,
};

/// Stroke corner join style for `UiCanvas.strokePath`.
pub const LineJoin = enum {
    miter,
    bevel,
    round,
};

/// Individual vector path segment stored inside `Path2D`.
pub const PathCommand = union(enum) {
    move_to: [2]f32,
    line_to: [2]f32,
    quadratic_to: struct { cx: f32, cy: f32, x: f32, y: f32 },
    cubic_to: struct { c1x: f32, c1y: f32, c2x: f32, c2y: f32, x: f32, y: f32 },
    arc: struct { cx: f32, cy: f32, radius: f32, start_rad: f32, end_rad: f32 },
    close: void,
};

/// Retained 2D vector path builder consumed by `UiCanvas.fillPath` and `UiCanvas.strokePath`.
pub const Path2D = struct {
    allocator: std.mem.Allocator,
    commands: std.ArrayList(PathCommand) = .empty,

    /// Initializes an empty `Path2D` backed by `allocator`.
    pub fn init(allocator: std.mem.Allocator) Path2D {
        return .{ .allocator = allocator };
    }

    /// Frees all memory owned by this path.
    pub fn deinit(self: *Path2D) void {
        self.commands.deinit(self.allocator);
    }

    /// Removes all recorded path commands while retaining capacity.
    pub fn clear(self: *Path2D) void {
        self.commands.clearRetainingCapacity();
    }

    /// Starts a new subpath at `(x, y)`. Ignores non-finite coordinates.
    pub fn moveTo(self: *Path2D, x: f32, y: f32) CanvasError!void {
        if (!allFinite(&.{ x, y })) return;
        try self.commands.append(self.allocator, .{ .move_to = .{ x, y } });
    }

    /// Appends a straight line segment to `(x, y)`. Ignores non-finite coordinates.
    pub fn lineTo(self: *Path2D, x: f32, y: f32) CanvasError!void {
        if (!allFinite(&.{ x, y })) return;
        try self.commands.append(self.allocator, .{ .line_to = .{ x, y } });
    }

    /// Appends a quadratic Bezier curve through control `(cx, cy)` to `(x, y)`.
    pub fn quadraticTo(self: *Path2D, cx: f32, cy: f32, x: f32, y: f32) CanvasError!void {
        if (!allFinite(&.{ cx, cy, x, y })) return;
        try self.commands.append(self.allocator, .{ .quadratic_to = .{ .cx = cx, .cy = cy, .x = x, .y = y } });
    }

    /// Appends a cubic Bezier curve through `(c1x, c1y)` and `(c2x, c2y)` to `(x, y)`.
    pub fn cubicTo(self: *Path2D, c1x: f32, c1y: f32, c2x: f32, c2y: f32, x: f32, y: f32) CanvasError!void {
        if (!allFinite(&.{ c1x, c1y, c2x, c2y, x, y })) return;
        try self.commands.append(self.allocator, .{ .cubic_to = .{
            .c1x = c1x,
            .c1y = c1y,
            .c2x = c2x,
            .c2y = c2y,
            .x = x,
            .y = y,
        } });
    }

    /// Appends a circular arc centered at `(cx, cy)` with `radius` from `start_rad` to `end_rad`.
    pub fn arc(self: *Path2D, cx: f32, cy: f32, radius: f32, start_rad: f32, end_rad: f32) CanvasError!void {
        if (!allFinite(&.{ cx, cy, radius, start_rad, end_rad }) or radius <= 0.0) return;
        try self.commands.append(self.allocator, .{ .arc = .{
            .cx = cx,
            .cy = cy,
            .radius = radius,
            .start_rad = start_rad,
            .end_rad = end_rad,
        } });
    }

    /// Closes the current subpath back to its starting point.
    pub fn close(self: *Path2D) CanvasError!void {
        try self.commands.append(self.allocator, .{ .close = {} });
    }
};

/// Stateful 2D canvas that appends `graphics.DrawCommand` entries to an output list.
pub const UiCanvas = struct {
    /// Allocator used when appending to `out_cmds` and allocating `mesh_2d` geometry buffers.
    allocator: std.mem.Allocator,
    /// Destination command buffer.
    out_cmds: *std.ArrayList(graphics.DrawCommand),
    /// Current active transform, opacity, and clip depth.
    state: CanvasState = .{},
    /// Fixed-capacity stack of saved states.
    stack: [MAX_STATE_DEPTH]CanvasState = undefined,
    /// Current number of entries on `stack`.
    stack_len: usize = 0,

    /// Initializes a `UiCanvas` writing into `out_cmds` using `allocator`.
    pub fn init(allocator: std.mem.Allocator, out_cmds: *std.ArrayList(graphics.DrawCommand)) UiCanvas {
        return .{
            .allocator = allocator,
            .out_cmds = out_cmds,
        };
    }

    /// Pushes the current `CanvasState` onto the state stack and records the clip floor.
    pub fn save(self: *UiCanvas) CanvasError!void {
        if (self.stack_len >= MAX_STATE_DEPTH) return error.StateStackOverflow;
        var saved = self.state;
        saved.clip_depth_at_save = self.state.clip_depth;
        self.stack[self.stack_len] = saved;
        self.stack_len += 1;
    }

    /// Restores the most recently saved `CanvasState`, popping any excess clips pushed since `save()`.
    pub fn restore(self: *UiCanvas) CanvasError!void {
        if (self.stack_len == 0) return error.StateStackUnderflow;
        const prev = self.stack[self.stack_len - 1];
        while (self.state.clip_depth > prev.clip_depth_at_save) {
            try self.out_cmds.append(self.allocator, .{ .clip_pop = {} });
            self.state.clip_depth -= 1;
        }
        self.stack_len -= 1;
        self.state = prev;
    }

    /// Returns the minimum clip depth protected by the top saved state (or `0`).
    pub fn clipFloor(self: *const UiCanvas) usize {
        if (self.stack_len == 0) return 0;
        return self.stack[self.stack_len - 1].clip_depth_at_save;
    }

    /// Translates subsequent drawing operations by `(dx, dy)` in current transformed coordinates.
    pub fn translate(self: *UiCanvas, dx: f32, dy: f32) void {
        if (!allFinite(&.{ dx, dy })) return;
        self.transform(1.0, 0.0, 0.0, 1.0, dx, dy);
    }

    /// Scales subsequent drawing operations by `(sx, sy)`.
    pub fn scale(self: *UiCanvas, sx: f32, sy: f32) void {
        if (!allFinite(&.{ sx, sy })) return;
        self.transform(sx, 0.0, 0.0, sy, 0.0, 0.0);
    }

    /// Rotates subsequent drawing operations by `rad` radians.
    pub fn rotate(self: *UiCanvas, rad: f32) void {
        if (!std.math.isFinite(rad)) return;
        const c = @cos(rad);
        const s = @sin(rad);
        self.transform(c, s, -s, c, 0.0, 0.0);
    }

    /// Post-multiplies the current 2D affine matrix by `[a, b, c, d, tx, ty]`.
    pub fn transform(self: *UiCanvas, a: f32, b: f32, c: f32, d: f32, tx: f32, ty: f32) void {
        if (!allFinite(&.{ a, b, c, d, tx, ty })) return;
        const m = self.state.matrix;
        self.state.matrix = .{
            m[0] * a + m[2] * b,
            m[1] * a + m[3] * b,
            m[0] * c + m[2] * d,
            m[1] * c + m[3] * d,
            m[0] * tx + m[2] * ty + m[4],
            m[1] * tx + m[3] * ty + m[5],
        };
    }

    /// Sets the active opacity multiplier, clamped to `[0.0, 1.0]`.
    pub fn setOpacity(self: *UiCanvas, alpha: f32) void {
        if (!std.math.isFinite(alpha)) return;
        self.state.opacity = std.math.clamp(alpha, 0.0, 1.0);
    }

    /// Pushes a transformed axis-aligned clip bounding box onto the command buffer.
    pub fn pushClip(self: *UiCanvas, x: f32, y: f32, w: f32, h: f32) CanvasError!void {
        if (!allFinite(&.{ x, y, w, h })) return;
        const cw = @max(0.0, w);
        const ch = @max(0.0, h);
        const p0 = self.transformPoint(x, y);
        const p1 = self.transformPoint(x + cw, y);
        const p2 = self.transformPoint(x, y + ch);
        const p3 = self.transformPoint(x + cw, y + ch);
        const min_x = @min(@min(p0[0], p1[0]), @min(p2[0], p3[0]));
        const min_y = @min(@min(p0[1], p1[1]), @min(p2[1], p3[1]));
        const max_x = @max(@max(p0[0], p1[0]), @max(p2[0], p3[0]));
        const max_y = @max(@max(p0[1], p1[1]), @max(p2[1], p3[1]));
        try self.out_cmds.append(self.allocator, .{
            .clip_push = .{
                .x = min_x,
                .y = min_y,
                .width = @max(0.0, max_x - min_x),
                .height = @max(0.0, max_y - min_y),
            },
        });
        self.state.clip_depth += 1;
    }

    /// Pops the most recently pushed clip rectangle, refusing to pop across a `save()` boundary.
    pub fn popClip(self: *UiCanvas) CanvasError!void {
        if (self.state.clip_depth <= self.clipFloor()) return error.ClipStackUnderflow;
        try self.out_cmds.append(self.allocator, .{ .clip_pop = {} });
        self.state.clip_depth -= 1;
    }

    /// Emits a filled rectangle (`DrawCommand.rect` when axis-aligned, `DrawCommand.mesh_2d` when rotated/skewed).
    pub fn fillRect(self: *UiCanvas, x: f32, y: f32, w: f32, h: f32, color: graphics.Color) CanvasError!void {
        if (!allFinite(&.{ x, y, w, h }) or !colorFinite(color)) return;
        if (w <= 0.0 or h <= 0.0) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;

        if (self.isAxisAlignedPositive()) {
            const p = self.transformPoint(x, y);
            try self.out_cmds.append(self.allocator, .{
                .rect = .{
                    .x = p[0],
                    .y = p[1],
                    .width = @max(0.0, w * self.state.matrix[0]),
                    .height = @max(0.0, h * self.state.matrix[3]),
                    .color = col,
                },
            });
            return;
        }

        const quad = [_][2]f32{
            .{ x, y },
            .{ x + w, y },
            .{ x + w, y + h },
            .{ x, y + h },
        };
        try self.emitQuadMesh(&quad, col);
    }

    /// Emits a stroked rectangle outline with the given `thickness`.
    pub fn strokeRect(self: *UiCanvas, x: f32, y: f32, w: f32, h: f32, thickness: f32, color: graphics.Color) CanvasError!void {
        if (!allFinite(&.{ x, y, w, h, thickness }) or !colorFinite(color)) return;
        if (thickness <= 0.0 or w <= 0.0 or h <= 0.0) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;
        try self.fillRect(x, y, w, thickness, color);
        try self.fillRect(x, y + h - thickness, w, thickness, color);
        try self.fillRect(x, y + thickness, thickness, @max(0.0, h - thickness * 2.0), color);
        try self.fillRect(x + w - thickness, y + thickness, thickness, @max(0.0, h - thickness * 2.0), color);
    }

    /// Emits a filled rounded rectangle with uniform corner `radius`.
    pub fn fillRoundedRect(self: *UiCanvas, x: f32, y: f32, w: f32, h: f32, radius: f32, color: graphics.Color) CanvasError!void {
        if (!allFinite(&.{ x, y, w, h, radius }) or !colorFinite(color)) return;
        if (w <= 0.0 or h <= 0.0 or radius < 0.0) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;
        const sx = std.math.hypot(self.state.matrix[0], self.state.matrix[1]);
        const sy = std.math.hypot(self.state.matrix[2], self.state.matrix[3]);
        const r = @max(0.0, radius) * @min(sx, sy);
        const p = self.transformPoint(x, y);
        try self.out_cmds.append(self.allocator, .{
            .rounded_rect = .{
                .x = p[0],
                .y = p[1],
                .width = @max(0.0, w * sx),
                .height = @max(0.0, h * sy),
                .color = col,
                .corner_radii = .{ r, r, r, r },
            },
        });
    }

    /// Emits a line segment from `(x0, y0)` to `(x1, y1)` using `DrawCommand.rect` segments.
    pub fn drawLine(self: *UiCanvas, x0: f32, y0: f32, x1: f32, y1: f32, thickness: f32, color: graphics.Color) CanvasError!void {
        if (!allFinite(&.{ x0, y0, x1, y1, thickness }) or !colorFinite(color)) return;
        if (thickness <= 0.0) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;
        const t = @max(1.0, thickness);
        const dx = x1 - x0;
        const dy = y1 - y0;
        const dist = @sqrt(dx * dx + dy * dy);
        if (dist <= 0.0001) {
            try self.fillRect(x0 - t * 0.5, y0 - t * 0.5, t, t, color);
            return;
        }
        // Axis-aligned fast path
        if (@abs(dy) <= 0.0001) {
            const min_x = @min(x0, x1);
            try self.fillRect(min_x, y0 - t * 0.5, @abs(dx), t, color);
            return;
        }
        if (@abs(dx) <= 0.0001) {
            const min_y = @min(y0, y1);
            try self.fillRect(x0 - t * 0.5, min_y, t, @abs(dy), color);
            return;
        }
        // Stepped quad segments along the line (inclusive of both endpoints)
        const raw_steps: usize = @max(1, @as(usize, @intFromFloat(@ceil(dist / @max(1.0, t * 0.5)))));
        const steps = @min(MAX_TESSELLATION_STEPS, raw_steps);
        const inv_steps = 1.0 / @as(f32, @floatFromInt(steps));
        for (0..steps + 1) |i| {
            const f = @as(f32, @floatFromInt(i)) * inv_steps;
            const px = x0 + dx * f;
            const py = y0 + dy * f;
            try self.fillRect(px - t * 0.5, py - t * 0.5, t, t, color);
        }
    }

    /// Emits a smooth filled circle using a `DrawCommand.rounded_rect` with corner radius equal to `radius`.
    pub fn drawCircle(self: *UiCanvas, cx: f32, cy: f32, radius: f32, segments: u32, color: graphics.Color) CanvasError!void {
        if (!allFinite(&.{ cx, cy, radius }) or !colorFinite(color)) return;
        if (radius <= 0.0 or segments == 0) return;
        try self.fillRoundedRect(cx - radius, cy - radius, radius * 2.0, radius * 2.0, radius, color);
    }

    /// Emits a circular arc from `start_rad` to `end_rad` using at most `MAX_TESSELLATION_STEPS` segments.
    pub fn drawArc(
        self: *UiCanvas,
        cx: f32,
        cy: f32,
        radius: f32,
        start_rad: f32,
        end_rad: f32,
        segments: u32,
        thickness: f32,
        color: graphics.Color,
    ) CanvasError!void {
        if (!allFinite(&.{ cx, cy, radius, start_rad, end_rad, thickness }) or !colorFinite(color)) return;
        if (radius <= 0.0 or thickness <= 0.0 or segments == 0) return;
        const n = @min(MAX_TESSELLATION_STEPS, @as(usize, @max(1, segments)));
        const span = end_rad - start_rad;
        const step = span / @as(f32, @floatFromInt(n));
        var prev_x = cx + @cos(start_rad) * radius;
        var prev_y = cy + @sin(start_rad) * radius;
        for (1..n + 1) |i| {
            const ang = start_rad + @as(f32, @floatFromInt(i)) * step;
            const nx = cx + @cos(ang) * radius;
            const ny = cy + @sin(ang) * radius;
            if (thickness >= 2.0) {
                const dx = nx - prev_x;
                const dy = ny - prev_y;
                const dist = @sqrt(dx * dx + dy * dy);
                const raw_sub: usize = @max(1, @as(usize, @intFromFloat(@ceil(dist / @max(1.0, thickness * 0.25)))));
                const sub_steps = @min(MAX_TESSELLATION_STEPS, raw_sub);
                const inv_sub = 1.0 / @as(f32, @floatFromInt(sub_steps));
                for (0..sub_steps + 1) |si| {
                    const sf = @as(f32, @floatFromInt(si)) * inv_sub;
                    const px = prev_x + dx * sf;
                    const py = prev_y + dy * sf;
                    try self.fillRoundedRect(px - thickness * 0.5, py - thickness * 0.5, thickness, thickness, thickness * 0.5, color);
                }
            } else {
                try self.drawLine(prev_x, prev_y, nx, ny, thickness, color);
            }
            prev_x = nx;
            prev_y = ny;
        }
    }

    /// Emits a quadratic Bezier curve from `(p0x, p0y)` through control `(p1x, p1y)` to `(p2x, p2y)`.
    pub fn drawBezierQuadratic(
        self: *UiCanvas,
        p0x: f32,
        p0y: f32,
        p1x: f32,
        p1y: f32,
        p2x: f32,
        p2y: f32,
        segments: u32,
        thickness: f32,
        color: graphics.Color,
    ) CanvasError!void {
        if (!allFinite(&.{ p0x, p0y, p1x, p1y, p2x, p2y, thickness }) or !colorFinite(color)) return;
        if (thickness <= 0.0 or segments == 0) return;
        const n = @min(MAX_TESSELLATION_STEPS, @as(usize, @max(1, segments)));
        const inv_n = 1.0 / @as(f32, @floatFromInt(n));
        var prev_x = p0x;
        var prev_y = p0y;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) * inv_n;
            const u = 1.0 - t;
            const nx = u * u * p0x + 2.0 * u * t * p1x + t * t * p2x;
            const ny = u * u * p0y + 2.0 * u * t * p1y + t * t * p2y;
            try self.drawLine(prev_x, prev_y, nx, ny, thickness, color);
            prev_x = nx;
            prev_y = ny;
        }
    }

    /// Emits a cubic Bezier curve from `p0` through controls `p1`, `p2` to `p3`.
    pub fn drawBezierCubic(
        self: *UiCanvas,
        p0x: f32,
        p0y: f32,
        p1x: f32,
        p1y: f32,
        p2x: f32,
        p2y: f32,
        p3x: f32,
        p3y: f32,
        segments: u32,
        thickness: f32,
        color: graphics.Color,
    ) CanvasError!void {
        if (!allFinite(&.{ p0x, p0y, p1x, p1y, p2x, p2y, p3x, p3y, thickness }) or !colorFinite(color)) return;
        if (thickness <= 0.0 or segments == 0) return;
        const n = @min(MAX_TESSELLATION_STEPS, @as(usize, @max(1, segments)));
        const inv_n = 1.0 / @as(f32, @floatFromInt(n));
        var prev_x = p0x;
        var prev_y = p0y;
        for (1..n + 1) |i| {
            const t = @as(f32, @floatFromInt(i)) * inv_n;
            const u = 1.0 - t;
            const u_sq = u * u;
            const t_sq = t * t;
            const nx = u_sq * u * p0x + 3.0 * u_sq * t * p1x + 3.0 * u * t_sq * p2x + t_sq * t * p3x;
            const ny = u_sq * u * p0y + 3.0 * u_sq * t * p1y + 3.0 * u * t_sq * p2y + t_sq * t * p3y;
            try self.drawLine(prev_x, prev_y, nx, ny, thickness, color);
            prev_x = nx;
            prev_y = ny;
        }
    }

    /// Emits a filled triangle as a `DrawCommand.mesh_2d` with transformed `MeshVertex2D` vertices.
    pub fn fillTriangle(
        self: *UiCanvas,
        x0: f32,
        y0: f32,
        x1: f32,
        y1: f32,
        x2: f32,
        y2: f32,
        color: graphics.Color,
    ) CanvasError!void {
        if (!allFinite(&.{ x0, y0, x1, y1, x2, y2 }) or !colorFinite(color)) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;

        const p0 = self.transformPoint(x0, y0);
        const p1 = self.transformPoint(x1, y1);
        const p2 = self.transformPoint(x2, y2);

        const verts = try self.allocator.alloc(graphics.MeshVertex2D, 3);
        errdefer self.allocator.free(verts);
        const indices = try self.allocator.alloc(u32, 3);
        errdefer self.allocator.free(indices);

        verts[0] = makeVertex(p0[0], p0[1], col);
        verts[1] = makeVertex(p1[0], p1[1], col);
        verts[2] = makeVertex(p2[0], p2[1], col);
        indices[0] = 0;
        indices[1] = 1;
        indices[2] = 2;

        try self.out_cmds.append(self.allocator, .{
            .mesh_2d = .{
                .vertices = verts,
                .indices = indices,
            },
        });
    }

    /// Triangulates a simple polygon (convex or concave) via ear-clipping and emits a single `DrawCommand.mesh_2d`.
    pub fn fillPolygon(self: *UiCanvas, points: []const [2]f32, color: graphics.Color) CanvasError!void {
        if (points.len < 3 or !colorFinite(color)) return;
        for (points) |pt| {
            if (!allFinite(&pt)) return;
        }
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;

        var verts: std.ArrayList(graphics.MeshVertex2D) = .empty;
        defer verts.deinit(self.allocator);
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(self.allocator);

        try self.triangulatePolygonInto(points, col, &verts, &indices);
        if (indices.items.len == 0) return;

        try self.emitMeshBuffers(&verts, &indices);
    }

    /// Tessellates and fills all subpaths of `path` into a single batched `DrawCommand.mesh_2d`.
    pub fn fillPath(self: *UiCanvas, path: *const Path2D, color: graphics.Color) CanvasError!void {
        if (path.commands.items.len == 0 or !colorFinite(color)) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;

        var subpaths = try flattenPath(self.allocator, path);
        defer freeSubpaths(self.allocator, &subpaths);

        var verts: std.ArrayList(graphics.MeshVertex2D) = .empty;
        defer verts.deinit(self.allocator);
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(self.allocator);

        for (subpaths.items) |sp| {
            if (sp.points.items.len < 3) continue;
            try self.triangulatePolygonInto(sp.points.items, col, &verts, &indices);
        }
        if (indices.items.len == 0) return;

        try self.emitMeshBuffers(&verts, &indices);
    }

    /// Tessellates and strokes all subpaths of `path` into a single batched `DrawCommand.mesh_2d` of triangles.
    pub fn strokePath(
        self: *UiCanvas,
        path: *const Path2D,
        thickness: f32,
        cap: LineCap,
        join: LineJoin,
        color: graphics.Color,
    ) CanvasError!void {
        if (path.commands.items.len == 0 or !std.math.isFinite(thickness) or thickness <= 0.0 or !colorFinite(color)) return;
        const col = self.applyOpacity(color);
        if (col.a <= 0.0) return;

        var subpaths = try flattenPath(self.allocator, path);
        defer freeSubpaths(self.allocator, &subpaths);

        var verts: std.ArrayList(graphics.MeshVertex2D) = .empty;
        defer verts.deinit(self.allocator);
        var indices: std.ArrayList(u32) = .empty;
        defer indices.deinit(self.allocator);

        const half_w = thickness * 0.5;
        for (subpaths.items) |sp| {
            try self.strokeSubpathInto(sp.points.items, sp.closed, half_w, cap, join, col, &verts, &indices);
        }
        if (indices.items.len == 0) return;

        try self.emitMeshBuffers(&verts, &indices);
    }

    // -------------------------------------------------------------------------
    // Internal transform, geometry, and mesh helpers
    // -------------------------------------------------------------------------

    fn isAxisAlignedPositive(self: *const UiCanvas) bool {
        const m = self.state.matrix;
        return @abs(m[1]) <= 1e-6 and @abs(m[2]) <= 1e-6 and m[0] >= 0.0 and m[3] >= 0.0;
    }

    fn transformPoint(self: *const UiCanvas, x: f32, y: f32) [2]f32 {
        const m = self.state.matrix;
        return .{
            m[0] * x + m[2] * y + m[4],
            m[1] * x + m[3] * y + m[5],
        };
    }

    fn applyOpacity(self: *const UiCanvas, color: graphics.Color) graphics.Color {
        return .{
            .r = color.r,
            .g = color.g,
            .b = color.b,
            .a = color.a * self.state.opacity,
        };
    }

    fn emitQuadMesh(self: *UiCanvas, corners: *const [4][2]f32, col: graphics.Color) CanvasError!void {
        const verts = try self.allocator.alloc(graphics.MeshVertex2D, 4);
        errdefer self.allocator.free(verts);
        const indices = try self.allocator.alloc(u32, 6);
        errdefer self.allocator.free(indices);

        for (corners, 0..) |pt, i| {
            const tp = self.transformPoint(pt[0], pt[1]);
            verts[i] = makeVertex(tp[0], tp[1], col);
        }
        indices[0..6].* = .{ 0, 1, 2, 0, 2, 3 };

        try self.out_cmds.append(self.allocator, .{
            .mesh_2d = .{
                .vertices = verts,
                .indices = indices,
            },
        });
    }

    fn emitMeshBuffers(
        self: *UiCanvas,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        const owned_verts = try verts.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_verts);
        const owned_indices = try indices.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(owned_indices);

        try self.out_cmds.append(self.allocator, .{
            .mesh_2d = .{
                .vertices = owned_verts,
                .indices = owned_indices,
            },
        });
    }

    fn appendTransformedVertex(
        self: *const UiCanvas,
        x: f32,
        y: f32,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
    ) CanvasError!u32 {
        const tp = self.transformPoint(x, y);
        const idx: u32 = @intCast(verts.items.len);
        try verts.append(self.allocator, makeVertex(tp[0], tp[1], col));
        return idx;
    }

    fn triangulatePolygonInto(
        self: *const UiCanvas,
        raw_points: []const [2]f32,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        var clean: std.ArrayList([2]f32) = .empty;
        defer clean.deinit(self.allocator);

        for (raw_points) |pt| {
            if (clean.items.len == 0 or distSq(clean.items[clean.items.len - 1], pt) > 1e-10) {
                try clean.append(self.allocator, pt);
            }
        }
        if (clean.items.len >= 2 and distSq(clean.items[0], clean.items[clean.items.len - 1]) <= 1e-10) {
            _ = clean.pop();
        }
        if (clean.items.len < 3) return;

        var area2: f32 = 0.0;
        for (0..clean.items.len) |i| {
            const a = clean.items[i];
            const b = clean.items[(i + 1) % clean.items.len];
            area2 += a[0] * b[1] - b[0] * a[1];
        }
        if (@abs(area2) <= 1e-6) return;

        const base_vert: u32 = @intCast(verts.items.len);
        for (clean.items) |pt| {
            const tp = self.transformPoint(pt[0], pt[1]);
            try verts.append(self.allocator, makeVertex(tp[0], tp[1], col));
        }

        var rem: std.ArrayList(u32) = .empty;
        defer rem.deinit(self.allocator);
        try rem.ensureTotalCapacity(self.allocator, clean.items.len);

        if (area2 > 0.0) {
            for (0..clean.items.len) |i| {
                rem.appendAssumeCapacity(@intCast(i));
            }
        } else {
            var i: usize = clean.items.len;
            while (i > 0) {
                i -= 1;
                rem.appendAssumeCapacity(@intCast(i));
            }
        }

        var guard: usize = 0;
        const max_guard = rem.items.len * rem.items.len;
        while (rem.items.len > 3 and guard < max_guard) : (guard += 1) {
            const n = rem.items.len;
            var ear_found = false;
            for (0..n) |i| {
                const i_prev = rem.items[(i + n - 1) % n];
                const i_curr = rem.items[i];
                const i_next = rem.items[(i + 1) % n];
                const a = clean.items[i_prev];
                const b = clean.items[i_curr];
                const c = clean.items[i_next];

                if (cross2(a, b, c) <= 1e-6) continue;

                var contains_other = false;
                for (rem.items) |other| {
                    if (other == i_prev or other == i_curr or other == i_next) continue;
                    if (pointInTriangle(clean.items[other], a, b, c)) {
                        contains_other = true;
                        break;
                    }
                }
                if (contains_other) continue;

                try indices.append(self.allocator, base_vert + i_prev);
                try indices.append(self.allocator, base_vert + i_curr);
                try indices.append(self.allocator, base_vert + i_next);
                _ = rem.orderedRemove(i);
                ear_found = true;
                break;
            }
            if (!ear_found) break;
        }

        // Emit remaining triangle or fan fallback for degenerate/self-intersecting input
        if (rem.items.len == 3) {
            try indices.append(self.allocator, base_vert + rem.items[0]);
            try indices.append(self.allocator, base_vert + rem.items[1]);
            try indices.append(self.allocator, base_vert + rem.items[2]);
        } else if (rem.items.len > 3) {
            const root = base_vert + rem.items[0];
            for (1..rem.items.len - 1) |i| {
                try indices.append(self.allocator, root);
                try indices.append(self.allocator, base_vert + rem.items[i]);
                try indices.append(self.allocator, base_vert + rem.items[i + 1]);
            }
        }
    }

    fn strokeSubpathInto(
        self: *const UiCanvas,
        raw_points: []const [2]f32,
        closed: bool,
        half_w: f32,
        cap: LineCap,
        join: LineJoin,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        var pts: std.ArrayList([2]f32) = .empty;
        defer pts.deinit(self.allocator);

        for (raw_points) |pt| {
            if (pts.items.len == 0 or distSq(pts.items[pts.items.len - 1], pt) > 1e-10) {
                try pts.append(self.allocator, pt);
            }
        }
        if (closed and pts.items.len >= 2 and distSq(pts.items[0], pts.items[pts.items.len - 1]) <= 1e-10) {
            _ = pts.pop();
        }
        if (pts.items.len == 0) return;

        if (pts.items.len == 1) {
            const p = pts.items[0];
            switch (cap) {
                .butt => {},
                .square => {
                    const c0 = try self.appendTransformedVertex(p[0] - half_w, p[1] - half_w, col, verts);
                    const c1 = try self.appendTransformedVertex(p[0] + half_w, p[1] - half_w, col, verts);
                    const c2 = try self.appendTransformedVertex(p[0] + half_w, p[1] + half_w, col, verts);
                    const c3 = try self.appendTransformedVertex(p[0] - half_w, p[1] + half_w, col, verts);
                    try appendTri(self.allocator, indices, c0, c1, c2);
                    try appendTri(self.allocator, indices, c0, c2, c3);
                },
                .round => try self.emitFanArc(p, half_w, 0.0, std.math.pi * 2.0, col, verts, indices),
            }
            return;
        }

        const is_closed_poly = closed and pts.items.len >= 3;
        const seg_count = if (is_closed_poly) pts.items.len else pts.items.len - 1;

        for (0..seg_count) |i| {
            const a = pts.items[i];
            const b = pts.items[(i + 1) % pts.items.len];
            const dir = normalizeOrZero(b[0] - a[0], b[1] - a[1]) orelse continue;
            const n = [2]f32{ -dir[1] * half_w, dir[0] * half_w };

            const v0 = try self.appendTransformedVertex(a[0] + n[0], a[1] + n[1], col, verts);
            const v1 = try self.appendTransformedVertex(a[0] - n[0], a[1] - n[1], col, verts);
            const v2 = try self.appendTransformedVertex(b[0] - n[0], b[1] - n[1], col, verts);
            const v3 = try self.appendTransformedVertex(b[0] + n[0], b[1] + n[1], col, verts);
            try appendTri(self.allocator, indices, v0, v1, v2);
            try appendTri(self.allocator, indices, v0, v2, v3);
        }

        // Line joins
        const join_start: usize = if (is_closed_poly) 0 else 1;
        const join_end: usize = if (is_closed_poly) pts.items.len else pts.items.len - 1;
        for (join_start..join_end) |i| {
            const prev = pts.items[(i + pts.items.len - 1) % pts.items.len];
            const curr = pts.items[i];
            const next = pts.items[(i + 1) % pts.items.len];
            const t_in = normalizeOrZero(curr[0] - prev[0], curr[1] - prev[1]) orelse continue;
            const t_out = normalizeOrZero(next[0] - curr[0], next[1] - curr[1]) orelse continue;
            try self.emitJoin(curr, t_in, t_out, half_w, join, col, verts, indices);
        }

        // Line caps for open subpaths
        if (!is_closed_poly) {
            if (normalizeOrZero(pts.items[1][0] - pts.items[0][0], pts.items[1][1] - pts.items[0][1])) |t0| {
                try self.emitCap(pts.items[0], .{ -t0[0], -t0[1] }, half_w, cap, col, verts, indices);
            }
            const last = pts.items.len - 1;
            if (normalizeOrZero(pts.items[last][0] - pts.items[last - 1][0], pts.items[last][1] - pts.items[last - 1][1])) |t_end| {
                try self.emitCap(pts.items[last], t_end, half_w, cap, col, verts, indices);
            }
        }
    }

    fn emitCap(
        self: *const UiCanvas,
        p: [2]f32,
        out_dir: [2]f32,
        half_w: f32,
        cap: LineCap,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        switch (cap) {
            .butt => {},
            .square => {
                const n = [2]f32{ -out_dir[1] * half_w, out_dir[0] * half_w };
                const d = [2]f32{ out_dir[0] * half_w, out_dir[1] * half_w };
                const v0 = try self.appendTransformedVertex(p[0] + n[0], p[1] + n[1], col, verts);
                const v1 = try self.appendTransformedVertex(p[0] - n[0], p[1] - n[1], col, verts);
                const v2 = try self.appendTransformedVertex(p[0] + d[0] - n[0], p[1] + d[1] - n[1], col, verts);
                const v3 = try self.appendTransformedVertex(p[0] + d[0] + n[0], p[1] + d[1] + n[1], col, verts);
                try appendTri(self.allocator, indices, v0, v1, v2);
                try appendTri(self.allocator, indices, v0, v2, v3);
            },
            .round => {
                const start_ang = std.math.atan2(out_dir[1], out_dir[0]) - std.math.pi * 0.5;
                try self.emitFanArc(p, half_w, start_ang, start_ang + std.math.pi, col, verts, indices);
            },
        }
    }

    fn emitJoin(
        self: *const UiCanvas,
        p: [2]f32,
        t_in: [2]f32,
        t_out: [2]f32,
        half_w: f32,
        join: LineJoin,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        const cross = t_in[0] * t_out[1] - t_in[1] * t_out[0];
        const dot = t_in[0] * t_out[0] + t_in[1] * t_out[1];
        if (@abs(cross) <= 1e-5 and dot > 0.0) return;

        const side: f32 = if (cross > 0.0) -1.0 else 1.0;
        const n_in = [2]f32{ -t_in[1] * side, t_in[0] * side };
        const n_out = [2]f32{ -t_out[1] * side, t_out[0] * side };
        const outer_in = [2]f32{ p[0] + n_in[0] * half_w, p[1] + n_in[1] * half_w };
        const outer_out = [2]f32{ p[0] + n_out[0] * half_w, p[1] + n_out[1] * half_w };

        switch (join) {
            .bevel => {
                const vc = try self.appendTransformedVertex(p[0], p[1], col, verts);
                const va = try self.appendTransformedVertex(outer_in[0], outer_in[1], col, verts);
                const vb = try self.appendTransformedVertex(outer_out[0], outer_out[1], col, verts);
                try appendTri(self.allocator, indices, vc, va, vb);
            },
            .miter => {
                const sum = normalizeOrZero(n_in[0] + n_out[0], n_in[1] + n_out[1]);
                if (sum) |miter_dir| {
                    const cos_half = miter_dir[0] * n_in[0] + miter_dir[1] * n_in[1];
                    if (cos_half > 1e-4) {
                        const miter_len = half_w / cos_half;
                        if (miter_len <= DEFAULT_MITER_LIMIT * half_w) {
                            const mp = [2]f32{ p[0] + miter_dir[0] * miter_len, p[1] + miter_dir[1] * miter_len };
                            const vc = try self.appendTransformedVertex(p[0], p[1], col, verts);
                            const va = try self.appendTransformedVertex(outer_in[0], outer_in[1], col, verts);
                            const vm = try self.appendTransformedVertex(mp[0], mp[1], col, verts);
                            const vb = try self.appendTransformedVertex(outer_out[0], outer_out[1], col, verts);
                            try appendTri(self.allocator, indices, vc, va, vm);
                            try appendTri(self.allocator, indices, vc, vm, vb);
                            return;
                        }
                    }
                }
                // Miter limit exceeded or 180-degree reversal: fall back to bevel
                const vc = try self.appendTransformedVertex(p[0], p[1], col, verts);
                const va = try self.appendTransformedVertex(outer_in[0], outer_in[1], col, verts);
                const vb = try self.appendTransformedVertex(outer_out[0], outer_out[1], col, verts);
                try appendTri(self.allocator, indices, vc, va, vb);
            },
            .round => {
                const a0 = std.math.atan2(n_in[1], n_in[0]);
                var a1 = std.math.atan2(n_out[1], n_out[0]);
                if (cross > 0.0) {
                    if (a1 < a0) a1 += std.math.pi * 2.0;
                } else {
                    if (a1 > a0) a1 -= std.math.pi * 2.0;
                }
                try self.emitFanArc(p, half_w, a0, a1, col, verts, indices);
            },
        }
    }

    fn emitFanArc(
        self: *const UiCanvas,
        center: [2]f32,
        radius: f32,
        start_rad: f32,
        end_rad: f32,
        col: graphics.Color,
        verts: *std.ArrayList(graphics.MeshVertex2D),
        indices: *std.ArrayList(u32),
    ) CanvasError!void {
        const span = end_rad - start_rad;
        const arc_len = @abs(span) * radius;
        const raw_steps: usize = @max(4, @as(usize, @intFromFloat(@ceil(arc_len / 2.0))));
        const steps = @min(MAX_TESSELLATION_STEPS, raw_steps);
        const step = span / @as(f32, @floatFromInt(steps));

        const c_idx = try self.appendTransformedVertex(center[0], center[1], col, verts);
        var prev_idx = try self.appendTransformedVertex(
            center[0] + @cos(start_rad) * radius,
            center[1] + @sin(start_rad) * radius,
            col,
            verts,
        );
        for (1..steps + 1) |i| {
            const ang = start_rad + @as(f32, @floatFromInt(i)) * step;
            const curr_idx = try self.appendTransformedVertex(
                center[0] + @cos(ang) * radius,
                center[1] + @sin(ang) * radius,
                col,
                verts,
            );
            try appendTri(self.allocator, indices, c_idx, prev_idx, curr_idx);
            prev_idx = curr_idx;
        }
    }
};

const Subpath = struct {
    points: std.ArrayList([2]f32) = .empty,
    closed: bool = false,
};

fn freeSubpaths(allocator: std.mem.Allocator, subpaths: *std.ArrayList(Subpath)) void {
    for (subpaths.items) |*sp| {
        sp.points.deinit(allocator);
    }
    subpaths.deinit(allocator);
}

fn flattenPath(allocator: std.mem.Allocator, path: *const Path2D) CanvasError!std.ArrayList(Subpath) {
    var subpaths: std.ArrayList(Subpath) = .empty;
    errdefer freeSubpaths(allocator, &subpaths);

    var cur_x: f32 = 0.0;
    var cur_y: f32 = 0.0;
    var has_cur = false;

    for (path.commands.items) |cmd| {
        switch (cmd) {
            .move_to => |pt| {
                try subpaths.append(allocator, .{});
                try subpaths.items[subpaths.items.len - 1].points.append(allocator, pt);
                cur_x = pt[0];
                cur_y = pt[1];
                has_cur = true;
            },
            .line_to => |pt| {
                if (!has_cur) {
                    try subpaths.append(allocator, .{});
                    has_cur = true;
                }
                try subpaths.items[subpaths.items.len - 1].points.append(allocator, pt);
                cur_x = pt[0];
                cur_y = pt[1];
            },
            .quadratic_to => |q| {
                if (!has_cur) {
                    try subpaths.append(allocator, .{});
                    try subpaths.items[subpaths.items.len - 1].points.append(allocator, .{ q.cx, q.cy });
                    cur_x = q.cx;
                    cur_y = q.cy;
                    has_cur = true;
                }
                const est_len = std.math.hypot(q.cx - cur_x, q.cy - cur_y) + std.math.hypot(q.x - q.cx, q.y - q.cy);
                const raw_steps: usize = @max(6, @as(usize, @intFromFloat(@ceil(est_len / 4.0))));
                const steps = @min(MAX_TESSELLATION_STEPS, raw_steps);
                const inv_n = 1.0 / @as(f32, @floatFromInt(steps));
                const pts = &subpaths.items[subpaths.items.len - 1].points;
                for (1..steps + 1) |i| {
                    const t = @as(f32, @floatFromInt(i)) * inv_n;
                    const u = 1.0 - t;
                    try pts.append(allocator, .{
                        u * u * cur_x + 2.0 * u * t * q.cx + t * t * q.x,
                        u * u * cur_y + 2.0 * u * t * q.cy + t * t * q.y,
                    });
                }
                cur_x = q.x;
                cur_y = q.y;
            },
            .cubic_to => |c| {
                if (!has_cur) {
                    try subpaths.append(allocator, .{});
                    try subpaths.items[subpaths.items.len - 1].points.append(allocator, .{ c.c1x, c.c1y });
                    cur_x = c.c1x;
                    cur_y = c.c1y;
                    has_cur = true;
                }
                const est_len = std.math.hypot(c.c1x - cur_x, c.c1y - cur_y) +
                    std.math.hypot(c.c2x - c.c1x, c.c2y - c.c1y) +
                    std.math.hypot(c.x - c.c2x, c.y - c.c2y);
                const raw_steps: usize = @max(8, @as(usize, @intFromFloat(@ceil(est_len / 4.0))));
                const steps = @min(MAX_TESSELLATION_STEPS, raw_steps);
                const inv_n = 1.0 / @as(f32, @floatFromInt(steps));
                const pts = &subpaths.items[subpaths.items.len - 1].points;
                for (1..steps + 1) |i| {
                    const t = @as(f32, @floatFromInt(i)) * inv_n;
                    const u = 1.0 - t;
                    const u_sq = u * u;
                    const t_sq = t * t;
                    try pts.append(allocator, .{
                        u_sq * u * cur_x + 3.0 * u_sq * t * c.c1x + 3.0 * u * t_sq * c.c2x + t_sq * t * c.x,
                        u_sq * u * cur_y + 3.0 * u_sq * t * c.c1y + 3.0 * u * t_sq * c.c2y + t_sq * t * c.y,
                    });
                }
                cur_x = c.x;
                cur_y = c.y;
            },
            .arc => |a| {
                const span = a.end_rad - a.start_rad;
                const arc_len = @abs(span) * a.radius;
                const raw_steps: usize = @max(8, @as(usize, @intFromFloat(@ceil(arc_len / 3.0))));
                const steps = @min(MAX_TESSELLATION_STEPS, raw_steps);
                const step = span / @as(f32, @floatFromInt(steps));
                const sx = a.cx + @cos(a.start_rad) * a.radius;
                const sy = a.cy + @sin(a.start_rad) * a.radius;
                if (!has_cur) {
                    try subpaths.append(allocator, .{});
                    has_cur = true;
                }
                const pts = &subpaths.items[subpaths.items.len - 1].points;
                try pts.append(allocator, .{ sx, sy });
                for (1..steps + 1) |i| {
                    const ang = a.start_rad + @as(f32, @floatFromInt(i)) * step;
                    try pts.append(allocator, .{
                        a.cx + @cos(ang) * a.radius,
                        a.cy + @sin(ang) * a.radius,
                    });
                }
                cur_x = pts.items[pts.items.len - 1][0];
                cur_y = pts.items[pts.items.len - 1][1];
            },
            .close => {
                if (subpaths.items.len > 0) {
                    const sp = &subpaths.items[subpaths.items.len - 1];
                    sp.closed = true;
                    if (sp.points.items.len > 0) {
                        cur_x = sp.points.items[0][0];
                        cur_y = sp.points.items[0][1];
                    }
                }
            },
        }
    }

    return subpaths;
}

fn allFinite(vals: []const f32) bool {
    for (vals) |v| {
        if (!std.math.isFinite(v)) return false;
    }
    return true;
}

fn colorFinite(c: graphics.Color) bool {
    return allFinite(&.{ c.r, c.g, c.b, c.a });
}

fn makeVertex(x: f32, y: f32, col: graphics.Color) graphics.MeshVertex2D {
    return .{
        .x = x,
        .y = y,
        .u = 0.0,
        .v = 0.0,
        .r = col.r,
        .g = col.g,
        .b = col.b,
        .a = col.a,
    };
}

fn appendTri(
    allocator: std.mem.Allocator,
    indices: *std.ArrayList(u32),
    idx0: u32,
    idx1: u32,
    idx2: u32,
) CanvasError!void {
    try indices.append(allocator, idx0);
    try indices.append(allocator, idx1);
    try indices.append(allocator, idx2);
}

fn distSq(a: [2]f32, b: [2]f32) f32 {
    const dx = b[0] - a[0];
    const dy = b[1] - a[1];
    return dx * dx + dy * dy;
}

fn cross2(a: [2]f32, b: [2]f32, c: [2]f32) f32 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

fn pointInTriangle(p: [2]f32, a: [2]f32, b: [2]f32, c: [2]f32) bool {
    const c1 = cross2(a, b, p);
    const c2 = cross2(b, c, p);
    const c3 = cross2(c, a, p);
    return c1 >= -1e-6 and c2 >= -1e-6 and c3 >= -1e-6;
}

fn normalizeOrZero(dx: f32, dy: f32) ?[2]f32 {
    const len = @sqrt(dx * dx + dy * dy);
    if (len <= 1e-6) return null;
    return .{ dx / len, dy / len };
}
