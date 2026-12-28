//! Pure-Zig 2D tessellation shared by every 2D renderer.
//!
//! Turns draw commands (rects, rounded rects, gradients, color wheel, icons, text quads) into
//! `Vertex2DTextured` triangles in physical pixels. No GPU or backend type appears here, so the code is
//! unit-testable on any machine and survives any change of graphics provider.

const std = @import("std");
const graphics = @import("graphics");

/// Position-only color vertex used by `appendRectVertices`.
pub const Vertex2D = extern struct {
    x: f32,
    y: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

/// Appends 6 vertices (2 CCW triangles) representing a solid rectangle.
pub fn appendRectVertices(
    list: *std.ArrayList(Vertex2D),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: graphics.Color,
) !void {
    const x1 = x + w;
    const y1 = y + h;
    try list.appendSlice(allocator, &.{
        .{ .x = x, .y = y, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
        .{ .x = x1, .y = y, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
        .{ .x = x1, .y = y1, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
        .{ .x = x, .y = y, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
        .{ .x = x1, .y = y1, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
        .{ .x = x, .y = y1, .r = color.r, .g = color.g, .b = color.b, .a = color.a },
    });
}

/// Vertex layout matching `shaders/textured.vert`:
/// - location 0: `vec2 in_pos` (8 bytes)
/// - location 1: `vec2 in_uv` (8 bytes)
/// - location 2: `vec4 in_color` (16 bytes)
pub const Vertex2DTextured = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    r: f32,
    g: f32,
    b: f32,
    a: f32,
};

/// Uniform block matching `TexturedUniforms` in `shaders/textured.vert` (std140, 16 bytes).
pub const TexturedUniforms = extern struct {
    viewport_w: f32,
    viewport_h: f32,
    _pad0: f32 = 0.0,
    _pad1: f32 = 0.0,
};

pub const ScissorRect = struct {
    x: i32,
    y: i32,
    w: u32,
    h: u32,

    pub fn eql(a: ?ScissorRect, b: ?ScissorRect) bool {
        if (a == null and b == null) return true;
        if (a == null or b == null) return false;
        const sa = a.?;
        const sb = b.?;
        return sa.x == sb.x and sa.y == sb.y and sa.w == sb.w and sa.h == sb.h;
    }
};

pub const TexturedQuad = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    rotation_rad: f32 = 0.0,
    u0: f32 = 0.0,
    v0: f32 = 0.0,
    u1: f32 = 1.0,
    v1: f32 = 1.0,
    color: graphics.Color = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
    /// Texture key. 0 is the built-in white texture; other values are chosen by the renderer.
    texture: u64 = 0,
    scissor: ?ScissorRect = null,
    /// Material registered with the renderer; zero is the default one.
    material_id: u64 = 0,
    material_params: [4]f32 = .{ 0, 0, 0, 0 },
    material_tint: graphics.Color = .{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 },
};

/// Appends 6 vertices (2 triangles) for a textured, optionally rotated quad.
pub fn appendTexturedQuadVertices(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    q: TexturedQuad,
) !void {
    const cx = q.x + q.width * 0.5;
    const cy = q.y + q.height * 0.5;
    const hw = q.width * 0.5;
    const hh = q.height * 0.5;

    var p0x: f32 = q.x;
    var p0y: f32 = q.y;
    var p1x: f32 = q.x + q.width;
    var p1y: f32 = q.y;
    var p2x: f32 = q.x + q.width;
    var p2y: f32 = q.y + q.height;
    var p3x: f32 = q.x;
    var p3y: f32 = q.y + q.height;

    if (q.rotation_rad != 0.0) {
        const c = @cos(q.rotation_rad);
        const s = @sin(q.rotation_rad);
        p0x = cx + (-hw * c - (-hh) * s);
        p0y = cy + (-hw * s + (-hh) * c);
        p1x = cx + (hw * c - (-hh) * s);
        p1y = cy + (hw * s + (-hh) * c);
        p2x = cx + (hw * c - hh * s);
        p2y = cy + (hw * s + hh * c);
        p3x = cx + (-hw * c - hh * s);
        p3y = cy + (-hw * s + hh * c);
    }

    const col = q.color;
    try list.appendSlice(allocator, &.{
        .{ .x = p0x, .y = p0y, .u = q.u0, .v = q.v0, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
        .{ .x = p1x, .y = p1y, .u = q.u1, .v = q.v0, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
        .{ .x = p2x, .y = p2y, .u = q.u1, .v = q.v1, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
        .{ .x = p0x, .y = p0y, .u = q.u0, .v = q.v0, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
        .{ .x = p2x, .y = p2y, .u = q.u1, .v = q.v1, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
        .{ .x = p3x, .y = p3y, .u = q.u0, .v = q.v1, .r = col.r, .g = col.g, .b = col.b, .a = col.a },
    });
}

fn pushTri(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x0: f32,
    y0: f32,
    c0: graphics.Color,
    x1: f32,
    y1: f32,
    c1: graphics.Color,
    x2: f32,
    y2: f32,
    c2: graphics.Color,
) !void {
    try list.appendSlice(allocator, &.{
        .{ .x = x0, .y = y0, .u = 0.5, .v = 0.5, .r = c0.r, .g = c0.g, .b = c0.b, .a = c0.a },
        .{ .x = x1, .y = y1, .u = 0.5, .v = 0.5, .r = c1.r, .g = c1.g, .b = c1.b, .a = c1.a },
        .{ .x = x2, .y = y2, .u = 0.5, .v = 0.5, .r = c2.r, .g = c2.g, .b = c2.b, .a = c2.a },
    });
}

fn pushSolidQuad(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    col: graphics.Color,
) !void {
    if (w <= 0.0 or h <= 0.0 or col.a <= 0.0) return;
    try pushTri(list, allocator, x, y, col, x + w, y, col, x + w, y + h, col);
    try pushTri(list, allocator, x, y, col, x + w, y + h, col, x, y + h, col);
}

fn pushLineSeg(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x0: f32,
    y0: f32,
    x1: f32,
    y1: f32,
    thickness: f32,
    col: graphics.Color,
) !void {
    const dx = x1 - x0;
    const dy = y1 - y0;
    const len = @sqrt(dx * dx + dy * dy);
    if (len <= 0.0001) return;
    const nx = (-dy / len) * (thickness * 0.5);
    const ny = (dx / len) * (thickness * 0.5);
    try pushTri(list, allocator, x0 + nx, y0 + ny, col, x1 + nx, y1 + ny, col, x1 - nx, y1 - ny, col);
    try pushTri(list, allocator, x0 + nx, y0 + ny, col, x1 - nx, y1 - ny, col, x0 - nx, y0 - ny, col);
}

fn lerpColor(a: graphics.Color, b: graphics.Color, t: f32) graphics.Color {
    return .{
        .r = a.r + (b.r - a.r) * t,
        .g = a.g + (b.g - a.g) * t,
        .b = a.b + (b.b - a.b) * t,
        .a = a.a + (b.a - a.a) * t,
    };
}

/// Most checkerboard cells along one axis: 8192 pixels at the largest regular cell size.
const max_checker_cells: f32 = 1024.0;

fn hueDegToRgb(hue_deg: f32) graphics.Color {
    const h = if (std.math.isFinite(hue_deg)) @mod(hue_deg, 360.0) / 60.0 else 0.0;
    const f = h - @floor(h);
    const sector: u32 = @intFromFloat(@floor(h));
    return switch (sector) {
        0 => .{ .r = 1.0, .g = f, .b = 0.0, .a = 1.0 },
        1 => .{ .r = 1.0 - f, .g = 1.0, .b = 0.0, .a = 1.0 },
        2 => .{ .r = 0.0, .g = 1.0, .b = f, .a = 1.0 },
        3 => .{ .r = 0.0, .g = 1.0 - f, .b = 1.0, .a = 1.0 },
        4 => .{ .r = f, .g = 0.0, .b = 1.0, .a = 1.0 },
        else => .{ .r = 1.0, .g = 0.0, .b = 1.0 - f, .a = 1.0 },
    };
}

/// Largest number of points `Outline` holds: eight segments per corner.
const max_outline_points = 4 * 9;

/// Outline of a rectangle with circular or elliptical corners, clockwise from the left end of the top left corner.
const Outline = struct {
    points: [max_outline_points][2]f32 = undefined,
    count: usize = 0,

    /// `inset` moves the outline inwards by that much on the top, right, bottom and left. A corner becomes square once
    /// the inset uses up one of its radii, but keeps its number of points, so that outlines of one shape pair up.
    fn build(x: f32, y: f32, w: f32, h: f32, radii: [4][2]f32, inset: [4]f32, segments: usize) Outline {
        const quarter = std.math.pi * 0.5;
        var self: Outline = .{};
        for (radii, 0..) |r, i| {
            const right = i == 1 or i == 2;
            const bottom = i >= 2;
            const side_x = if (right) inset[1] else inset[3];
            const side_y = if (bottom) inset[2] else inset[0];
            const rx = @max(0.0, r[0] - side_x);
            const ry = @max(0.0, r[1] - side_y);
            const center_x = if (right) x + w - @max(r[0], side_x) else x + @max(r[0], side_x);
            const center_y = if (bottom) y + h - @max(r[1], side_y) else y + @max(r[1], side_y);
            const steps = if (isRound(r)) segments else 0;
            for (0..steps + 1) |step| {
                const t = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(@max(steps, 1)));
                const angle = std.math.pi + (@as(f32, @floatFromInt(i)) + t) * quarter;
                self.points[self.count] = .{ center_x + @cos(angle) * rx, center_y + @sin(angle) * ry };
                self.count += 1;
            }
        }
        return self;
    }
};

fn isRound(radius: [2]f32) bool {
    return radius[0] > 0.5 and radius[1] > 0.5;
}

/// Horizontal and vertical radius of each corner, at most half of the shorter side for circles and half of the
/// matching side for ellipses.
fn clampCornerRadii(w: f32, h: f32, radii: [4]f32, radii_y: ?[4]f32) [4][2]f32 {
    const short = @min(w, h) * 0.5;
    const max_x = if (radii_y == null) short else w * 0.5;
    const max_y = if (radii_y == null) short else h * 0.5;
    var out: [4][2]f32 = undefined;
    for (&out, radii, radii_y orelse radii) |*o, rx, ry| {
        o.* = .{ std.math.clamp(rx, 0.0, @max(max_x, 0.0)), std.math.clamp(ry, 0.0, @max(max_y, 0.0)) };
        if (!isRound(o.*)) o.* = .{ 0, 0 };
    }
    return out;
}

/// Tessellates a rounded rectangle (fill + per-side borders) into `Vertex2DTextured` triangles.
pub fn appendRoundedRectVertices(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    color: graphics.Color,
    border_color: graphics.Color,
    border_widths: [4]f32,
    corner_radii: [4]f32,
    corner_radii_y: ?[4]f32,
) !void {
    if (w <= 0.0 or h <= 0.0) return;
    const r = clampCornerRadii(w, h, corner_radii, corner_radii_y);
    const has_radius = isRound(r[0]) or isRound(r[1]) or isRound(r[2]) or isRound(r[3]);

    if (color.a > 0.0) {
        if (!has_radius) {
            try pushSolidQuad(list, allocator, x, y, w, h, color);
        } else {
            const cx = x + w * 0.5;
            const cy = y + h * 0.5;
            const outline = Outline.build(x, y, w, h, r, @splat(0), 6);
            const pts = outline.points[0..outline.count];
            for (pts, 0..) |p0, pi| {
                const p1 = pts[(pi + 1) % pts.len];
                try pushTri(list, allocator, cx, cy, color, p0[0], p0[1], color, p1[0], p1[1], color);
            }
        }
    }

    if (border_color.a > 0.0) {
        const bt = @max(@as(f32, 0.0), border_widths[0]);
        const br = @max(@as(f32, 0.0), border_widths[1]);
        const bb = @max(@as(f32, 0.0), border_widths[2]);
        const bl = @max(@as(f32, 0.0), border_widths[3]);
        if (!has_radius) {
            if (bt > 0.0) try pushSolidQuad(list, allocator, x, y, w, bt, border_color);
            if (bb > 0.0) try pushSolidQuad(list, allocator, x, y + h - bb, w, bb, border_color);
            if (bl > 0.0) try pushSolidQuad(list, allocator, x, y + bt, bl, @max(0.0, h - bt - bb), border_color);
            if (br > 0.0) try pushSolidQuad(list, allocator, x + w - br, y + bt, br, @max(0.0, h - bt - bb), border_color);
        } else if (bt > 0.0 or br > 0.0 or bb > 0.0 or bl > 0.0) {
            const outer = Outline.build(x, y, w, h, r, @splat(0), 6);
            const inner = Outline.build(x, y, w, h, r, .{ bt, br, bb, bl }, 6);
            for (0..outer.count) |pi| {
                const ni = (pi + 1) % outer.count;
                const o0 = outer.points[pi];
                const o1 = outer.points[ni];
                const in0 = inner.points[pi];
                const in1 = inner.points[ni];
                try pushTri(list, allocator, o0[0], o0[1], border_color, o1[0], o1[1], border_color, in1[0], in1[1], border_color);
                try pushTri(list, allocator, o0[0], o0[1], border_color, in1[0], in1[1], border_color, in0[0], in0[1], border_color);
            }
        }
    }
}

/// Tessellates a gradient or checkerboard rectangle (with optional rounded corners) into `Vertex2DTextured` triangles.
pub fn appendGradientRectVertices(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    w: f32,
    h: f32,
    kind: graphics.GradientKind,
    stops: [4]graphics.Color,
    corner_radii: [4]f32,
    corner_radii_y: ?[4]f32,
) !void {
    if (w <= 0.0 or h <= 0.0) return;
    const rads = clampCornerRadii(w, h, corner_radii, corner_radii_y);
    const has_radius = isRound(rads[0]) or isRound(rads[1]) or isRound(rads[2]) or isRound(rads[3]);

    if (has_radius and kind != .checkerboard) {
        const cx = x + w * 0.5;
        const cy = y + h * 0.5;
        const outline = Outline.build(x, y, w, h, rads, @splat(0), 8);
        const pts = outline.points[0..outline.count];
        const sampleAt = struct {
            fn eval(px: f32, py: f32, rx: f32, ry: f32, rw: f32, rh: f32, k: graphics.GradientKind, st: [4]graphics.Color) graphics.Color {
                const tx = std.math.clamp((px - rx) / rw, 0.0, 1.0);
                const ty = std.math.clamp((py - ry) / rh, 0.0, 1.0);
                return switch (k) {
                    .linear_horizontal => lerpColor(st[0], st[1], tx),
                    .linear_vertical => lerpColor(st[0], st[1], ty),
                    .linear_horizontal_3 => if (tx < 0.5) lerpColor(st[0], st[1], tx * 2.0) else lerpColor(st[1], st[2], (tx - 0.5) * 2.0),
                    .bilinear => lerpColor(lerpColor(st[0], st[1], tx), lerpColor(st[3], st[2], tx), ty),
                    .hue_horizontal => hueDegToRgb(tx * 360.0),
                    .checkerboard => st[0],
                };
            }
        }.eval;

        const c_mid = sampleAt(cx, cy, x, y, w, h, kind, stops);
        for (pts, 0..) |p0, pi| {
            const p1 = pts[(pi + 1) % pts.len];
            const c0 = sampleAt(p0[0], p0[1], x, y, w, h, kind, stops);
            const c1 = sampleAt(p1[0], p1[1], x, y, w, h, kind, stops);
            try pushTri(list, allocator, cx, cy, c_mid, p0[0], p0[1], c0, p1[0], p1[1], c1);
        }
        return;
    }

    switch (kind) {
        .linear_horizontal => {
            const c0 = stops[0];
            const c1 = stops[1];
            try pushTri(list, allocator, x, y, c0, x + w, y, c1, x + w, y + h, c1);
            try pushTri(list, allocator, x, y, c0, x + w, y + h, c1, x, y + h, c0);
        },
        .linear_vertical => {
            const c0 = stops[0];
            const c1 = stops[1];
            try pushTri(list, allocator, x, y, c0, x + w, y, c0, x + w, y + h, c1);
            try pushTri(list, allocator, x, y, c0, x + w, y + h, c1, x, y + h, c1);
        },
        .linear_horizontal_3 => {
            const hw = w * 0.5;
            try pushTri(list, allocator, x, y, stops[0], x + hw, y, stops[1], x + hw, y + h, stops[1]);
            try pushTri(list, allocator, x, y, stops[0], x + hw, y + h, stops[1], x, y + h, stops[0]);
            try pushTri(list, allocator, x + hw, y, stops[1], x + w, y, stops[2], x + w, y + h, stops[2]);
            try pushTri(list, allocator, x + hw, y, stops[1], x + w, y + h, stops[2], x + hw, y + h, stops[1]);
        },
        .bilinear => {
            try pushTri(list, allocator, x, y, stops[0], x + w, y, stops[1], x + w, y + h, stops[2]);
            try pushTri(list, allocator, x, y, stops[0], x + w, y + h, stops[2], x, y + h, stops[3]);
        },
        .hue_horizontal => {
            const segs: usize = 6;
            const seg_w = w / @as(f32, @floatFromInt(segs));
            for (0..segs) |si| {
                const sx = x + @as(f32, @floatFromInt(si)) * seg_w;
                const c0 = hueDegToRgb(@as(f32, @floatFromInt(si)) * 60.0);
                const c1 = hueDegToRgb(@as(f32, @floatFromInt(si + 1)) * 60.0);
                try pushTri(list, allocator, sx, y, c0, sx + seg_w, y, c1, sx + seg_w, y + h, c1);
                try pushTri(list, allocator, sx, y, c0, sx + seg_w, y + h, c1, sx, y + h, c0);
            }
        },
        .checkerboard => {
            if (!std.math.isFinite(w) or !std.math.isFinite(h)) return;
            // Cells grow on oversized boards so the quad count stays bounded.
            const cell: f32 = @max(@max(@as(f32, 4.0), @min(@as(f32, 8.0), h * 0.5)), @max(w, h) / max_checker_cells);
            const cols: usize = @intFromFloat(@ceil(w / cell));
            const rows: usize = @intFromFloat(@ceil(h / cell));
            for (0..rows) |ry| {
                const cy = y + @as(f32, @floatFromInt(ry)) * cell;
                const ch = @min(cell, y + h - cy);
                for (0..cols) |cx_i| {
                    const cx = x + @as(f32, @floatFromInt(cx_i)) * cell;
                    const cw = @min(cell, x + w - cx);
                    const col = if ((cx_i + ry) % 2 == 0) stops[0] else stops[1];
                    try pushSolidQuad(list, allocator, cx, cy, cw, ch, col);
                }
            }
        },
    }
}

/// Tessellates the HWB color wheel (360-degree hue ring + rotated HWB triangle).
pub fn appendColorWheelVertices(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    size: f32,
    hue_deg: f32,
    ring_width: f32,
) !void {
    if (size <= 4.0) return;
    const cx = x + size * 0.5;
    const cy = y + size * 0.5;
    const outer_r = size * 0.5;
    const inner_r = @max(@as(f32, 2.0), outer_r - ring_width);
    const segs: usize = 72;

    for (0..segs) |si| {
        const t0 = @as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(segs));
        const t1 = @as(f32, @floatFromInt(si + 1)) / @as(f32, @floatFromInt(segs));
        const a0 = t0 * (2.0 * std.math.pi);
        const a1 = t1 * (2.0 * std.math.pi);
        const c0 = hueDegToRgb(t0 * 360.0);
        const c1 = hueDegToRgb(t1 * 360.0);
        const ox0 = cx + @cos(a0) * outer_r;
        const oy0 = cy + @sin(a0) * outer_r;
        const ox1 = cx + @cos(a1) * outer_r;
        const oy1 = cy + @sin(a1) * outer_r;
        const ix0 = cx + @cos(a0) * inner_r;
        const iy0 = cy + @sin(a0) * inner_r;
        const ix1 = cx + @cos(a1) * inner_r;
        const iy1 = cy + @sin(a1) * inner_r;
        try pushTri(list, allocator, ox0, oy0, c0, ox1, oy1, c1, ix1, iy1, c1);
        try pushTri(list, allocator, ox0, oy0, c0, ix1, iy1, c1, ix0, iy0, c0);
    }

    // Inner equilateral triangle: pure hue, white, black.
    const tri_r = @max(@as(f32, 1.0), inner_r - 3.0);
    const hue_rad = (hue_deg * std.math.pi) / 180.0;
    const a_h = hue_rad;
    const a_w = hue_rad + (2.0 * std.math.pi / 3.0);
    const a_b = hue_rad + (4.0 * std.math.pi / 3.0);

    const pure_col = hueDegToRgb(hue_deg);
    const white = graphics.Color{ .r = 1.0, .g = 1.0, .b = 1.0, .a = 1.0 };
    const black = graphics.Color{ .r = 0.0, .g = 0.0, .b = 0.0, .a = 1.0 };

    try pushTri(
        list,
        allocator,
        cx + @cos(a_h) * tri_r,
        cy + @sin(a_h) * tri_r,
        pure_col,
        cx + @cos(a_w) * tri_r,
        cy + @sin(a_w) * tri_r,
        white,
        cx + @cos(a_b) * tri_r,
        cy + @sin(a_b) * tri_r,
        black,
    );
}

fn pushCircleStroke(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    cx: f32,
    cy: f32,
    r: f32,
    thickness: f32,
    color: graphics.Color,
) !void {
    const segs: usize = 14;
    for (0..segs) |i| {
        const a0 = (@as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(segs))) * 2.0 * std.math.pi;
        const a1 = (@as(f32, @floatFromInt(i + 1)) / @as(f32, @floatFromInt(segs))) * 2.0 * std.math.pi;
        try pushLineSeg(list, allocator, cx + @cos(a0) * r, cy + @sin(a0) * r, cx + @cos(a1) * r, cy + @sin(a1) * r, thickness, color);
    }
}

/// Tessellates geometric vector icons without external image assets.
pub fn appendIconVertices(
    list: *std.ArrayList(Vertex2DTextured),
    allocator: std.mem.Allocator,
    x: f32,
    y: f32,
    size: f32,
    kind: graphics.IconKind,
    color: graphics.Color,
) !void {
    if (size <= 1.0 or color.a <= 0.0) return;
    const t = @max(@as(f32, 1.5), size * 0.14);
    switch (kind) {
        .check => {
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.52, x + size * 0.42, y + size * 0.76, t, color);
            try pushLineSeg(list, allocator, x + size * 0.40, y + size * 0.76, x + size * 0.84, y + size * 0.24, t, color);
        },
        .chevron_down => {
            try pushLineSeg(list, allocator, x + size * 0.22, y + size * 0.35, x + size * 0.50, y + size * 0.65, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.65, x + size * 0.78, y + size * 0.35, t, color);
        },
        .chevron_left => {
            try pushLineSeg(list, allocator, x + size * 0.65, y + size * 0.22, x + size * 0.35, y + size * 0.50, t, color);
            try pushLineSeg(list, allocator, x + size * 0.35, y + size * 0.50, x + size * 0.65, y + size * 0.78, t, color);
        },
        .chevron_right => {
            try pushLineSeg(list, allocator, x + size * 0.35, y + size * 0.22, x + size * 0.65, y + size * 0.50, t, color);
            try pushLineSeg(list, allocator, x + size * 0.65, y + size * 0.50, x + size * 0.35, y + size * 0.78, t, color);
        },
        .chevron_up => {
            try pushLineSeg(list, allocator, x + size * 0.22, y + size * 0.65, x + size * 0.50, y + size * 0.35, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.35, x + size * 0.78, y + size * 0.65, t, color);
        },
        .plus => {
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.20, x + size * 0.50, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.50, x + size * 0.80, y + size * 0.50, t, color);
        },
        .minus => {
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.50, x + size * 0.80, y + size * 0.50, t, color);
        },
        .search => {
            try pushCircleStroke(list, allocator, x + size * 0.43, y + size * 0.43, size * 0.27, t, color);
            try pushLineSeg(list, allocator, x + size * 0.63, y + size * 0.63, x + size * 0.84, y + size * 0.84, t, color);
        },
        .settings => {
            try pushCircleStroke(list, allocator, x + size * 0.50, y + size * 0.50, size * 0.20, t, color);
            try pushCircleStroke(list, allocator, x + size * 0.50, y + size * 0.50, size * 0.36, t * 0.85, color);
        },
        .eye, .eye_off => {
            try pushLineSeg(list, allocator, x + size * 0.12, y + size * 0.50, x + size * 0.50, y + size * 0.24, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.24, x + size * 0.88, y + size * 0.50, t, color);
            try pushLineSeg(list, allocator, x + size * 0.12, y + size * 0.50, x + size * 0.50, y + size * 0.76, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.76, x + size * 0.88, y + size * 0.50, t, color);
            try pushCircleStroke(list, allocator, x + size * 0.50, y + size * 0.50, size * 0.12, t, color);
        },
        .droplet => {
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.16, x + size * 0.24, y + size * 0.56, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.16, x + size * 0.76, y + size * 0.56, t, color);
            try pushLineSeg(list, allocator, x + size * 0.24, y + size * 0.56, x + size * 0.36, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.76, y + size * 0.56, x + size * 0.64, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.36, y + size * 0.80, x + size * 0.64, y + size * 0.80, t, color);
        },
        .opacity => {
            const c = size * 0.22;
            for (0..3) |ry| {
                for (0..3) |rx| {
                    if ((rx + ry) % 2 == 0) {
                        try pushSolidQuad(list, allocator, x + size * 0.17 + @as(f32, @floatFromInt(rx)) * c, y + size * 0.17 + @as(f32, @floatFromInt(ry)) * c, c, c, color);
                    }
                }
            }
        },
        .corner_radius => {
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.42, x + size * 0.20, y + size * 0.20, t, color);
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.20, x + size * 0.42, y + size * 0.20, t, color);
            try pushLineSeg(list, allocator, x + size * 0.58, y + size * 0.20, x + size * 0.80, y + size * 0.20, t, color);
            try pushLineSeg(list, allocator, x + size * 0.80, y + size * 0.20, x + size * 0.80, y + size * 0.42, t, color);
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.58, x + size * 0.20, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.80, x + size * 0.42, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.58, y + size * 0.80, x + size * 0.80, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.80, y + size * 0.80, x + size * 0.80, y + size * 0.58, t, color);
        },
        .maximize_2 => {
            try pushLineSeg(list, allocator, x + size * 0.58, y + size * 0.18, x + size * 0.82, y + size * 0.18, t, color);
            try pushLineSeg(list, allocator, x + size * 0.82, y + size * 0.18, x + size * 0.82, y + size * 0.42, t, color);
            try pushLineSeg(list, allocator, x + size * 0.82, y + size * 0.18, x + size * 0.55, y + size * 0.45, t, color);
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.58, x + size * 0.18, y + size * 0.82, t, color);
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.82, x + size * 0.42, y + size * 0.82, t, color);
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.82, x + size * 0.45, y + size * 0.55, t, color);
        },
        .grid_2x2 => {
            const q = size * 0.26;
            const d = @max(@as(f32, 1.2), t * 0.8);
            const coords = [2]f32{ 0.18, 0.56 };
            for (coords) |cy_n| {
                for (coords) |cx_n| {
                    const rx = x + size * cx_n;
                    const ry = y + size * cy_n;
                    try pushLineSeg(list, allocator, rx, ry, rx + q, ry, d, color);
                    try pushLineSeg(list, allocator, rx + q, ry, rx + q, ry + q, d, color);
                    try pushLineSeg(list, allocator, rx + q, ry + q, rx, ry + q, d, color);
                    try pushLineSeg(list, allocator, rx, ry + q, rx, ry, d, color);
                }
            }
        },
        .sliders_horizontal => {
            try pushLineSeg(list, allocator, x + size * 0.15, y + size * 0.28, x + size * 0.85, y + size * 0.28, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.15, y + size * 0.50, x + size * 0.85, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.15, y + size * 0.72, x + size * 0.85, y + size * 0.72, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.35, y + size * 0.18, x + size * 0.35, y + size * 0.38, t, color);
            try pushLineSeg(list, allocator, x + size * 0.65, y + size * 0.40, x + size * 0.65, y + size * 0.60, t, color);
            try pushLineSeg(list, allocator, x + size * 0.42, y + size * 0.62, x + size * 0.42, y + size * 0.82, t, color);
        },
        .align_left => {
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.26, x + size * 0.84, y + size * 0.26, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.50, x + size * 0.62, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.74, x + size * 0.74, y + size * 0.74, t * 0.85, color);
        },
        .align_center => {
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.26, x + size * 0.84, y + size * 0.26, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.28, y + size * 0.50, x + size * 0.72, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.22, y + size * 0.74, x + size * 0.78, y + size * 0.74, t * 0.85, color);
        },
        .align_right => {
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.26, x + size * 0.84, y + size * 0.26, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.38, y + size * 0.50, x + size * 0.84, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.26, y + size * 0.74, x + size * 0.84, y + size * 0.74, t * 0.85, color);
        },
        .align_justify => {
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.26, x + size * 0.84, y + size * 0.26, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.50, x + size * 0.84, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.74, x + size * 0.84, y + size * 0.74, t * 0.85, color);
        },
        .align_top => {
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.22, x + size * 0.82, y + size * 0.22, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.34, x + size * 0.50, y + size * 0.80, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.34, y + size * 0.48, x + size * 0.50, y + size * 0.34, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.66, y + size * 0.48, x + size * 0.50, y + size * 0.34, t * 0.85, color);
        },
        .align_middle => {
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.50, x + size * 0.82, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.16, x + size * 0.50, y + size * 0.40, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.60, x + size * 0.50, y + size * 0.84, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.36, y + size * 0.30, x + size * 0.50, y + size * 0.40, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.64, y + size * 0.30, x + size * 0.50, y + size * 0.40, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.36, y + size * 0.70, x + size * 0.50, y + size * 0.60, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.64, y + size * 0.70, x + size * 0.50, y + size * 0.60, t * 0.85, color);
        },
        .align_bottom => {
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.78, x + size * 0.82, y + size * 0.78, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.20, x + size * 0.50, y + size * 0.66, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.34, y + size * 0.52, x + size * 0.50, y + size * 0.66, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.66, y + size * 0.52, x + size * 0.50, y + size * 0.66, t * 0.85, color);
        },
        .underline => {
            try pushLineSeg(list, allocator, x + size * 0.28, y + size * 0.20, x + size * 0.28, y + size * 0.52, t, color);
            try pushLineSeg(list, allocator, x + size * 0.72, y + size * 0.20, x + size * 0.72, y + size * 0.52, t, color);
            try pushLineSeg(list, allocator, x + size * 0.28, y + size * 0.52, x + size * 0.50, y + size * 0.64, t, color);
            try pushLineSeg(list, allocator, x + size * 0.72, y + size * 0.52, x + size * 0.50, y + size * 0.64, t, color);
            try pushLineSeg(list, allocator, x + size * 0.20, y + size * 0.80, x + size * 0.80, y + size * 0.80, t, color);
        },
        .strikethrough => {
            try pushLineSeg(list, allocator, x + size * 0.16, y + size * 0.50, x + size * 0.84, y + size * 0.50, t, color);
            try pushLineSeg(list, allocator, x + size * 0.30, y + size * 0.22, x + size * 0.70, y + size * 0.22, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.30, y + size * 0.78, x + size * 0.70, y + size * 0.78, t * 0.85, color);
        },
        .list_bullet, .list_ordered => {
            try pushSolidQuad(list, allocator, x + size * 0.18, y + size * 0.23, t, t, color);
            try pushSolidQuad(list, allocator, x + size * 0.18, y + size * 0.47, t, t, color);
            try pushSolidQuad(list, allocator, x + size * 0.18, y + size * 0.71, t, t, color);
            try pushLineSeg(list, allocator, x + size * 0.38, y + size * 0.26, x + size * 0.84, y + size * 0.26, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.38, y + size * 0.50, x + size * 0.84, y + size * 0.50, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.38, y + size * 0.74, x + size * 0.84, y + size * 0.74, t * 0.85, color);
        },
        .trash_2 => {
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.26, x + size * 0.82, y + size * 0.26, t, color);
            try pushLineSeg(list, allocator, x + size * 0.28, y + size * 0.26, x + size * 0.32, y + size * 0.82, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.72, y + size * 0.26, x + size * 0.68, y + size * 0.82, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.32, y + size * 0.82, x + size * 0.68, y + size * 0.82, t * 0.9, color);
        },
        .copy => {
            try pushLineSeg(list, allocator, x + size * 0.36, y + size * 0.36, x + size * 0.82, y + size * 0.36, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.82, y + size * 0.36, x + size * 0.82, y + size * 0.82, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.82, y + size * 0.82, x + size * 0.36, y + size * 0.82, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.36, y + size * 0.82, x + size * 0.36, y + size * 0.36, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.64, x + size * 0.18, y + size * 0.18, t * 0.85, color);
            try pushLineSeg(list, allocator, x + size * 0.18, y + size * 0.18, x + size * 0.64, y + size * 0.18, t * 0.85, color);
        },
        .folder => {
            try pushLineSeg(list, allocator, x + size * 0.14, y + size * 0.24, x + size * 0.42, y + size * 0.24, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.42, y + size * 0.24, x + size * 0.50, y + size * 0.34, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.34, x + size * 0.86, y + size * 0.34, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.86, y + size * 0.34, x + size * 0.86, y + size * 0.78, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.86, y + size * 0.78, x + size * 0.14, y + size * 0.78, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.14, y + size * 0.78, x + size * 0.14, y + size * 0.24, t * 0.9, color);
        },
        .file => {
            try pushLineSeg(list, allocator, x + size * 0.24, y + size * 0.16, x + size * 0.60, y + size * 0.16, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.60, y + size * 0.16, x + size * 0.78, y + size * 0.34, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.78, y + size * 0.34, x + size * 0.78, y + size * 0.84, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.78, y + size * 0.84, x + size * 0.24, y + size * 0.84, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.24, y + size * 0.84, x + size * 0.24, y + size * 0.16, t * 0.9, color);
        },
        .play => {
            try pushTri(list, allocator, x + size * 0.28, y + size * 0.20, color, x + size * 0.82, y + size * 0.50, color, x + size * 0.28, y + size * 0.80, color);
        },
        .pause => {
            try pushSolidQuad(list, allocator, x + size * 0.26, y + size * 0.20, size * 0.16, size * 0.60, color);
            try pushSolidQuad(list, allocator, x + size * 0.58, y + size * 0.20, size * 0.16, size * 0.60, color);
        },
        .refresh_cw => {
            try pushCircleStroke(list, allocator, x + size * 0.50, y + size * 0.50, size * 0.30, t, color);
            try pushLineSeg(list, allocator, x + size * 0.68, y + size * 0.20, x + size * 0.82, y + size * 0.32, t, color);
        },
        .help_circle, .info, .check_circle => {
            try pushCircleStroke(list, allocator, x + size * 0.50, y + size * 0.50, size * 0.36, t * 0.9, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.44, x + size * 0.50, y + size * 0.70, t, color);
            try pushSolidQuad(list, allocator, x + size * 0.46, y + size * 0.28, t, t, color);
        },
        .alert_triangle => {
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.18, x + size * 0.86, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.86, y + size * 0.80, x + size * 0.14, y + size * 0.80, t, color);
            try pushLineSeg(list, allocator, x + size * 0.14, y + size * 0.80, x + size * 0.50, y + size * 0.18, t, color);
            try pushLineSeg(list, allocator, x + size * 0.50, y + size * 0.42, x + size * 0.50, y + size * 0.62, t, color);
        },
        .close_x => {
            try pushLineSeg(list, allocator, x + size * 0.24, y + size * 0.24, x + size * 0.76, y + size * 0.76, t, color);
            try pushLineSeg(list, allocator, x + size * 0.76, y + size * 0.24, x + size * 0.24, y + size * 0.76, t, color);
        },
        .grip_vertical => {
            const dot = @max(@as(f32, 1.5), size * 0.14);
            const cols = [2]f32{ x + size * 0.32, x + size * 0.62 };
            const rows = [3]f32{ y + size * 0.22, y + size * 0.48, y + size * 0.74 };
            for (rows) |ry| {
                for (cols) |cx| {
                    try pushSolidQuad(list, allocator, cx, ry, dot, dot, color);
                }
            }
        },
        .color_wheel => {
            const cx = x + size * 0.5;
            const cy = y + size * 0.5;
            const r_out = size * 0.44;
            const r_in = size * 0.28;
            const segs: usize = 16;
            for (0..segs) |si| {
                const a0 = (@as(f32, @floatFromInt(si)) / @as(f32, @floatFromInt(segs))) * 2.0 * std.math.pi;
                const a1 = (@as(f32, @floatFromInt(si + 1)) / @as(f32, @floatFromInt(segs))) * 2.0 * std.math.pi;
                try pushTri(list, allocator, cx + @cos(a0) * r_out, cy + @sin(a0) * r_out, color, cx + @cos(a1) * r_out, cy + @sin(a1) * r_out, color, cx + @cos(a1) * r_in, cy + @sin(a1) * r_in, color);
                try pushTri(list, allocator, cx + @cos(a0) * r_out, cy + @sin(a0) * r_out, color, cx + @cos(a1) * r_in, cy + @sin(a1) * r_in, color, cx + @cos(a0) * r_in, cy + @sin(a0) * r_in, color);
            }
            const tri_r = r_in * 0.85;
            try pushLineSeg(list, allocator, cx, cy - tri_r, cx + tri_r * 0.866, cy + tri_r * 0.5, t * 0.8, color);
            try pushLineSeg(list, allocator, cx + tri_r * 0.866, cy + tri_r * 0.5, cx - tri_r * 0.866, cy + tri_r * 0.5, t * 0.8, color);
            try pushLineSeg(list, allocator, cx - tri_r * 0.866, cy + tri_r * 0.5, cx, cy - tri_r, t * 0.8, color);
        },
    }
}

