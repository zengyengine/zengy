//! Agnostic Split-Sum Image-Based Lighting (`src/renderer/render_3d/ibl.zig`).
//!
//! Computes backend-neutral:
//! - Band 0-2 Spherical Harmonic (SH9) diffuse irradiance coefficients
//! - Procedural equirectangular HDR sky maps + prefiltered specular mip chains
//! - 2D GGX BRDF integration LUT (`F0 * scale + bias`)

const std = @import("std");
const brdf_math = @import("brdf_math.zig");
const pbr = @import("pbr.zig");

/// 9 RGB spherical-harmonic coefficients (bands 0-2) pre-convolved with the Lambertian cosine lobe.
pub const SkyDiffuseSH = struct {
    coeffs: [9][3]f32 = @splat(.{ 0, 0, 0 }),
};

/// Cardinal diffuse samples used to provide a compact sky model to systems that cannot sample the full environment.
pub const SkyAmbientSamples = struct {
    zenith: [3]f32,
    horizon: [3]f32,
    ground: [3]f32,
};

/// Evaluates the 9 real spherical-harmonic basis functions for a normalized direction `n`.
pub fn evaluateShBasis(n: [3]f32) [9]f32 {
    const x = n[0];
    const y = n[1];
    const z = n[2];
    return .{
        0.282095,
        0.488603 * y,
        0.488603 * z,
        0.488603 * x,
        1.092548 * x * y,
        1.092548 * y * z,
        0.315392 * (3.0 * z * z - 1.0),
        1.092548 * x * z,
        0.546274 * (x * x - y * y),
    };
}

/// Evaluates diffuse irradiance from `sh` along surface normal `normal`.
pub fn evaluateSkyDiffuse(sh: *const SkyDiffuseSH, normal: [3]f32) [3]f32 {
    const b = evaluateShBasis(normal);
    var out = [3]f32{ 0, 0, 0 };
    for (0..9) |i| {
        out[0] += sh.coeffs[i][0] * b[i];
        out[1] += sh.coeffs[i][1] * b[i];
        out[2] += sh.coeffs[i][2] * b[i];
    }
    return .{ @max(out[0], 0.0), @max(out[1], 0.0), @max(out[2], 0.0) };
}

/// Samples the same diffuse SH used by PBR for compact environment consumers such as Helios GI.
pub fn sampleSkyAmbient(sh: *const SkyDiffuseSH) SkyAmbientSamples {
    return .{
        .zenith = evaluateSkyDiffuse(sh, .{ 0, 1, 0 }),
        .horizon = evaluateSkyDiffuse(sh, .{ 1, 0, 0 }),
        .ground = evaluateSkyDiffuse(sh, .{ 0, -1, 0 }),
    };
}

/// Maps equirectangular UV `(u, v)` in `[0, 1]^2` to a unit world direction.
pub fn skyDirectionFromUv(u: f32, v: f32) [3]f32 {
    const phi = (u - 0.5) * 2.0 * std.math.pi;
    const theta = v * std.math.pi;
    const sin_t = @sin(theta);
    return .{
        sin_t * @sin(phi),
        @cos(theta),
        -sin_t * @cos(phi),
    };
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn normalize3(v: [3]f32) [3]f32 {
    const len = @sqrt(dot3(v, v));
    if (len < 1e-6) return .{ 0, 1, 0 };
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

const ScatteringPhases = struct { rayleigh: f32, mie: f32 };

fn scatteringPhases(view_direction: [3]f32, sun_direction: [3]f32) ScatteringPhases {
    const mu = std.math.clamp(dot3(view_direction, sun_direction), -1.0, 1.0);
    const mie_g: f32 = 0.76;
    return .{
        .rayleigh = 3.0 / (16.0 * std.math.pi) * (1.0 + mu * mu),
        .mie = (1.0 - mie_g * mie_g) / (4.0 * std.math.pi * std.math.pow(f32, @max(1.0 + mie_g * mie_g - 2.0 * mie_g * mu, 1e-3), 1.5)),
    };
}

/// Generates a linear HDR `[4]f32` equirectangular sky image matching `sky.frag`.
pub fn generateProceduralEquirectSky(
    allocator: std.mem.Allocator,
    sky: pbr.SkyEnvironment,
    sun_dir_raw: [3]f32,
    sun_col: [3]f32,
    sun_intensity: f32,
    width: u32,
    height: u32,
) ![][4]f32 {
    const pixels = try allocator.alloc([4]f32, @as(usize, width) * @as(usize, height));
    const sun_dir = normalize3(sun_dir_raw);
    const sun_elev = std.math.clamp(1.0 - @abs(sun_dir[1]) * 2.0, 0.0, 1.0);

    for (0..height) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(height));
        for (0..width) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(width));
            const dir = skyDirectionFromUv(u, v);

            var col: [3]f32 = undefined;
            if (sky.kind == .solid_color) {
                col = sky.solid_color;
            } else {
                const h = std.math.clamp(dir[1], -1.0, 1.0);
                if (h >= 0.0) {
                    const t = std.math.pow(f32, h, 0.55);
                    for (0..3) |c_i| {
                        col[c_i] = sky.horizon_tint[c_i] + (sky.sky_tint[c_i] - sky.horizon_tint[c_i]) * t;
                    }
                } else {
                    const t = std.math.clamp(-h * 4.0, 0.0, 1.0);
                    for (0..3) |c_i| {
                        col[c_i] = sky.horizon_tint[c_i] + (sky.ground_albedo[c_i] - sky.horizon_tint[c_i]) * t;
                    }
                }

                const sunset_w = std.math.pow(f32, 1.0 - @abs(h), 4.0) * sun_elev * 0.45 * sky.atmosphere_thickness;
                const sunset = [3]f32{ 1.4, 0.77, 0.35 };
                for (0..3) |c_i| {
                    col[c_i] += (sunset[c_i] - col[c_i]) * sunset_w;
                }

                if (sky.sun_disk != .none) {
                    const cos_theta = std.math.clamp(dot3(dir, sun_dir), 0.0, 1.0);
                    const halo = if (sky.sun_disk == .high_quality) std.math.pow(f32, cos_theta, 32.0) * 0.45 else 0.0;
                    const r = @max(sky.sun_size, 0.005);
                    const ang = std.math.acos(cos_theta);
                    const disc: f32 = if (ang < r) 1.0 else 0.0;
                    for (0..3) |c_i| {
                        col[c_i] += sun_col[c_i] * (disc * sun_intensity * 3.5 + halo * sun_intensity);
                    }
                }
            }
            pixels[y * width + x] = .{ @max(col[0], 0.0), @max(col[1], 0.0), @max(col[2], 0.0), 1.0 };
        }
    }
    return pixels;
}

