//! Optional material-aware screen-space transport (SSR + SSGI). Resources exist only while a view uses it.
//!
//! The lit pass writes surface/diffuse/specular metadata next to the HDR colour; a Hi-Z min/max pyramid of the
//! depth buffer lives in one storage buffer, and a fullscreen pass ray-marches it to replace indirect lighting.
const std = @import("std");

/// Uniform block of `screen_transport_fs.wgsl` (`ScreenParams`).
pub const Params = extern struct {
    view_proj: [16]f32,
    inv_view_proj: [16]f32,
    camera_gain: [4]f32,
    controls: [4]f32,
    levels: [16][4]u32,
    budget: [4]u32,
    frame: [4]u32,
    temporal: [4]f32,
    output_size: [4]u32,
};

/// Dimensions supplied to the full-resolution edge-aware transport reconstruction pass.
pub const CompositeParams = extern struct { trace_size: [2]u32, source_size: [2]u32 };

/// Uniform block of `hiz_reduce_cs.wgsl` (`ReduceParams`).
pub const ReduceParams = extern struct { src: [4]u32, dst: [4]u32 };

/// Minimum color-attachment limits required by the PBR G-buffer, including the motion-vector target.
pub const MIN_PBR_COLOR_ATTACHMENTS: u32 = 5;
/// Minimum aggregate bytes per sample required by the PBR color attachments.
pub const MIN_PBR_COLOR_ATTACHMENT_BYTES_PER_SAMPLE: u32 = 48;

/// Color attachment limits needed to create the PBR render pipeline with screen transport metadata.
pub fn supportsPbrColorAttachments(max_attachments: u32, bytes_per_sample: u32) bool {
    return max_attachments >= MIN_PBR_COLOR_ATTACHMENTS and bytes_per_sample >= MIN_PBR_COLOR_ATTACHMENT_BYTES_PER_SAMPLE;
}

/// GPU memory estimate for the screen-transport color targets and Hi-Z depth pyramid.
pub const MemoryEstimate = struct {
    full_resolution_bytes: u64,
    trace_resolution_bytes: u64,
    hiz_bytes: u64,

    /// Returns the sum of the estimated target and pyramid allocations.
    pub fn totalBytes(self: MemoryEstimate) u64 {
        return self.full_resolution_bytes + self.trace_resolution_bytes + self.hiz_bytes;
    }
};

/// Estimates screen-transport allocations for an output size, tracing mode, and active SSR history.
/// Full-resolution attachments use 40 bytes per output pixel. Trace targets use 40 bytes without SSR history
/// ping-pong, or 48 bytes when both SSR history surfaces are active.
pub fn estimateMemory(width: u32, height: u32, half_resolution: bool, ssr_enabled: bool) !MemoryEstimate {
    const layout = try Layout.init(width, height);
    const full_pixels = @as(u64, width) * height;
    const trace_width = if (half_resolution) @max((width + 1) / 2, 1) else width;
    const trace_height = if (half_resolution) @max((height + 1) / 2, 1) else height;
    const trace_pixels = @as(u64, trace_width) * trace_height;
    return .{
        .full_resolution_bytes = full_pixels * 40,
        .trace_resolution_bytes = trace_pixels * @as(u64, if (ssr_enabled) 48 else 40),
        .hiz_bytes = layout.bytes,
    };
}

/// Sanitizes a signed RGB transport delta before writing it to an rgba16float history target.
pub fn sanitizeDelta(value: [3]f32) [3]f32 {
    var result = value;
    for (&result) |*channel| {
        if (!std.math.isFinite(channel.*)) {
            channel.* = 0;
        } else {
            channel.* = std.math.clamp(channel.*, -65000.0, 65000.0);
        }
    }
    return result;
}

/// Composites a signed transport delta over nonnegative HDR radiance.
pub fn compositeRadiance(hdr: [3]f32, delta: [3]f32) [3]f32 {
    const safe_delta = sanitizeDelta(delta);
    return .{
        @max(hdr[0] + safe_delta[0], 0),
        @max(hdr[1] + safe_delta[1], 0),
        @max(hdr[2] + safe_delta[2], 0),
    };
}