const testing = std.testing;

fn allFinite(vertices: []const Vertex2DTextured) bool {
    for (vertices) |v| {
        inline for (.{ v.x, v.y, v.u, v.v, v.r, v.g, v.b, v.a }) |f| if (!std.math.isFinite(f)) return false;
    }
    return true;
}

test "vertex layout is 8 floats so the pipeline stride matches" {
    try testing.expectEqual(@as(usize, 32), @sizeOf(Vertex2DTextured));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Vertex2DTextured, "u"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Vertex2DTextured, "r"));
}

test "textured quad emits two triangles covering the rectangle" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    try appendTexturedQuadVertices(&list, testing.allocator, .{ .x = 10, .y = 20, .width = 30, .height = 40, .color = .{ .r = 1, .g = 0.5, .b = 0.25, .a = 0.75 } });
    try testing.expectEqual(@as(usize, 6), list.items.len);
    var min_x: f32 = 1e9;
    var max_x: f32 = -1e9;
    var min_y: f32 = 1e9;
    var max_y: f32 = -1e9;
    for (list.items) |v| {
        min_x = @min(min_x, v.x);
        max_x = @max(max_x, v.x);
        min_y = @min(min_y, v.y);
        max_y = @max(max_y, v.y);
        try testing.expectEqual(@as(f32, 0.75), v.a);
    }
    try testing.expectEqual(@as(f32, 10), min_x);
    try testing.expectEqual(@as(f32, 40), max_x);
    try testing.expectEqual(@as(f32, 20), min_y);
    try testing.expectEqual(@as(f32, 60), max_y);
}