/// Generates a compact single-scattering atmosphere using Kajiya's Rayleigh, Mie, and ozone coefficients.
/// It is intentionally a CPU IBL build step, so the visible sky, diffuse SH, and specular mips share one source.
pub fn generatePhysicalAtmosphereEquirectSky(
    allocator: std.mem.Allocator,
    sky: pbr.SkyEnvironment,
    sun_dir_raw: [3]f32,
    sun_col: [3]f32,
    sun_intensity: f32,
    width: u32,
    height: u32,
    include_sun_disc: bool,
) ![][4]f32 {
    const pixels = try allocator.alloc([4]f32, @as(usize, width) * @as(usize, height));
    fillPhysicalAtmosphereEquirectSky(pixels, sky, sun_dir_raw, sun_col, sun_intensity, width, height, 0, height, include_sun_disc);
    return pixels;
}

/// Fills a row range of a physical atmosphere map so long IBL rebuilds can be divided over frames.
pub fn fillPhysicalAtmosphereEquirectSky(
    pixels: [][4]f32,
    sky: pbr.SkyEnvironment,
    sun_dir_raw: [3]f32,
    sun_col: [3]f32,
    sun_intensity: f32,
    width: u32,
    height: u32,
    row_start: u32,
    row_end: u32,
    include_sun_disc: bool,
) void {
    const sun_dir = normalize3(sun_dir_raw);
    const planet_radius: f32 = 6_371_000.0;
    const atmosphere_radius = planet_radius + 100_000.0;
    const observer_radius = planet_radius + std.math.clamp(sky.observer_altitude_m, 0.0, 80_000.0);
    const beta_rayleigh = [3]f32{ 5.802e-6, 13.558e-6, 33.100e-6 };
    const beta_mie = [3]f32{ 3.996e-6, 3.996e-6, 3.996e-6 };
    const beta_ozone = [3]f32{ 0.650e-6, 1.881e-6, 0.085e-6 };
    const rayleigh_scale = @max(sky.rayleigh_scale, 0.0) * @max(sky.atmosphere_thickness, 0.0);
    const mie_scale = @max(sky.mie_scale, 0.0) * @max(sky.atmosphere_thickness, 0.0);
    const ozone_scale = @max(sky.ozone_scale, 0.0) * @max(sky.atmosphere_thickness, 0.0);
    const steps: usize = 12;

    for (row_start..@min(row_end, height)) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(height));
        for (0..width) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(width));
            const dir = skyDirectionFromUv(u, v);
            const phases = scatteringPhases(dir, sun_dir);
            const b = dot3(dir, .{ 0, 1, 0 });
            const c = observer_radius * observer_radius - atmosphere_radius * atmosphere_radius;
            const disc = b * b * observer_radius * observer_radius - c;
            const outer_distance = @max(-observer_radius * b + @sqrt(@max(disc, 0.0)), 0.0);
            const ground_disc = b * b * observer_radius * observer_radius - (observer_radius * observer_radius - planet_radius * planet_radius);
            const hits_ground = b < 0.0 and ground_disc >= 0.0;
            const ground_distance = if (hits_ground) -observer_radius * b - @sqrt(ground_disc) else outer_distance;
            const view_distance = @min(outer_distance, ground_distance);
            var view_r: f32 = 0.0;
            var view_m: f32 = 0.0;
            var view_o: f32 = 0.0;
            var radiance: [3]f32 = .{ 0, 0, 0 };
            const ds = view_distance / @as(f32, @floatFromInt(steps));
            for (0..steps) |step| {
                const distance = (@as(f32, @floatFromInt(step)) + 0.5) * ds;
                const sample_position = [3]f32{ dir[0] * distance, observer_radius + dir[1] * distance, dir[2] * distance };
                const h2 = @max(dot3(sample_position, sample_position), 0.0);
                const altitude = @max(@sqrt(h2) - planet_radius, 0.0);
                const density_r = @exp(-altitude / 8_000.0) * rayleigh_scale;
                const density_m = @exp(-altitude / 1_200.0) * mie_scale;
                const ozone_height = @max(1.0 - @abs(altitude - 25_000.0) / 15_000.0, 0.0) * ozone_scale;
                const sample_radius = planet_radius + altitude;
                const sample_normal = normalize3(sample_position);
                const sun_b = dot3(sample_normal, sun_dir);
                const sun_disc = sun_b * sun_b * sample_radius * sample_radius - (sample_radius * sample_radius - atmosphere_radius * atmosphere_radius);
                const sun_ground_disc = sun_b * sun_b * sample_radius * sample_radius - (sample_radius * sample_radius - planet_radius * planet_radius);
                const sun_occluded = sun_b < 0.0 and sun_ground_disc >= 0.0;
                const sun_visible_at_sample = !sun_occluded and sun_disc > 0.0;
                const sun_distance = if (sun_visible_at_sample) -sample_radius * sun_b + @sqrt(sun_disc) else 0.0;
                var sun_r: f32 = 0.0;
                var sun_m: f32 = 0.0;
                var sun_o: f32 = 0.0;
                const light_steps: usize = 4;
                const light_ds = sun_distance / @as(f32, @floatFromInt(light_steps));
                for (0..light_steps) |light_step| {
                    const ld = (@as(f32, @floatFromInt(light_step)) + 0.5) * light_ds;
                    const lh2 = @max(sample_radius * sample_radius + ld * ld + 2.0 * sample_radius * ld * sun_b, 0.0);
                    const lh = @max(@sqrt(lh2) - planet_radius, 0.0);
                    sun_r += @exp(-lh / 8_000.0) * rayleigh_scale * light_ds;
                    sun_m += @exp(-lh / 1_200.0) * mie_scale * light_ds;
                    sun_o += @max(1.0 - @abs(lh - 25_000.0) / 15_000.0, 0.0) * ozone_scale * light_ds;
                }
                view_r += density_r * ds;
                view_m += density_m * ds;
                view_o += ozone_height * ds;
                for (0..3) |channel| {
                    const extinction = beta_rayleigh[channel] * (view_r + sun_r) + beta_mie[channel] * (view_m + sun_m) + beta_ozone[channel] * (view_o + sun_o);
                    const transmittance = @exp(-@min(extinction, 80.0));
                    const scatter = if (sun_visible_at_sample)
                        beta_rayleigh[channel] * density_r * phases.rayleigh + beta_mie[channel] * density_m * phases.mie
                    else
                        0.0;
                    // The renderer's directional-light value is normalized from lux, not solar radiance.
                    // Convert that engine unit to the radiance scale implied by the tabulated per-metre coefficients.
                    radiance[channel] += @max(sun_col[channel], 0.0) * @max(sun_intensity, 0.0) * 24.0 * scatter * transmittance * ds;
                }
            }
            if (hits_ground) {
                const ground = @max(0.0, -dir[1]) * 0.08;
                for (0..3) |channel| radiance[channel] += sky.ground_albedo[channel] * ground;
            }
            if (include_sun_disc and sky.sun_disk != .none and sun_intensity > 0.0 and !hits_ground) {
                const cos_theta = std.math.clamp(dot3(dir, sun_dir), 0.0, 1.0);
                const angle = std.math.acos(cos_theta);
                if (angle < @max(sky.sun_size, 0.005)) {
                    for (0..3) |channel| radiance[channel] += sun_col[channel] * sun_intensity * 2.0;
                }
            }
            pixels[y * width + x] = .{ @min(@max(radiance[0], 0.0), 65_000.0), @min(@max(radiance[1], 0.0), 65_000.0), @min(@max(radiance[2], 0.0), 65_000.0), 1.0 };
        }
    }
}

