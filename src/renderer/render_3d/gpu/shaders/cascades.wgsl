// Pair adjacent coefficients of a separable [1 3 4 3 1] filter.
// Bilinear comparison folds six phase-shifted texels into three lookups per axis.
fn cascadeGaussian(uv: vec2<f32>, texel: vec2<f32>, lo: vec2<f32>, hi: vec2<f32>, depth: f32, gradient: vec2<f32>) -> f32 {
    let pixel = uv / texel - 0.5;
    let phase = fract(pixel);
    let base = floor(pixel) + 0.5;
    let weights = array<vec2<f32>, 3>(4.0 - 3.0 * phase, vec2<f32>(7.0), 1.0 + 3.0 * phase);
    let offsets = array<vec2<f32>, 3>(
        -2.0 + (3.0 - 2.0 * phase) / weights[0],
        (3.0 + phase) / weights[1],
        2.0 + phase / weights[2]);
    var sum = 0.0;
    for (var y = 0; y < 3; y++) {
        for (var x = 0; x < 3; x++) {
            let tap = clamp((base + vec2<f32>(offsets[x].x, offsets[y].y)) * texel, lo, hi);
            let ref_depth = depth + dot(gradient, tap - uv);
            sum += weights[x].x * weights[y].y * textureSampleCompareLevel(
                zengy_u_shadow_tex_image, zengy_u_shadow_tex_sampler, tap, ref_depth);
        }
    }
    return sum / 144.0;
}

// Negative visibility requests fallback to the next cascade.
fn sampleCascadePCF(index: i32, normal: vec3<f32>, light: vec3<f32>, distance: f32) -> f32 {
    let clip = v_light_pos_4[index];
    let p = clip.xyz / max(clip.w, 0.0001);
    let local = p.xy * vec2<f32>(0.5, -0.5) + 0.5;
    if (any(local < vec2<f32>(0.0)) || any(local > vec2<f32>(1.0)) || p.z < 0.0 || p.z > 1.0) {
        return -1.0;
    }
    let texel = 1.0 / vec2<f32>(textureDimensions(zengy_u_shadow_tex_image));
    let origin = vec2<f32>(f32(index & 1), f32(index >> 1u)) * 0.5;
    let uv = origin + local * 0.5;
    let lo = origin + texel * 0.5;
    let hi = origin + 0.5 - texel * 0.5;
    let gradient = csm_depth_gradient[index];
    let span = max(global_4.cascade_depth_ranges[index], 1.0);
    let slope = 1.0 - max(dot(normal, light), 0.0);
    let bias = max(global_4.cascade_info.z, global_4.mat_flags.z * 8.0);
    let depth = p.z - bias * (1.0 + 3.5 * slope) * (1.0 + f32(index) * 0.65) / span;
    let mode = global_4.probe_volumetric.y;
    if (mode < 0.5) {
        return cascadeGaussian(uv, texel, lo, hi, depth, gradient);
    }

    // A fixed pattern moves continuously across the hardware PCF footprint.
    // Re-seeding at texel boundaries creates square patches on smooth surfaces.
    let rotation = 0.0;
    var radius = (2.2 - f32(index) * 0.2) * (1.0 + clamp(distance / 30.0, 0.0, 1.5));
    if (mode > 1.5) {
        var sum = 0.0;
        var blockers = 0.0;
        for (var i = 0; i < 12; i++) {
            let tap = clamp(uv + vogelDisk(i, 12, rotation) * 6.0 * texel, lo, hi);
            let z = textureSampleLevel(zengy_u_shadow_raw_image, zengy_u_shadow_raw_sampler, tap, 0.0).x;
            let plane = dot(gradient, tap - uv);
            if (z < depth + plane) {
                sum += p.z + plane - z;
                blockers += 1.0;
            }
        }
        if (blockers == 0.0) { return 1.0; }
        let gap = span * sum / blockers;
        radius = clamp(gap * global_4.cascade_info.y / max(global_4.cascade_texel_world[index], 1e-6), 1.0, 14.0);
    }
    let count = 16;
    var lit = 0.0;
    for (var i = 0; i < count; i++) {
        let tap = clamp(uv + vogelDisk(i, count, rotation) * radius * texel, lo, hi);
        lit += textureSampleCompareLevel(zengy_u_shadow_tex_image, zengy_u_shadow_tex_sampler,
            tap, depth + dot(gradient, tap - uv));
    }
    return lit / f32(count);
}

fn sampleShadowCSM(normal: vec3<f32>, light: vec3<f32>, distance: f32) -> f32 {
    let count = clamp(i32(global_4.cascade_info.x + 0.5), 0, 4);
    if (global_4.mat_flags.w < 0.5 || count == 0) { return 1.0; }
    let splits = global_4.cascade_splits;
    let limit = max(splits[count - 1], 1.0);
    if (distance >= limit) { return 1.0; }
    var lit = 1.0;
    var start = 0.0;
    for (var i = 0; i < count; i++) {
        let end = splits[i];
        if (distance <= end) {
            let value = sampleCascadePCF(i, normal, light, distance);
            if (value >= 0.0) {
                lit = value;
                let band = max(0.5, (end - start) * clamp(global_4.camera_fwd_overlap.w, 0.02, 0.4));
                if (i + 1 < count && distance > end - band) {
                    let next = sampleCascadePCF(i + 1, normal, light, distance);
                    if (next >= 0.0) { lit = mix(lit, next, smoothstep(end - band, end, distance)); }
                }
                break;
            }
        }
        start = end;
    }
    return mix(lit, 1.0, smoothstep(limit * 0.85, limit, distance));
}
