//! CPU-only interpolation curves shared by gameplay, animation, and procedural systems.

const std = @import("std");

/// Common easing profiles for normalized time in `[0, 1]`.
pub const Ease = enum { linear, smooth, ease_in, ease_out, ease_in_out };

/// Clamps and evaluates a normalized easing profile.
pub fn ease(mode: Ease, t: f32) f32 {
    const x = std.math.clamp(if (std.math.isFinite(t)) t else 0, 0, 1);
    return switch (mode) {
        .linear => x,
        .smooth => x * x * (3 - 2 * x),
        .ease_in => x * x,
        .ease_out => 1 - (1 - x) * (1 - x),
        .ease_in_out => if (x < 0.5) 2 * x * x else 1 - std.math.pow(f32, -2 * x + 2, 2) / 2,
    };
}

/// Linearly interpolates a scalar without clamping `t`.
pub fn lerp(a: f32, b: f32, t: f32) f32 {
    return a + (b - a) * t;
}

/// Samples a cubic Bezier curve at `t` using the four scalar control points.
pub fn cubicBezier(p0: f32, p1: f32, p2: f32, p3: f32, t: f32) f32 {
    const u = 1 - t;
    return u * u * u * p0 + 3 * u * u * t * p1 + 3 * u * t * t * p2 + t * t * t * p3;
}

/// Samples a Catmull-Rom segment between `p1` and `p2`.
pub fn catmullRom(p0: f32, p1: f32, p2: f32, p3: f32, t: f32) f32 {
    const t2 = t * t;
    const t3 = t2 * t;
    return 0.5 * ((2 * p1) + (-p0 + p2) * t + (2 * p0 - 5 * p1 + 4 * p2 - p3) * t2 + (-p0 + 3 * p1 - 3 * p2 + p3) * t3);
}

/// Linearly interpolates a 2D vector without clamping `t`.
pub fn lerp2(a: [2]f32, b: [2]f32, t: f32) [2]f32 {
    return .{ lerp(a[0], b[0], t), lerp(a[1], b[1], t) };
}

/// Samples a cubic Bezier curve with 2D control points.
pub fn cubicBezier2(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
    return .{ cubicBezier(p0[0], p1[0], p2[0], p3[0], t), cubicBezier(p0[1], p1[1], p2[1], p3[1], t) };
}

/// Samples a Catmull-Rom segment with 2D control points.
pub fn catmullRom2(p0: [2]f32, p1: [2]f32, p2: [2]f32, p3: [2]f32, t: f32) [2]f32 {
    return .{ catmullRom(p0[0], p1[0], p2[0], p3[0], t), catmullRom(p0[1], p1[1], p2[1], p3[1], t) };
}

/// Samples a cubic Bezier curve with 3D control points.
pub fn cubicBezier3(p0: [3]f32, p1: [3]f32, p2: [3]f32, p3: [3]f32, t: f32) [3]f32 {
    return .{
        cubicBezier(p0[0], p1[0], p2[0], p3[0], t),
        cubicBezier(p0[1], p1[1], p2[1], p3[1], t),
        cubicBezier(p0[2], p1[2], p2[2], p3[2], t),
    };
}

/// Samples a Catmull-Rom segment with 3D control points.
pub fn catmullRom3(p0: [3]f32, p1: [3]f32, p2: [3]f32, p3: [3]f32, t: f32) [3]f32 {
    return .{
        catmullRom(p0[0], p1[0], p2[0], p3[0], t),
        catmullRom(p0[1], p1[1], p2[1], p3[1], t),
        catmullRom(p0[2], p1[2], p2[2], p3[2], t),
    };
}

/// Samples a piecewise Catmull-Rom scalar spline. Endpoints are clamped and at least one point is required.
pub fn catmullRomSpline(points: []const f32, t: f32) f32 {
    if (points.len == 0) return 0;
    if (points.len == 1) return points[0];
    const position = std.math.clamp(if (std.math.isFinite(t)) t else 0, 0, 1) * @as(f32, @floatFromInt(points.len - 1));
    const segment: usize = @min(@as(usize, @intFromFloat(position)), points.len - 2);
    const local_t = position - @as(f32, @floatFromInt(segment));
    const p0 = if (segment == 0) points[0] else points[segment - 1];
    const p1 = points[segment];
    const p2 = points[segment + 1];
    const p3 = if (segment + 2 < points.len) points[segment + 2] else points[points.len - 1];
    return catmullRom(p0, p1, p2, p3, local_t);
}

/// Samples a piecewise Catmull-Rom spline through 2D points.
pub fn catmullRomSpline2(points: []const [2]f32, t: f32) [2]f32 {
    if (points.len == 0) return .{ 0, 0 };
    if (points.len == 1) return points[0];
    const position = std.math.clamp(if (std.math.isFinite(t)) t else 0, 0, 1) * @as(f32, @floatFromInt(points.len - 1));
    const segment: usize = @min(@as(usize, @intFromFloat(position)), points.len - 2);
    const local_t = position - @as(f32, @floatFromInt(segment));
    const p0 = if (segment == 0) points[0] else points[segment - 1];
    const p1 = points[segment];
    const p2 = points[segment + 1];
    const p3 = if (segment + 2 < points.len) points[segment + 2] else points[points.len - 1];
    return catmullRom2(p0, p1, p2, p3, local_t);
}

/// Samples a piecewise Catmull-Rom spline through 3D points.
pub fn catmullRomSpline3(points: []const [3]f32, t: f32) [3]f32 {
    if (points.len == 0) return .{ 0, 0, 0 };
    if (points.len == 1) return points[0];
    const position = std.math.clamp(if (std.math.isFinite(t)) t else 0, 0, 1) * @as(f32, @floatFromInt(points.len - 1));
    const segment: usize = @min(@as(usize, @intFromFloat(position)), points.len - 2);
    const local_t = position - @as(f32, @floatFromInt(segment));
    const p0 = if (segment == 0) points[0] else points[segment - 1];
    const p1 = points[segment];
    const p2 = points[segment + 1];
    const p3 = if (segment + 2 < points.len) points[segment + 2] else points[points.len - 1];
    return catmullRom3(p0, p1, p2, p3, local_t);
}

test "easing, Bezier, and Catmull-Rom endpoints are deterministic" {
    const testing = std.testing;
    try testing.expectEqual(@as(f32, 0), ease(.smooth, -1));
    try testing.expectEqual(@as(f32, 1), ease(.smooth, 2));
    try testing.expectApproxEqAbs(@as(f32, 0.5), cubicBezier(0, 0, 1, 1, 0.5), 1e-6);
    try testing.expectEqual(@as(f32, 2), catmullRom(0, 2, 4, 6, 0));
    try testing.expectEqual(@as(f32, 4), catmullRom(0, 2, 4, 6, 1));
    try testing.expectEqual([2]f32{ 0.5, 1 }, lerp2(.{ 0, 0 }, .{ 1, 2 }, 0.5));
    const points = [_]f32{ 2, 4, 7 };
    try testing.expectEqual(@as(f32, 2), catmullRomSpline(&points, 0));
    try testing.expectEqual(@as(f32, 7), catmullRomSpline(&points, 1));
}