/// Rotates an equirectangular map around the vertical axis, in place: `out(u) = in(u + turns)`.
/// `turns` is a fraction of a full revolution; positive values move the image toward +u. The sky shader
/// applies the same convention to the HDRI texture, so the IBL and the visible sky stay aligned.
pub fn rotateEquirectColumns(allocator: std.mem.Allocator, pixels: [][4]f32, width: u32, height: u32, turns: f32) !void {
    const w: usize = width;
    const h: usize = height;
    if (w <= 1 or h == 0 or pixels.len < w * h or !std.math.isFinite(turns)) return;

    const w_f: f32 = @floatFromInt(w);
    const shift_f = @mod(turns, 1.0) * w_f;
    const nearest = @round(shift_f);

    if (@abs(shift_f - nearest) < 1e-5) {
        const shift: usize = @as(usize, @intFromFloat(nearest)) % w;
        if (shift == 0) return;

        const tmp = try allocator.alloc([4]f32, w * h);
        defer allocator.free(tmp);
        for (0..h) |row| {
            for (0..w) |col| {
                tmp[row * w + col] = pixels[row * w + (col + shift) % w];
            }
        }
        @memcpy(pixels[0 .. w * h], tmp);
        return;
    }

    const base_col_f = @floor(shift_f);
    const shift_int: usize = @as(usize, @intFromFloat(base_col_f)) % w;
    const alpha = shift_f - base_col_f;
    const inv_alpha = 1.0 - alpha;

    const tmp = try allocator.alloc([4]f32, w * h);
    defer allocator.free(tmp);
    for (0..h) |row| {
        const row_base = row * w;
        for (0..w) |col| {
            const c0 = (col + shift_int) % w;
            const c1 = (c0 + 1) % w;
            const p0 = pixels[row_base + c0];
            const p1 = pixels[row_base + c1];
            tmp[row_base + col] = .{
                p0[0] * inv_alpha + p1[0] * alpha,
                p0[1] * inv_alpha + p1[1] * alpha,
                p0[2] * inv_alpha + p1[2] * alpha,
                p0[3] * inv_alpha + p1[3] * alpha,
            };
        }
    }
    @memcpy(pixels[0 .. w * h], tmp);
}

/// Projects an equirectangular HDR sky image into cosine-convolved SH9 irradiance coefficients.
pub fn projectSkyDiffuse(pixels: []const [4]f32, width: u32, height: u32) SkyDiffuseSH {
    // Cosine lobe zonal harmonics weights (Ramamoorthi & Hanrahan 2001), divided by pi.
    const a0: f32 = 1.0;
    const a1: f32 = 2.0 / 3.0;
    const a2: f32 = 0.25;
    const band_weights = [9]f32{ a0, a1, a1, a1, a2, a2, a2, a2, a2 };

    var sh = SkyDiffuseSH{};
    const d_phi = (2.0 * std.math.pi) / @as(f32, @floatFromInt(width));
    const d_theta = std.math.pi / @as(f32, @floatFromInt(height));

    for (0..height) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(height));
        const sin_theta = @sin(v * std.math.pi);
        const d_omega = sin_theta * d_phi * d_theta;
        for (0..width) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(width));
            const dir = skyDirectionFromUv(u, v);
            const b = evaluateShBasis(dir);
            const px = pixels[y * width + x];
            for (0..9) |i| {
                const w = b[i] * d_omega;
                sh.coeffs[i][0] += px[0] * w;
                sh.coeffs[i][1] += px[1] * w;
                sh.coeffs[i][2] += px[2] * w;
            }
        }
    }
    for (0..9) |i| {
        for (0..3) |c_i| {
            sh.coeffs[i][c_i] *= band_weights[i];
        }
    }
    return sh;
}

/// Generates a separable box/gaussian-blurred prefiltered mip chain from base `pixels` (`width x height`).
/// Caller owns the returned slice of mip slices (free each with `allocator.free`, then `allocator.free(mips)`).
/// Width and height of mip `lvl` of the prefiltered environment chain (level 0 is the base size).
pub fn envMipSize(base_w: u32, base_h: u32, lvl: u32) [2]u32 {
    var w = base_w;
    var h = base_h;
    var i: u32 = 0;
    while (i < lvl) : (i += 1) {
        w = @max(w / 2, 2);
        h = @max(h / 2, 2);
    }
    return .{ w, h };
}

/// Builds all `levels` of the prefiltered environment chain. Level 0 is a copy of the base image.
pub fn buildPrefilteredEnvMips(
    allocator: std.mem.Allocator,
    base_pixels: []const [4]f32,
    base_w: u32,
    base_h: u32,
    levels: u32,
) ![][][4]f32 {
    const mips = try allocator.alloc([][4]f32, levels);
    if (levels == 0) return mips;
    var initialized: usize = 0;
    errdefer {
        for (mips[0..initialized]) |m| allocator.free(m);
        allocator.free(mips);
    }
    mips[0] = try allocator.dupe([4]f32, base_pixels);
    initialized += 1;
    for (1..levels) |lvl| {
        mips[lvl] = try buildPrefilteredEnvMipLevel(allocator, base_pixels, base_w, base_h, levels, @intCast(lvl));
        initialized += 1;
    }
    return mips;
}