test "swapped UVs put the atlas right edge on the left of the quad" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    try appendTexturedQuadVertices(&list, testing.allocator, .{
        .x = 0,
        .y = 0,
        .width = 10,
        .height = 10,
        .u0 = 1,
        .v0 = 0,
        .u1 = 0.5,
        .v1 = 1,
    });
    try testing.expectEqual(@as(f32, 0), list.items[0].x);
    try testing.expectEqual(@as(f32, 1), list.items[0].u);
    try testing.expectEqual(@as(f32, 10), list.items[1].x);
    try testing.expectEqual(@as(f32, 0.5), list.items[1].u);
}

test "rotated quad keeps its center" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    try appendTexturedQuadVertices(&list, testing.allocator, .{ .x = 0, .y = 0, .width = 10, .height = 10, .rotation_rad = std.math.pi / 3.0 });
    var cx: f32 = 0;
    var cy: f32 = 0;
    for (list.items[0..3]) |v| {
        cx += v.x;
        cy += v.y;
    }
    try testing.expect(allFinite(list.items));
    // Triangle 0,1,2 centroid of a square rotated about its center stays within the square's radius.
    try testing.expect(@abs(cx / 3.0 - 5.0) < 5.0 and @abs(cy / 3.0 - 5.0) < 5.0);
}

