//! Reference GGX functions shared with the renderer's WGSL implementation.

const std = @import("std");

/// Evaluates the height-correlated Smith GGX masking-shadowing term.
/// `alpha2` is the square of microfacet alpha (`perceptual_roughness^4`).
pub fn smithGgxCorrelated(ndotv_in: f32, ndotl_in: f32, alpha2_in: f32) f32 {
    const ndotv = std.math.clamp(ndotv_in, 0.0, 1.0);
    const ndotl = std.math.clamp(ndotl_in, 0.0, 1.0);
    const alpha2 = std.math.clamp(alpha2_in, 0.0, 1.0);
    if (ndotv <= 0.0 or ndotl <= 0.0) return 0.0;

    const lambda_v = ndotl * @sqrt(@max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    const lambda_l = ndotv * @sqrt(@max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    const denom = lambda_v + lambda_l;
    if (denom <= 1e-8) return 0.0;
    return std.math.clamp((2.0 * ndotv * ndotl) / denom, 0.0, 1.0);
}

const Vec3 = struct { x: f32, y: f32, z: f32 };

fn normalize(v: Vec3) Vec3 {
    const len_sq = v.x * v.x + v.y * v.y + v.z * v.z;
    if (len_sq <= 1e-16) return .{ .x = 0, .y = 0, .z = 1 };
    const inv_len = 1.0 / @sqrt(len_sq);
    return .{ .x = v.x * inv_len, .y = v.y * inv_len, .z = v.z * inv_len };
}

fn dot(a: Vec3, b: Vec3) f32 {
    return a.x * b.x + a.y * b.y + a.z * b.z;
}

/// Returns whether a sampled reflection is finite and lies above its surface.
pub fn validReflectionSample(direction: [3]f32, normal: [3]f32) bool {
    for (direction) |component| if (!std.math.isFinite(component)) return false;
    for (normal) |component| if (!std.math.isFinite(component)) return false;
    return direction[0] * normal[0] + direction[1] * normal[1] + direction[2] * normal[2] > 0.0;
}

fn radicalInverseVdc(bits_in: u32) f32 {
    var bits = bits_in;
    bits = (bits << 16) | (bits >> 16);
    bits = ((bits & 0x5555_5555) << 1) | ((bits & 0xAAAA_AAAA) >> 1);
    bits = ((bits & 0x3333_3333) << 2) | ((bits & 0xCCCC_CCCC) >> 2);
    bits = ((bits & 0x0F0F_0F0F) << 4) | ((bits & 0xF0F0_F0F0) >> 4);
    bits = ((bits & 0x00FF_00FF) << 8) | ((bits & 0xFF00_FF00) >> 8);
    return @as(f32, @floatFromInt(bits)) * 2.3283064365386963e-10;
}

fn sampleGgxVndf(view: Vec3, alpha: f32, xi_x: f32, xi_y: f32) Vec3 {
    const stretched = normalize(.{ .x = alpha * view.x, .y = alpha * view.y, .z = view.z });
    const lensq = stretched.x * stretched.x + stretched.y * stretched.y;
    const tangent1 = if (lensq > 1e-12)
        Vec3{ .x = -stretched.y / @sqrt(lensq), .y = stretched.x / @sqrt(lensq), .z = 0 }
    else
        Vec3{ .x = 1, .y = 0, .z = 0 };
    const tangent2 = .{
        .x = stretched.y * tangent1.z - stretched.z * tangent1.y,
        .y = stretched.z * tangent1.x - stretched.x * tangent1.z,
        .z = stretched.x * tangent1.y - stretched.y * tangent1.x,
    };

    const radius = @sqrt(xi_x);
    const phi = 2.0 * std.math.pi * xi_y;
    const disk_x = radius * @cos(phi);
    var disk_y = radius * @sin(phi);
    const blend = 0.5 * (1.0 + stretched.z);
    disk_y = (1.0 - blend) * @sqrt(@max(1.0 - disk_x * disk_x, 0.0)) + blend * disk_y;
    const normal_z = @sqrt(@max(1.0 - disk_x * disk_x - disk_y * disk_y, 0.0));
    const visible_normal = .{
        .x = tangent1.x * disk_x + tangent2.x * disk_y + stretched.x * normal_z,
        .y = tangent1.y * disk_x + tangent2.y * disk_y + stretched.y * normal_z,
        .z = tangent1.z * disk_x + tangent2.z * disk_y + stretched.z * normal_z,
    };
    return normalize(.{
        .x = alpha * visible_normal.x,
        .y = alpha * visible_normal.y,
        .z = @max(visible_normal.z, 0.0),
    });
}

/// Samples a visible GGX microfacet normal in world-local tangent space.
pub fn importanceSampleGgxVndf(view_in: [3]f32, perceptual_roughness_in: f32, xi: [2]f32) [3]f32 {
    const view = normalize(.{ .x = view_in[0], .y = view_in[1], .z = view_in[2] });
    const roughness = std.math.clamp(perceptual_roughness_in, 0.045, 1.0);
    const h = sampleGgxVndf(view, roughness * roughness, std.math.clamp(xi[0], 0.0, 1.0), std.math.clamp(xi[1], 0.0, 1.0));
    return .{ h.x, h.y, h.z };
}

fn smithGgxOne(ndotv_in: f32, alpha2: f32) f32 {
    const ndotv = std.math.clamp(ndotv_in, 0.0, 1.0);
    const root = @sqrt(@max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    return (2.0 * ndotv) / @max(ndotv + root, 1e-8);
}

/// Integrates the single-scattering GGX specular BRDF under a white furnace.
/// VNDF importance sampling keeps the regression stable for narrow lobes.
pub fn whiteFurnaceReflectance(roughness_in: f32, ndotv_in: f32, sample_count: u32) f32 {
    if (sample_count == 0) return 0.0;
    const roughness = std.math.clamp(roughness_in, 0.045, 1.0);
    const ndotv = std.math.clamp(ndotv_in, 1e-3, 1.0);
    const alpha = roughness * roughness;
    const alpha2 = alpha * alpha;
    const view = Vec3{ .x = @sqrt(@max(1.0 - ndotv * ndotv, 0.0)), .y = 0, .z = ndotv };
    const view_g1 = smithGgxOne(ndotv, alpha2);
    var sum: f64 = 0.0;

    for (0..sample_count) |i| {
        const index: u32 = @intCast(i);
        const xi_x = (@as(f32, @floatFromInt(index)) + 0.5) / @as(f32, @floatFromInt(sample_count));
        const xi_y = radicalInverseVdc(index);
        const half_vector = sampleGgxVndf(view, alpha, xi_x, xi_y);
        const view_half = dot(view, half_vector);
        if (view_half <= 0.0) continue;
        const light = .{
            .x = 2.0 * view_half * half_vector.x - view.x,
            .y = 2.0 * view_half * half_vector.y - view.y,
            .z = 2.0 * view_half * half_vector.z - view.z,
        };
        const ndotl = light.z;
        if (ndotl <= 0.0) continue;

        // For VNDF sampling, BRDF * cos / pdf simplifies to F * G2/G1(V).
        // F0 = 1 is the maximal-energy white-furnace case.
        sum += @as(f64, @floatCast(smithGgxCorrelated(ndotv, ndotl, alpha2) / @max(view_g1, 1e-8)));
    }

    return @floatCast(sum / @as(f64, @floatFromInt(sample_count)));
}

/// Integrates the double-Fresnel transmission of a white layered diffuse lobe.
pub fn layeredDiffuseWhiteFurnaceReflectance(f0_in: f32, ndotv_in: f32, metallic_in: f32, sample_count: u32) f32 {
    if (sample_count == 0) return 0.0;
    const f0 = std.math.clamp(f0_in, 0.0, 1.0);
    const ndotv = std.math.clamp(ndotv_in, 0.0, 1.0);
    const metallic = std.math.clamp(metallic_in, 0.0, 1.0);
    const fresnel_v = f0 + (1.0 - f0) * std.math.pow(f32, 1.0 - ndotv, 5.0);
    var transmission_in_sum: f64 = 0.0;
    for (0..sample_count) |i| {
        const index: u32 = @intCast(i);
        const xi = (@as(f32, @floatFromInt(index)) + 0.5) / @as(f32, @floatFromInt(sample_count));
        // Cosine-weighted hemisphere sampling turns the Lambertian integral into a mean.
        const ndotl = @sqrt(@max(1.0 - xi, 0.0));
        const fresnel_l = f0 + (1.0 - f0) * std.math.pow(f32, 1.0 - ndotl, 5.0);
        transmission_in_sum += @as(f64, 1.0 - fresnel_l);
    }
    const mean_transmission_in = transmission_in_sum / @as(f64, @floatFromInt(sample_count));
    const transmission_out = 1.0 - fresnel_v;
    return @floatCast(@as(f64, 1.0 - metallic) * @as(f64, transmission_out) * mean_transmission_in);
}