/// Builds one prefiltered level (`lvl >= 1`) of the chain; the result is owned by the caller.
/// Callers that must bound per-frame CPU cost build the chain one level at a time.
pub fn buildPrefilteredEnvMipLevel(
    allocator: std.mem.Allocator,
    base_pixels: []const [4]f32,
    base_w: u32,
    base_h: u32,
    levels: u32,
    lvl: u32,
) ![][4]f32 {
    std.debug.assert(lvl >= 1 and lvl < levels);
    const sample_count: u32 = 16;
    {
        const size = envMipSize(base_w, base_h, lvl);
        const cur_w = size[0];
        const cur_h = size[1];
        const dst = try allocator.alloc([4]f32, @as(usize, cur_w) * @as(usize, cur_h));
        errdefer allocator.free(dst);
        const roughness = @as(f32, @floatFromInt(lvl)) / @as(f32, @floatFromInt(@max(levels - 1, 1)));
        // The tangent-space GGX samples depend only on the sample index and roughness, not on the texel.
        var tangent_samples: [sample_count][3]f32 = undefined;
        for (&tangent_samples, 0..) |*sample, s_i| {
            const xi = [2]f32{
                @as(f32, @floatFromInt(s_i)) / @as(f32, @floatFromInt(sample_count)),
                radicalInverseVdC(@intCast(s_i)),
            };
            sample.* = importanceSampleGGX(xi, @max(roughness, 0.08));
        }

        for (0..cur_h) |y| {
            const v = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(cur_h));
            for (0..cur_w) |x| {
                const u = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(cur_w));
                const N = skyDirectionFromUv(u, v);
                const up = if (@abs(N[1]) < 0.999) [3]f32{ 0, 1, 0 } else [3]f32{ 1, 0, 0 };
                // Tangent = normalize(cross(up, N))
                const tx_raw = [3]f32{
                    up[1] * N[2] - up[2] * N[1],
                    up[2] * N[0] - up[0] * N[2],
                    up[0] * N[1] - up[1] * N[0],
                };
                const T = normalize3(tx_raw);
                const B = [3]f32{
                    N[1] * T[2] - N[2] * T[1],
                    N[2] * T[0] - N[0] * T[2],
                    N[0] * T[1] - N[1] * T[0],
                };

                var sum = [3]f32{ 0, 0, 0 };
                var weight_total: f32 = 0.0;
                for (tangent_samples) |H_t| {
                    const H = normalize3(.{
                        T[0] * H_t[0] + B[0] * H_t[1] + N[0] * H_t[2],
                        T[1] * H_t[0] + B[1] * H_t[1] + N[1] * H_t[2],
                        T[2] * H_t[0] + B[2] * H_t[1] + N[2] * H_t[2],
                    });
                    const n_dot_h = @max(dot3(N, H), 0.0);
                    const L = normalize3(.{
                        2.0 * n_dot_h * H[0] - N[0],
                        2.0 * n_dot_h * H[1] - N[1],
                        2.0 * n_dot_h * H[2] - N[2],
                    });
                    const n_dot_l = @max(dot3(N, L), 0.0);
                    if (n_dot_l > 0.0) {
                        const su = std.math.atan2(L[0], -L[2]) / (2.0 * std.math.pi) + 0.5;
                        const sv = std.math.acos(std.math.clamp(L[1], -1.0, 1.0)) / std.math.pi;
                        const sx: usize = @intCast(@mod(@as(isize, @intFromFloat(su * @as(f32, @floatFromInt(base_w)))), @as(isize, @intCast(base_w))));
                        const sy: usize = @intCast(std.math.clamp(@as(isize, @intFromFloat(sv * @as(f32, @floatFromInt(base_h)))), 0, @as(isize, @intCast(base_h - 1))));
                        const p = base_pixels[sy * base_w + sx];
                        sum[0] += p[0] * n_dot_l;
                        sum[1] += p[1] * n_dot_l;
                        sum[2] += p[2] * n_dot_l;
                        weight_total += n_dot_l;
                    }
                }
                const inv_w = if (weight_total > 1e-5) 1.0 / weight_total else 1.0;
                dst[y * cur_w + x] = .{ sum[0] * inv_w, sum[1] * inv_w, sum[2] * inv_w, 1.0 };
            }
        }
        return dst;
    }
}

fn radicalInverseVdC(bits_in: u32) f32 {
    var bits = bits_in;
    bits = (bits << 16) | (bits >> 16);
    bits = ((bits & 0x55555555) << 1) | ((bits & 0xAAAAAAAA) >> 1);
    bits = ((bits & 0x33333333) << 2) | ((bits & 0xCCCCCCCC) >> 2);
    bits = ((bits & 0x0F0F0F0F) << 4) | ((bits & 0xF0F0F0F0) >> 4);
    bits = ((bits & 0x00FF00FF) << 8) | ((bits & 0xFF00FF00) >> 8);
    return @as(f32, @floatFromInt(bits)) * 2.3283064365386963e-10;
}

fn importanceSampleGGX(xi: [2]f32, roughness: f32) [3]f32 {
    const a = roughness * roughness;
    const phi = 2.0 * std.math.pi * xi[0];
    const cos_theta = @sqrt((1.0 - xi[1]) / (1.0 + (a * a - 1.0) * xi[1]));
    const sin_theta = @sqrt(@max(0.0, 1.0 - cos_theta * cos_theta));
    return .{ @cos(phi) * sin_theta, @sin(phi) * sin_theta, cos_theta };
}

/// Generates an RGBA8 `size x size` 2D GGX BRDF integration LUT (`R = scale`, `G = bias`).
/// LUT integration uses the same GGX VNDF and correlated Smith masking as the live PBR shaders.
/// Split-sum scale and bias (`F0 * scale + bias`) for one BRDF LUT texel, before 8-bit quantization.
pub fn brdfLutTexel(roughness: f32, n_dot_v: f32, sample_count: u32) [2]f32 {
    const V = [3]f32{ @sqrt(@max(0.0, 1.0 - n_dot_v * n_dot_v)), 0.0, n_dot_v };

    var a_sum: f32 = 0.0;
    var b_sum: f32 = 0.0;
    for (0..sample_count) |i| {
        const xi = [2]f32{
            (@as(f32, @floatFromInt(i)) + 0.5) / @as(f32, @floatFromInt(sample_count)),
            radicalInverseVdC(@intCast(i)),
        };
        const H = brdf_math.importanceSampleGgxVndf(V, roughness, xi);
        const v_dot_h = @max(dot3(V, H), 0.0);
        const L = [3]f32{
            2.0 * v_dot_h * H[0] - V[0],
            2.0 * v_dot_h * H[1] - V[1],
            2.0 * v_dot_h * H[2] - V[2],
        };
        const n_dot_l = @max(L[2], 0.0);
        if (n_dot_l > 0.0) {
            const alpha = roughness * roughness;
            const alpha2 = alpha * alpha;
            const g = brdf_math.smithGgxCorrelated(n_dot_v, n_dot_l, alpha2);
            // VNDF sampling: BRDF * cos / pdf = F * G2 / G1(V). The `G * VdotH / (NdotH * NdotV)` weight
            // belongs to plain NDF sampling and overestimates the split-sum terms with these samples.
            const g_vis = g / @max(brdf_math.smithGgxOne(n_dot_v, alpha2), 1e-8);
            const fc = std.math.pow(f32, 1.0 - v_dot_h, 5.0);
            a_sum += (1.0 - fc) * g_vis;
            b_sum += fc * g_vis;
        }
    }
    const scale = std.math.clamp(a_sum / @as(f32, @floatFromInt(sample_count)), 0.0, 1.0);
    const bias = std.math.clamp(b_sum / @as(f32, @floatFromInt(sample_count)), 0.0, 1.0);
    return .{ scale, bias };
}

pub fn generateBrdfLutRgba8(allocator: std.mem.Allocator, size: u32) ![]u8 {
    const out = try allocator.alloc(u8, @as(usize, size) * @as(usize, size) * 4);
    const sample_count: u32 = 64;

    for (0..size) |y| {
        const roughness = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(size));
        for (0..size) |x| {
            const n_dot_v = @max((@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(size)), 0.01);
            const texel = brdfLutTexel(roughness, n_dot_v, sample_count);
            const idx = (y * size + x) * 4;
            // Round to nearest: truncation biased every texel low by half a step on average.
            out[idx + 0] = @intFromFloat(@round(texel[0] * 255.0));
            out[idx + 1] = @intFromFloat(@round(texel[1] * 255.0));
            out[idx + 2] = 0;
            out[idx + 3] = 255;
        }
    }
    return out;
}

/// Decoded linear HDR equirectangular image.
pub const HdriImage = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    pixels: [][4]f32,

    pub fn deinit(self: *HdriImage) void {
        self.allocator.free(self.pixels);
    }
};