/// Returns the geometry multiplier for a GGX VNDF sample with the correlated Smith PBR BRDF.
pub fn ggxVndfCorrelatedGeometry(ndotv_in: f32, ndotl_in: f32, alpha2_in: f32) f32 {
    const ndotv = std.math.clamp(ndotv_in, 0.0, 1.0);
    const alpha2 = std.math.clamp(alpha2_in, 0.0, 1.0);
    if (ndotv <= 0.0 or ndotl_in <= 0.0) return 0;
    const root_v = @sqrt(@max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    const ndotl = std.math.clamp(ndotl_in, 0.0, 1.0);
    const root_l = @sqrt(@max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    const g1_v = (2.0 * ndotv) / @max(ndotv + root_v, 0.001);
    const lambda_v = ndotl * root_v;
    const lambda_l = ndotv * root_l;
    const g2_correlated = (2.0 * ndotv * ndotl) / @max(lambda_v + lambda_l, 0.001);
    return g2_correlated / @max(g1_v, 0.001);
}

comptime {
    if (@sizeOf(Params) != 480 or @sizeOf(CompositeParams) != 16 or @sizeOf(ReduceParams) != 32) @compileError("Screen transport ABI mismatch");
}

/// Memory layout of the Hi-Z pyramid inside the bounds buffer: level 0 is full resolution, each next level halves
/// (rounding up) until 1x1. Entries are `vec2<f32>` (min, max depth).
pub const Layout = struct {
    /// Per level: offset in texels, width, height, unused.
    levels: [16][4]u32 = @splat(.{ 0, 0, 0, 0 }),
    count: u32 = 0,
    bytes: u32 = 0,

    pub fn init(width: u32, height: u32) !Layout {
        if (width == 0 or height == 0 or width > 16384 or height > 16384) return error.InvalidScreenDimensions;
        var result: Layout = .{};
        var w = width;
        var h = height;
        var offset: u64 = 0;
        while (true) {
            if (result.count >= 16) return error.InvalidScreenDimensions;
            result.levels[result.count] = .{ @intCast(offset), w, h, 0 };
            result.count += 1;
            offset += @as(u64, w) * h;
            if (offset * 8 > 128 * 1024 * 1024) return error.ScreenBufferTooLarge;
            if (w == 1 and h == 1) break;
            w = (w + 1) / 2;
            h = (h + 1) / 2;
        }
        result.bytes = @intCast(offset * 8);
        return result;
    }

    /// Reduce parameters for pyramid level `index`: level 0 reads the depth texture, others the previous level.
    pub fn reduceParams(self: *const Layout, index: usize) ReduceParams {
        var src = if (index == 0) self.levels[0] else self.levels[index - 1];
        src[3] = if (index == 0) 1 else 0;
        return .{ .src = src, .dst = self.levels[index] };
    }
};

test "pyramid halves with ceiling until 1x1" {
    const layout = try Layout.init(5, 3);
    try std.testing.expectEqual(@as(u32, 4), layout.count); // 5x3, 3x2, 2x1, 1x1
    try std.testing.expectEqual(@as(u32, 3), layout.levels[1][1]);
    try std.testing.expectEqual(@as(u32, 2), layout.levels[1][2]);
    try std.testing.expectEqual(@as(u32, 1), layout.levels[3][1]);
    try std.testing.expectEqual(@as(u32, (15 + 6 + 2 + 1) * 8), layout.bytes);
}

test "invalid sizes are rejected" {
    try std.testing.expectError(error.InvalidScreenDimensions, Layout.init(0, 10));
    try std.testing.expectError(error.InvalidScreenDimensions, Layout.init(20000, 10));
}

test "PBR color attachment capability threshold includes motion vectors" {
    try std.testing.expect(!supportsPbrColorAttachments(4, 48));
    try std.testing.expect(!supportsPbrColorAttachments(5, 47));
    try std.testing.expect(supportsPbrColorAttachments(5, 48));
    try std.testing.expect(supportsPbrColorAttachments(8, 64));
}

test "screen transport memory estimate accounts for half-resolution trace targets" {
    const full = try estimateMemory(5, 3, false, true);
    try std.testing.expectEqual(@as(u64, 600), full.full_resolution_bytes);
    try std.testing.expectEqual(@as(u64, 720), full.trace_resolution_bytes);
    try std.testing.expectEqual(@as(u64, 192), full.hiz_bytes);
    try std.testing.expectEqual(@as(u64, 1512), full.totalBytes());

    const half = try estimateMemory(5, 3, true, true);
    try std.testing.expectEqual(@as(u64, 288), half.trace_resolution_bytes);
    try std.testing.expectEqual(@as(u64, 1080), half.totalBytes());

    const ssgi_only = try estimateMemory(5, 3, true, false);
    try std.testing.expectEqual(@as(u64, 240), ssgi_only.trace_resolution_bytes);
    try std.testing.expectEqual(@as(u64, 1032), ssgi_only.totalBytes());
}

test "screen transport preserves signed darkening deltas and sanitizes history values" {
    const composed = compositeRadiance(.{ 0.8, 0.7, 0.1 }, .{ -0.6, -0.1, -0.3 });
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), composed[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), composed[1], 1e-6);
    try std.testing.expectEqual(@as(f32, 0.0), composed[2]);
    try std.testing.expectEqual([3]f32{ 0, 65000, -65000 }, sanitizeDelta(.{ std.math.nan(f32), 70000, -70000 }));
}

test "GGX VNDF geometry uses correlated Smith G2 divided by view G1" {
    const ndotv: f32 = 0.4;
    const ndotl: f32 = 0.7;
    const alpha2: f32 = 0.0625;
    const root_v = @sqrt(ndotv * ndotv * (1.0 - alpha2) + alpha2);
    const g1_v = (2.0 * ndotv) / (ndotv + root_v);
    const root_l = @sqrt(ndotl * ndotl * (1.0 - alpha2) + alpha2);
    const g2_correlated = (2.0 * ndotv * ndotl) / (ndotl * root_v + ndotv * root_l);
    const expected = g2_correlated / g1_v;
    try std.testing.expectApproxEqAbs(expected, ggxVndfCorrelatedGeometry(ndotv, ndotl, alpha2), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), ggxVndfCorrelatedGeometry(ndotv, 0, alpha2));
}