test "rounded rect, gradient, color wheel and every icon tessellate to finite triangles" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    const c: graphics.Color = .{ .r = 0.2, .g = 0.4, .b = 0.6 };

    try appendRoundedRectVertices(&list, testing.allocator, 0, 0, 100, 40, c, .{ .r = 1, .g = 1, .b = 1 }, .{ 2, 2, 2, 2 }, .{ 8, 8, 8, 8 }, null);
    try testing.expect(list.items.len >= 6 and list.items.len % 3 == 0);
    const after_rr = list.items.len;

    // Radii larger than the box are clamped instead of producing NaNs.
    try appendRoundedRectVertices(&list, testing.allocator, 0, 0, 10, 10, c, c, .{ 0, 0, 0, 0 }, .{ 500, 500, 500, 500 }, null);
    try testing.expect(list.items.len > after_rr);

    try appendGradientRectVertices(&list, testing.allocator, 0, 0, 64, 16, .linear_horizontal, .{ c, c, c, c }, .{ 0, 0, 0, 0 }, null);
    try appendColorWheelVertices(&list, testing.allocator, 0, 0, 64, 120, 8);
    for (std.enums.values(graphics.IconKind)) |kind| {
        try appendIconVertices(&list, testing.allocator, 0, 0, 24, kind, c);
    }
    try testing.expect(list.items.len % 3 == 0);
    try testing.expect(allFinite(list.items));
}