fn rgbeToLinear(r: u8, g: u8, b: u8, e: u8) [4]f32 {
    if (e == 0) return .{ 0, 0, 0, 1 };
    const f = std.math.ldexp(@as(f32, 1.0), @as(i32, e) - 128 - 8);
    return .{
        @as(f32, @floatFromInt(r)) * f,
        @as(f32, @floatFromInt(g)) * f,
        @as(f32, @floatFromInt(b)) * f,
        1.0,
    };
}

/// Decodes a Radiance `.hdr` (RGBE / RLE) image from memory into linear `[4]f32` pixels.
pub fn loadRadianceHdrFromMemory(allocator: std.mem.Allocator, data: []const u8) !HdriImage {
    var pos: usize = 0;
    // Skip header lines until blank line.
    while (pos < data.len) {
        const nl = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse return error.InvalidHdriHeader;
        const line = std.mem.trimEnd(u8, data[pos..nl], "\r");
        pos = nl + 1;
        if (line.len == 0) break;
    }
    const res_nl = std.mem.indexOfScalarPos(u8, data, pos, '\n') orelse return error.InvalidHdriHeader;
    const res_line = std.mem.trim(u8, data[pos..res_nl], " \r\t");
    pos = res_nl + 1;

    var it = std.mem.tokenizeScalar(u8, res_line, ' ');
    _ = it.next() orelse return error.InvalidHdriHeader; // -Y
    const h_str = it.next() orelse return error.InvalidHdriHeader;
    _ = it.next() orelse return error.InvalidHdriHeader; // +X
    const w_str = it.next() orelse return error.InvalidHdriHeader;
    const height = try std.fmt.parseInt(u32, h_str, 10);
    const width = try std.fmt.parseInt(u32, w_str, 10);

    const pixels = try allocator.alloc([4]f32, @as(usize, width) * @as(usize, height));
    errdefer allocator.free(pixels);
    const scanline = try allocator.alloc(u8, @as(usize, width) * 4);
    defer allocator.free(scanline);

    for (0..height) |y| {
        if (pos + 4 > data.len) return error.UnexpectedEof;
        if (data[pos] == 2 and data[pos + 1] == 2 and width >= 8 and width <= 0x7fff) {
            pos += 4;
            for (0..4) |ch| {
                var x: usize = 0;
                while (x < width) {
                    if (pos >= data.len) return error.UnexpectedEof;
                    const cnt = data[pos];
                    pos += 1;
                    if (cnt > 128) {
                        const run: usize = cnt - 128;
                        if (pos >= data.len or x + run > width) return error.UnexpectedEof;
                        const val = data[pos];
                        pos += 1;
                        for (0..run) |k| scanline[(x + k) * 4 + ch] = val;
                        x += run;
                    } else {
                        const run: usize = cnt;
                        if (run == 0 or pos + run > data.len or x + run > width) return error.UnexpectedEof;
                        for (0..run) |k| scanline[(x + k) * 4 + ch] = data[pos + k];
                        pos += run;
                        x += run;
                    }
                }
            }
        } else {
            const bytes = @as(usize, width) * 4;
            if (pos + bytes > data.len) return error.UnexpectedEof;
            @memcpy(scanline, data[pos..][0..bytes]);
            pos += bytes;
        }

        for (0..width) |x| {
            const s = x * 4;
            pixels[y * width + x] = rgbeToLinear(scanline[s], scanline[s + 1], scanline[s + 2], scanline[s + 3]);
        }
    }

    return .{ .allocator = allocator, .width = width, .height = height, .pixels = pixels };
}

/// Resizes an equirectangular HDR image.
/// Uses solid-angle-weighted (`sin(theta)`) area integration when downscaling along either axis,
/// and clamped-vertical / wrapped-horizontal bilinear filtering when upscaling or copying at equal size.
pub fn downsampleEquirectRgba32f(
    allocator: std.mem.Allocator,
    src: []const [4]f32,
    src_w: u32,
    src_h: u32,
    dst_w: u32,
    dst_h: u32,
) ![][4]f32 {
    if (dst_w == 0 or dst_h == 0) {
        return try allocator.alloc([4]f32, 0);
    }
    const dst = try allocator.alloc([4]f32, @as(usize, dst_w) * @as(usize, dst_h));
    if (src_w == 0 or src_h == 0 or src.len < @as(usize, src_w) * @as(usize, src_h)) {
        @memset(dst, .{ 0.0, 0.0, 0.0, 1.0 });
        return dst;
    }

    if (src_w > dst_w or src_h > dst_h) {
        const src_w_f: f64 = @floatFromInt(src_w);
        const src_h_f: f64 = @floatFromInt(src_h);
        const dst_w_f: f64 = @floatFromInt(dst_w);
        const dst_h_f: f64 = @floatFromInt(dst_h);

        for (0..dst_h) |y| {
            const fy0 = (@as(f64, @floatFromInt(y)) * src_h_f) / dst_h_f;
            const fy1 = (@as(f64, @floatFromInt(y + 1)) * src_h_f) / dst_h_f;
            const sy_lo: usize = @min(@as(usize, @intFromFloat(@floor(fy0))), @as(usize, src_h - 1));
            const sy_hi: usize = @max(sy_lo + 1, @min(@as(usize, @intFromFloat(@ceil(fy1))), @as(usize, src_h)));

            for (0..dst_w) |x| {
                const fx0 = (@as(f64, @floatFromInt(x)) * src_w_f) / dst_w_f;
                const fx1 = (@as(f64, @floatFromInt(x + 1)) * src_w_f) / dst_w_f;
                const sx_lo: usize = @min(@as(usize, @intFromFloat(@floor(fx0))), @as(usize, src_w - 1));
                const sx_hi: usize = @max(sx_lo + 1, @min(@as(usize, @intFromFloat(@ceil(fx1))), @as(usize, src_w)));

                var acc = [3]f64{ 0.0, 0.0, 0.0 };
                var weight_sum: f64 = 0.0;
                for (sy_lo..sy_hi) |sy| {
                    const oy = @min(fy1, @as(f64, @floatFromInt(sy + 1))) - @max(fy0, @as(f64, @floatFromInt(sy)));
                    if (oy <= 0.0) continue;
                    const sin_theta = @sin(std.math.pi * (@as(f64, @floatFromInt(sy)) + 0.5) / src_h_f);
                    const row_w = oy * sin_theta;
                    const row_base = sy * src_w;
                    for (sx_lo..sx_hi) |sx| {
                        const ox = @min(fx1, @as(f64, @floatFromInt(sx + 1))) - @max(fx0, @as(f64, @floatFromInt(sx)));
                        if (ox <= 0.0) continue;
                        const w = ox * row_w;
                        const p = src[row_base + sx];
                        acc[0] += @as(f64, p[0]) * w;
                        acc[1] += @as(f64, p[1]) * w;
                        acc[2] += @as(f64, p[2]) * w;
                        weight_sum += w;
                    }
                }
                dst[y * dst_w + x] = if (weight_sum > 0.0)
                    .{
                        @floatCast(acc[0] / weight_sum),
                        @floatCast(acc[1] / weight_sum),
                        @floatCast(acc[2] / weight_sum),
                        1.0,
                    }
                else
                    .{ 0.0, 0.0, 0.0, 1.0 };
            }
        }
        return dst;
    }

    const max_y_f: f32 = @floatFromInt(src_h - 1);
    for (0..dst_h) |y| {
        const fy_raw = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(dst_h)) * @as(f32, @floatFromInt(src_h)) - 0.5;
        const fy = std.math.clamp(fy_raw, 0.0, max_y_f);
        const y0: usize = @min(@as(usize, @intFromFloat(@floor(fy))), @as(usize, src_h - 1));
        const y1: usize = @min(y0 + 1, src_h - 1);
        const wy = std.math.clamp(fy - @floor(fy), 0.0, 1.0);
        for (0..dst_w) |x| {
            const fx = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(dst_w)) * @as(f32, @floatFromInt(src_w)) - 0.5;
            const x0: usize = @intCast(@mod(@as(isize, @intFromFloat(@floor(fx))), @as(isize, @intCast(src_w))));
            const x1: usize = (x0 + 1) % src_w;
            const wx = fx - @floor(fx);
            const p00 = src[y0 * src_w + x0];
            const p10 = src[y0 * src_w + x1];
            const p01 = src[y1 * src_w + x0];
            const p11 = src[y1 * src_w + x1];
            var out: [4]f32 = .{ 0, 0, 0, 1 };
            for (0..3) |c_i| {
                const top = p00[c_i] * (1.0 - wx) + p10[c_i] * wx;
                const bot = p01[c_i] * (1.0 - wx) + p11[c_i] * wx;
                out[c_i] = top * (1.0 - wy) + bot * wy;
            }
            dst[y * dst_w + x] = out;
        }
    }
    return dst;
}

