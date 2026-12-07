//! World-space indicator projection helper (3D anchor -> 2D screen coordinates).

const std = @import("std");

/// Projected screen-space result for a 3D world anchor.
pub const ScreenAnchor = struct {
    x: f32 = 0,
    y: f32 = 0,
    depth: f32 = 0,
    visible: bool = false,
};

/// Projects `world_pos` using column-major `view_proj` (`[16]f32`) onto `(viewport_w, viewport_h)`.
/// Sets `visible = false` when behind the camera, outside viewport bounds, or `occluded` is true.
pub fn projectWorldAnchor(
    world_pos: [3]f32,
    view_proj: [16]f32,
    viewport_w: f32,
    viewport_h: f32,
    occluded: bool,
) ScreenAnchor {
    if (occluded or viewport_w <= 0.0 or viewport_h <= 0.0) return .{};

    const wx = world_pos[0];
    const wy = world_pos[1];
    const wz = world_pos[2];

    const cx = view_proj[0] * wx + view_proj[4] * wy + view_proj[8] * wz + view_proj[12];
    const cy = view_proj[1] * wx + view_proj[5] * wy + view_proj[9] * wz + view_proj[13];
    const cz = view_proj[2] * wx + view_proj[6] * wy + view_proj[10] * wz + view_proj[14];
    const cw = view_proj[3] * wx + view_proj[7] * wy + view_proj[11] * wz + view_proj[15];

    if (!std.math.isFinite(cw) or cw <= 1e-5) return .{};

    const ndc_x = cx / cw;
    const ndc_y = cy / cw;
    const ndc_z = cz / cw;

    if (ndc_x < -1.0 or ndc_x > 1.0 or ndc_y < -1.0 or ndc_y > 1.0 or ndc_z < 0.0 or ndc_z > 1.0) {
        return .{};
    }

    const sx = (ndc_x * 0.5 + 0.5) * viewport_w;
    const sy = (0.5 - ndc_y * 0.5) * viewport_h;
    return .{
        .x = sx,
        .y = sy,
        .depth = ndc_z,
        .visible = true,
    };
}

/// Result of projecting and clamping a 3D world anchor to viewport edges.
pub const ClampedScreenAnchor = struct {
    x: f32,
    y: f32,
    on_screen: bool,
    clamped: bool,
    arrow_angle_rad: f32,
};

/// Projects a 3D world position and clamps off-screen or behind-camera anchors to the viewport
/// border (`edge_margin`), computing `arrow_angle_rad` for directional indicators.
pub fn projectWorldAnchorClamped(
    view_proj: [16]f32,
    world_pos: [3]f32,
    viewport_w: f32,
    viewport_h: f32,
    edge_margin: f32,
) ClampedScreenAnchor {
    const raw = projectWorldAnchor(world_pos, view_proj, viewport_w, viewport_h, false);
    if (raw.visible) {
        return .{
            .x = raw.x,
            .y = raw.y,
            .on_screen = true,
            .clamped = false,
            .arrow_angle_rad = 0.0,
        };
    }

    const wx = world_pos[0];
    const wy = world_pos[1];
    const wz = world_pos[2];
    const clip_x = view_proj[0] * wx + view_proj[4] * wy + view_proj[8] * wz + view_proj[12];
    const clip_y = view_proj[1] * wx + view_proj[5] * wy + view_proj[9] * wz + view_proj[13];
    const clip_w = view_proj[3] * wx + view_proj[7] * wy + view_proj[11] * wz + view_proj[15];

    const inv_w = if (@abs(clip_w) > 1e-6) 1.0 / @abs(clip_w) else 1.0;
    const ndc_x = clip_x * inv_w;
    const ndc_y = clip_y * inv_w;
    const proj_x = (ndc_x * 0.5 + 0.5) * viewport_w;
    const proj_y = (0.5 - ndc_y * 0.5) * viewport_h;

    const cx = viewport_w * 0.5;
    const cy = viewport_h * 0.5;
    var dx = proj_x - cx;
    var dy = proj_y - cy;
    if (clip_w <= 0.0) {
        dx = -dx;
        dy = -dy;
    }
    if (@abs(dx) < 1e-4 and @abs(dy) < 1e-4) {
        dy = 1.0;
    }
    const angle = std.math.atan2(dy, dx);
    const max_x = @max(1.0, cx - edge_margin);
    const max_y = @max(1.0, cy - edge_margin);
    const scale_x = if (@abs(dx) > 1e-5) max_x / @abs(dx) else std.math.inf(f32);
    const scale_y = if (@abs(dy) > 1e-5) max_y / @abs(dy) else std.math.inf(f32);
    const s = @min(scale_x, scale_y);

    return .{
        .x = cx + dx * s,
        .y = cy + dy * s,
        .on_screen = false,
        .clamped = true,
        .arrow_angle_rad = angle,
    };
}