test "non-finite hues and oversized checkerboards tessellate without overflowing" {
    var list = std.ArrayList(Vertex2DTextured).empty;
    defer list.deinit(std.testing.allocator);
    const inf = std.math.inf(f32);
    const nan = std.math.nan(f32);
    for ([_]f32{ nan, inf, -inf }) |hue| {
        try std.testing.expectEqual(graphics.Color{ .r = 1, .g = 0, .b = 0, .a = 1 }, hueDegToRgb(hue));
    }

    const stops: [4]graphics.Color = @splat(.{ .r = 1, .g = 1, .b = 1 });
    // Normal sizes keep their 4..8 pixel cells: 64 x 32 is 8 x 4 cells.
    try appendGradientRectVertices(&list, std.testing.allocator, 0, 0, 64, 32, .checkerboard, stops, .{ 0, 0, 0, 0 }, null);
    try std.testing.expectEqual(@as(usize, 8 * 4 * 6), list.items.len);
    list.clearRetainingCapacity();
    // Oversized boards grow their cells instead of emitting billions of quads, and still span the rectangle.
    try appendGradientRectVertices(&list, std.testing.allocator, 0, 0, 1e20, 8, .checkerboard, stops, .{ 0, 0, 0, 0 }, null);
    try std.testing.expect(list.items.len > 0 and list.items.len <= 1100 * 6);
    var right: f32 = 0;
    for (list.items) |v| right = @max(right, v.x);
    try std.testing.expectApproxEqRel(@as(f32, 1e20), right, 1e-3);
    list.clearRetainingCapacity();
    for ([_][2]f32{ .{ inf, 8 }, .{ 8, inf }, .{ nan, 8 }, .{ 8, nan } }) |size| {
        try appendGradientRectVertices(&list, std.testing.allocator, 0, 0, size[0], size[1], .checkerboard, stops, .{ 0, 0, 0, 0 }, null);
    }
    try std.testing.expectEqual(@as(usize, 0), list.items.len);
}