/// Computes the solid-angle-weighted spherical mean Rec.709 luminance of an equirectangular HDR image.
pub fn sphericalMeanLuminance(pixels: []const [4]f32, width: u32, height: u32) f64 {
    const w: usize = width;
    const h: usize = height;
    if (w == 0 or h == 0 or pixels.len < w * h) return 0.0;

    const h_f: f64 = @floatFromInt(h);
    const w_f: f64 = @floatFromInt(w);
    var weighted_sum: f64 = 0.0;
    var weight_sum: f64 = 0.0;

    for (0..h) |y| {
        const sin_theta = @sin((@as(f64, @floatFromInt(y)) + 0.5) / h_f * std.math.pi);
        const row_base = y * w;
        var row_lum: f64 = 0.0;
        for (0..w) |x| {
            const px = pixels[row_base + x];
            row_lum += 0.2126 * @as(f64, px[0]) + 0.7152 * @as(f64, px[1]) + 0.0722 * @as(f64, px[2]);
        }
        weighted_sum += row_lum * sin_theta;
        weight_sum += sin_theta * w_f;
    }
    if (weight_sum <= 0.0) return 0.0;
    return weighted_sum / weight_sum;
}

/// Peak direction and luminance extracted from an equirectangular environment map.
pub const EquirectPeak = struct {
    /// Unit direction pointing toward the brightest sky texel (`skyDirectionFromUv`).
    direction: [3]f32,
    /// Unit ray direction pointing from the brightest sky texel toward the scene (`-direction`).
    ray_direction: [3]f32,
    /// Horizontal texel coordinate of the brightest texel.
    pixel_x: u32,
    /// Vertical texel coordinate of the brightest texel.
    pixel_y: u32,
    /// Linear Rec.709 luminance of the brightest texel.
    luminance: f32,
};

/// Finds the brightest texel in an equirectangular map and returns its world and ray directions.
pub fn findBrightestDirection(pixels: []const [4]f32, width: u32, height: u32) EquirectPeak {
    const w: usize = width;
    const h: usize = height;
    if (w == 0 or h == 0 or pixels.len < w * h) {
        return .{
            .direction = .{ 0.0, 1.0, 0.0 },
            .ray_direction = .{ 0.0, -1.0, 0.0 },
            .pixel_x = 0,
            .pixel_y = 0,
            .luminance = 0.0,
        };
    }

    var best_x: u32 = 0;
    var best_y: u32 = 0;
    var best_lum: f32 = 0.0;
    var found = false;

    for (0..h) |y| {
        const row_base = y * w;
        for (0..w) |x| {
            const px = pixels[row_base + x];
            const lum = 0.2126 * px[0] + 0.7152 * px[1] + 0.0722 * px[2];
            if (!std.math.isFinite(lum)) continue;
            if (!found or lum > best_lum) {
                found = true;
                best_lum = lum;
                best_x = @intCast(x);
                best_y = @intCast(y);
            }
        }
    }

    if (!found) {
        return .{
            .direction = .{ 0.0, 1.0, 0.0 },
            .ray_direction = .{ 0.0, -1.0, 0.0 },
            .pixel_x = 0,
            .pixel_y = 0,
            .luminance = 0.0,
        };
    }

    const u = (@as(f32, @floatFromInt(best_x)) + 0.5) / @as(f32, @floatFromInt(width));
    const v = (@as(f32, @floatFromInt(best_y)) + 0.5) / @as(f32, @floatFromInt(height));
    const dir = skyDirectionFromUv(u, v);
    return .{
        .direction = dir,
        .ray_direction = .{ -dir[0], -dir[1], -dir[2] },
        .pixel_x = best_x,
        .pixel_y = best_y,
        .luminance = best_lum,
    };
}

/// Copies `pixels` and smoothly clamps/replaces texels inside `angular_radius_rad` around `sun_dir`
/// toward the surrounding ring average (`[1.15 * r, 2.0 * r]`) to prevent double-counting the sun in SH.
pub fn suppressSunDiskCopy(
    allocator: std.mem.Allocator,
    pixels: []const [4]f32,
    width: u32,
    height: u32,
    sun_dir: [3]f32,
    angular_radius_rad: f32,
) ![][4]f32 {
    const out = try allocator.dupe([4]f32, pixels);
    const w: usize = width;
    const h: usize = height;
    if (w == 0 or h == 0 or pixels.len < w * h) return out;

    const len_sq = @as(f64, sun_dir[0]) * sun_dir[0] + @as(f64, sun_dir[1]) * sun_dir[1] + @as(f64, sun_dir[2]) * sun_dir[2];
    if (!std.math.isFinite(len_sq) or len_sq <= 1e-12 or !std.math.isFinite(angular_radius_rad) or angular_radius_rad <= 0.0) {
        return out;
    }

    const inv_len = 1.0 / @sqrt(len_sq);
    const sun = [3]f64{
        @as(f64, sun_dir[0]) * inv_len,
        @as(f64, sun_dir[1]) * inv_len,
        @as(f64, sun_dir[2]) * inv_len,
    };

    const r = std.math.clamp(@as(f64, angular_radius_rad), 0.0, std.math.pi);
    if (r * 1.15 >= std.math.pi) return out;

    const cos_disk = @cos(r);
    const cos_core = @cos(r * 0.7);
    const cos_ring_in = @cos(@min(r * 1.15, std.math.pi));
    const cos_ring_out = @cos(@min(r * 2.0, std.math.pi));

    const w_f32: f32 = @floatFromInt(w);
    const h_f32: f32 = @floatFromInt(h);
    const h_f64: f64 = @floatFromInt(h);

    var ring_acc = [3]f64{ 0.0, 0.0, 0.0 };
    var ring_weight: f64 = 0.0;
    for (0..h) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / h_f32;
        const sin_theta = @sin((@as(f64, @floatFromInt(y)) + 0.5) / h_f64 * std.math.pi);
        const row_base = y * w;
        for (0..w) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / w_f32;
            const dir = skyDirectionFromUv(u, v);
            const cos_t = std.math.clamp(
                @as(f64, dir[0]) * sun[0] + @as(f64, dir[1]) * sun[1] + @as(f64, dir[2]) * sun[2],
                -1.0,
                1.0,
            );
            if (cos_t <= cos_ring_in and cos_t >= cos_ring_out) {
                const px = pixels[row_base + x];
                if (!std.math.isFinite(px[0]) or !std.math.isFinite(px[1]) or !std.math.isFinite(px[2])) continue;
                ring_acc[0] += @as(f64, px[0]) * sin_theta;
                ring_acc[1] += @as(f64, px[1]) * sin_theta;
                ring_acc[2] += @as(f64, px[2]) * sin_theta;
                ring_weight += sin_theta;
            }
        }
    }
    if (ring_weight <= 0.0) return out;

    const ring_avg = [3]f32{
        @floatCast(ring_acc[0] / ring_weight),
        @floatCast(ring_acc[1] / ring_weight),
        @floatCast(ring_acc[2] / ring_weight),
    };

    const denom = @max(cos_core - cos_disk, 1e-12);
    for (0..h) |y| {
        const v = (@as(f32, @floatFromInt(y)) + 0.5) / h_f32;
        const row_base = y * w;
        for (0..w) |x| {
            const u = (@as(f32, @floatFromInt(x)) + 0.5) / w_f32;
            const dir = skyDirectionFromUv(u, v);
            const cos_t = std.math.clamp(
                @as(f64, dir[0]) * sun[0] + @as(f64, dir[1]) * sun[1] + @as(f64, dir[2]) * sun[2],
                -1.0,
                1.0,
            );
            if (cos_t >= cos_disk) {
                const t = std.math.clamp((cos_t - cos_disk) / denom, 0.0, 1.0);
                const blend: f32 = @floatCast(t * t * (3.0 - 2.0 * t));
                const idx = row_base + x;
                const px = out[idx];
                for (0..3) |c_i| {
                    const c_val = if (std.math.isFinite(px[c_i])) @min(px[c_i], ring_avg[c_i]) else ring_avg[c_i];
                    const src_val = if (std.math.isFinite(px[c_i])) px[c_i] else ring_avg[c_i];
                    out[idx][c_i] = src_val * (1.0 - blend) + c_val * blend;
                }
            }
        }
    }

    return out;
}

test "physical sky scattering phase depends on the view direction" {
    const forward = scatteringPhases(.{ 0, 0, -1 }, .{ 0, 0, -1 });
    const backward = scatteringPhases(.{ 0, 0, 1 }, .{ 0, 0, -1 });
    try std.testing.expectApproxEqAbs(forward.rayleigh, backward.rayleigh, 1e-6);
    try std.testing.expect(forward.mie > backward.mie * 100.0);
}

test "compact ambient sky samples come from the diffuse IBL SH" {
    var sh = SkyDiffuseSH{};
    sh.coeffs[0] = .{ 0.8, 0.4, 0.2 };
    sh.coeffs[1] = .{ 0.3, 0.1, 0.0 };
    const samples = sampleSkyAmbient(&sh);
    try std.testing.expectEqual(evaluateSkyDiffuse(&sh, .{ 0, 1, 0 }), samples.zenith);
    try std.testing.expectEqual(evaluateSkyDiffuse(&sh, .{ 1, 0, 0 }), samples.horizon);
    try std.testing.expectEqual(evaluateSkyDiffuse(&sh, .{ 0, -1, 0 }), samples.ground);
    try std.testing.expect(samples.zenith[0] > samples.ground[0]);
}

test "downsampleEquirectRgba32f integrates all overlapping source texels with solid angle weight" {
    const alloc = std.testing.allocator;
    // 8x4 source with a single bright sub-cell impulse at (3, 1) that bilinear sampling would skip.
    var src: [8 * 4][4]f32 = @splat(.{ 0.0, 0.0, 0.0, 1.0 });
    src[1 * 8 + 3] = .{ 10.0, 20.0, 30.0, 1.0 };

    const ds = try downsampleEquirectRgba32f(alloc, &src, 8, 4, 2, 1);
    defer alloc.free(ds);
    try std.testing.expectEqual(@as(usize, 2), ds.len);
    // Impulse at sx=3 falls in left half [0..4), so dst[0] captures energy while dst[1] stays zero.
    try std.testing.expect(ds[0][0] > 0.0 and ds[0][1] > ds[0][0] and ds[0][2] > ds[0][1]);
    try std.testing.expectEqual(@as(f32, 0.0), ds[1][0]);
    try std.testing.expectEqual(@as(f32, 1.0), ds[0][3]);

    // Equatorial rows get larger sin(theta) solid-angle weight than polar rows.
    var banded: [2 * 4][4]f32 = @splat(.{ 0.0, 0.0, 0.0, 1.0 });
    banded[0 * 2 + 0] = .{ 1.0, 1.0, 1.0, 1.0 }; // polar row (sy = 0)
    banded[0 * 2 + 1] = .{ 1.0, 1.0, 1.0, 1.0 };
    banded[1 * 2 + 0] = .{ 3.0, 3.0, 3.0, 1.0 }; // near-equator row (sy = 1)
    banded[1 * 2 + 1] = .{ 3.0, 3.0, 3.0, 1.0 };
    const ds_band = try downsampleEquirectRgba32f(alloc, &banded, 2, 4, 1, 2);
    defer alloc.free(ds_band);
    const w0 = @sin(std.math.pi * 0.5 / 4.0);
    const w1 = @sin(std.math.pi * 1.5 / 4.0);
    const expected_top: f32 = @floatCast((1.0 * w0 + 3.0 * w1) / (w0 + w1));
    try std.testing.expectApproxEqAbs(expected_top, ds_band[0][0], 1e-5);

    // Mixed axis (downscale width, upscale height) works without OOB.
    const mixed = try downsampleEquirectRgba32f(alloc, &banded, 2, 4, 1, 6);
    defer alloc.free(mixed);
    try std.testing.expectEqual(@as(usize, 6), mixed.len);

    // Zero-dimension edge cases never underflow or fail.
    const empty_dst = try downsampleEquirectRgba32f(alloc, &src, 8, 4, 0, 2);
    defer alloc.free(empty_dst);
    try std.testing.expectEqual(@as(usize, 0), empty_dst.len);

    const zero_src = try downsampleEquirectRgba32f(alloc, &.{}, 0, 0, 2, 2);
    defer alloc.free(zero_src);
    try std.testing.expectEqual(@as(usize, 4), zero_src.len);
    try std.testing.expectEqual([4]f32{ 0.0, 0.0, 0.0, 1.0 }, zero_src[0]);
}