test "invisible or tiny icons emit nothing" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    try appendIconVertices(&list, testing.allocator, 0, 0, 0.5, .check, .{ .r = 1, .g = 1, .b = 1 });
    try appendIconVertices(&list, testing.allocator, 0, 0, 24, .check, .{ .r = 1, .g = 1, .b = 1, .a = 0 });
    try testing.expectEqual(@as(usize, 0), list.items.len);
}

test "elliptical corners use both radii and borders follow each side" {
    var list: std.ArrayList(Vertex2DTextured) = .empty;
    defer list.deinit(testing.allocator);
    const c = graphics.Color{ .r = 1, .g = 0, .b = 0 };
    const none = graphics.Color{ .r = 0, .g = 0, .b = 0, .a = 0 };
    // Radii that reach half of each side turn the rectangle into an ellipse.
    try appendRoundedRectVertices(&list, testing.allocator, 0, 0, 100, 40, c, none, @splat(0), @splat(50), @as([4]f32, @splat(20)));
    for (list.items) |v| {
        const dx = (v.x - 50) / 50;
        const dy = (v.y - 20) / 20;
        const d = dx * dx + dy * dy;
        try testing.expect(d < 1e-3 or @abs(d - 1) < 1e-3);
    }
    // The inner edge of a border keeps the width of its own side.
    list.clearRetainingCapacity();
    try appendRoundedRectVertices(&list, testing.allocator, 0, 0, 100, 60, none, c, .{ 2, 6, 4, 8 }, @splat(10), null);
    for (list.items) |v| {
        const inside = v.x > 8.01 and v.x < 93.99 and v.y > 2.01 and v.y < 55.99;
        try testing.expect(!inside or v.x < 10.01 or v.x > 89.99);
    }
}