test "downsampleEquirectRgba32f upscale clamps top border cleanly without row-1 bleed" {
    const alloc = std.testing.allocator;
    const src = [_][4]f32{
        .{ 1.0, 0.0, 0.0, 1.0 }, .{ 1.0, 0.0, 0.0, 1.0 },
        .{ 0.0, 1.0, 0.0, 1.0 }, .{ 0.0, 1.0, 0.0, 1.0 },
    };
    const up = try downsampleEquirectRgba32f(alloc, &src, 2, 2, 4, 4);
    defer alloc.free(up);
    // Top row has fy_raw = -0.25 -> clamped to 0.0 -> pure row 0 (no row-1 green bleed).
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), up[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), up[0][1], 1e-6);
    // Bottom row clamped cleanly to row 1.
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), up[3 * 4][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), up[3 * 4][1], 1e-6);
}

test "rotateEquirectColumns preserves exact integer shifts and linearly interpolates fractional shifts" {
    const alloc = std.testing.allocator;
    var exact = [_][4]f32{
        .{ 0, 0, 0, 1 }, .{ 1, 0, 0, 1 }, .{ 2, 0, 0, 1 }, .{ 3, 0, 0, 1 },
    };
    try rotateEquirectColumns(alloc, &exact, 4, 1, 0.25);
    try std.testing.expectEqual(@as(f32, 1), exact[0][0]);
    try std.testing.expectEqual(@as(f32, 2), exact[1][0]);
    try std.testing.expectEqual(@as(f32, 3), exact[2][0]);
    try std.testing.expectEqual(@as(f32, 0), exact[3][0]);

    var frac = [_][4]f32{
        .{ 0, 0, 0, 1 }, .{ 2, 0, 0, 1 }, .{ 4, 0, 0, 1 }, .{ 6, 0, 0, 1 },
    };
    try rotateEquirectColumns(alloc, &frac, 4, 1, 0.125); // 0.5 columns shift
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), frac[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), frac[1][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 5.0), frac[2][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), frac[3][0], 1e-6); // wraps 6 and 0
}

test "sphericalMeanLuminance, findBrightestDirection, and suppressSunDiskCopy handle HDR peaks and edge cases" {
    const alloc = std.testing.allocator;
    const w: u32 = 32;
    const h: u32 = 16;
    var pixels = try alloc.alloc([4]f32, w * h);
    defer alloc.free(pixels);

    for (pixels) |*p| p.* = .{ 1.0, 1.0, 1.0, 1.0 };
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), sphericalMeanLuminance(pixels, w, h), 1e-6);

    const sun_px_x: u32 = 16;
    const sun_px_y: u32 = 4;
    pixels[sun_px_y * w + sun_px_x] = .{ 100.0, 100.0, 100.0, 1.0 };

    const peak = findBrightestDirection(pixels, w, h);
    try std.testing.expectEqual(sun_px_x, peak.pixel_x);
    try std.testing.expectEqual(sun_px_y, peak.pixel_y);
    try std.testing.expectApproxEqAbs(@as(f32, 100.0), peak.luminance, 1e-4);
    try std.testing.expectApproxEqAbs(-peak.direction[0], peak.ray_direction[0], 1e-6);
    try std.testing.expectApproxEqAbs(-peak.direction[1], peak.ray_direction[1], 1e-6);
    try std.testing.expectApproxEqAbs(-peak.direction[2], peak.ray_direction[2], 1e-6);

    const suppressed = try suppressSunDiskCopy(alloc, pixels, w, h, peak.direction, 0.25);
    defer alloc.free(suppressed);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), suppressed[sun_px_y * w + sun_px_x][0], 1e-4);
    try std.testing.expect(sphericalMeanLuminance(suppressed, w, h) < sphericalMeanLuminance(pixels, w, h));

    // Zero sun_dir leaves copy unchanged.
    const untouched_zero = try suppressSunDiskCopy(alloc, pixels, w, h, .{ 0.0, 0.0, 0.0 }, 0.25);
    defer alloc.free(untouched_zero);
    try std.testing.expectEqual(@as(f32, 100.0), untouched_zero[sun_px_y * w + sun_px_x][0]);

    // Tiny radius where ring has 0 texels leaves copy unchanged.
    const untouched_tiny = try suppressSunDiskCopy(alloc, pixels, w, h, peak.direction, 1e-4);
    defer alloc.free(untouched_tiny);
    try std.testing.expectEqual(@as(f32, 100.0), untouched_tiny[sun_px_y * w + sun_px_x][0]);
}

test "buildPrefilteredEnvMips returns an empty chain for zero levels" {
    const pixels: [8][4]f32 = @splat(.{ 1, 1, 1, 1 });
    const mips = try buildPrefilteredEnvMips(std.testing.allocator, &pixels, 4, 2, 0);
    defer std.testing.allocator.free(mips);
    try std.testing.expectEqual(@as(usize, 0), mips.len);
}

test "generateBrdfLutRgba8 matches the GGX white-furnace directional albedo" {
    const size: u32 = 32;
    const lut = try generateBrdfLutRgba8(std.testing.allocator, size);
    defer std.testing.allocator.free(lut);
    // With F0 = 1 the split-sum terms add up to the directional albedo of the specular lobe, which is at most 1.
    for ([_]u32{ 4, 12, 20, 28, 31 }) |y| {
        for ([_]u32{ 2, 8, 16, 30 }) |x| {
            const roughness = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(size));
            const n_dot_v = (@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(size));
            const idx = (y * size + x) * 4;
            const albedo = (@as(f32, @floatFromInt(lut[idx])) + @as(f32, @floatFromInt(lut[idx + 1]))) / 255.0;
            const reference = brdf_math.whiteFurnaceReflectance(roughness, n_dot_v, 4096);
            try std.testing.expectApproxEqAbs(reference, albedo, 0.03);
        }
    }
}

test "generateBrdfLutRgba8 rounds split-sum terms to the nearest 8-bit step" {
    const size: u32 = 16;
    const lut = try generateBrdfLutRgba8(std.testing.allocator, size);
    defer std.testing.allocator.free(lut);
    for (0..size) |y| {
        const roughness = (@as(f32, @floatFromInt(y)) + 0.5) / @as(f32, @floatFromInt(size));
        for (0..size) |x| {
            const n_dot_v = @max((@as(f32, @floatFromInt(x)) + 0.5) / @as(f32, @floatFromInt(size)), 0.01);
            const texel = brdfLutTexel(roughness, n_dot_v, 64);
            const idx = (y * size + x) * 4;
            for (0..2) |c| {
                const exact = texel[c] * 255.0;
                const stored: f32 = @floatFromInt(lut[idx + c]);
                try std.testing.expect(@abs(stored - exact) <= 0.5 + 1e-3);
            }
        }
    }
}
