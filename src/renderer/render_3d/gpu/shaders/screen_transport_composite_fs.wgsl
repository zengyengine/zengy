struct CompositeParams {
    trace_size: vec2<u32>,
    source_size: vec2<u32>,
}

struct FragmentOutput {
    @location(0) color: vec4<f32>,
}

@group(0) @binding(0) var hdr_image: texture_2d<f32>;
@group(0) @binding(1) var delta_image: texture_2d<f32>;
@group(0) @binding(2) var guide_image: texture_2d<f32>;
@group(0) @binding(3) var depth_image: texture_depth_2d;
@group(0) @binding(4) var surface_image: texture_2d<f32>;
@group(1) @binding(0) var<uniform> params: CompositeParams;

fn decodeNormal(e: vec2<f32>) -> vec3<f32> {
    var n = vec3(e, 1.0 - abs(e.x) - abs(e.y));
    if (n.z < 0.0) {
        let folded = (1.0 - abs(n.yx)) * select(vec2(-1.0), vec2(1.0), n.xy >= vec2(0.0));
        n = vec3(folded, n.z);
    }
    return normalize(n);
}

fn unpackRgb(value: f32) -> vec3<f32> {
    let packed = u32(clamp(value, 0.0, 16777215.0));
    return vec3<f32>(f32(packed & 255u), f32((packed >> 8u) & 255u), f32((packed >> 16u) & 255u)) / 255.0;
}

// Diffuse GI is traced with few rays, so it is noisy until temporal history converges (and again after a camera cut).
// Rough pixels carry no sharp reflection in the delta, so they are reconstructed from an edge-aware 5x5 neighborhood.
// The blend fades out on smooth surfaces to keep screen-space reflections sharp.
// A single ray that hits a small bright source would turn into a bright 5x5 square, so the strongest tap is limited to a
// multiple of the average of the others. The limit is relative and does not depend on exposure.
const OUTLIER_LIMIT: f32 = 4.0;

fn deltaMagnitude(delta: vec3<f32>) -> f32 {
    return max(max(abs(delta.x), abs(delta.y)), abs(delta.z));
}

fn denoiseRough(px: vec2<i32>, raw: vec3<f32>, surface: vec4<f32>, depth: f32) -> vec3<f32> {
    let roughness = unpackRgb(surface.z).x;
    let amount = smoothstep(0.15, 0.65, roughness);
    if (amount <= 0.0) {
        return raw;
    }
    let normal = decodeNormal(surface.xy);
    let limit = vec2<i32>(params.trace_size) - vec2<i32>(1);
    var delta = vec3(0.0);
    var weight_sum = 0.0;
    var magnitude_sum = 0.0;
    var peak = vec3(0.0);
    var peak_magnitude = -1.0;
    var peak_weight = 0.0;
    for (var y = -2; y <= 2; y += 1) {
        for (var x = -2; x <= 2; x += 1) {
            let tap = clamp(px + vec2<i32>(x, y), vec2<i32>(0), limit);
            let guide = textureLoad(guide_image, tap, 0);
            if (guide.w < 0.0) {
                continue;
            }
            let depth_weight = exp(-abs(guide.z - depth) * 256.0);
            let normal_weight = pow(max(dot(normal, decodeNormal(guide.xy)), 0.0), 16.0);
            let material_weight = exp(-abs(guide.w - roughness) * 12.0);
            let spatial = exp(-0.125 * f32(x * x + y * y));
            let weight = depth_weight * normal_weight * material_weight * spatial;
            let tap_delta = textureLoad(delta_image, tap, 0).xyz;
            let magnitude = deltaMagnitude(tap_delta);
            delta += tap_delta * weight;
            weight_sum += weight;
            magnitude_sum += magnitude * weight;
            // Taps across an edge have almost no weight and must not hide the outlier on this surface.
            if (weight > 0.0001 && magnitude > peak_magnitude) {
                peak = tap_delta;
                peak_magnitude = magnitude;
                peak_weight = weight;
            }
        }
    }
    if (weight_sum <= 0.0001) {
        return raw;
    }
    let rest_weight = weight_sum - peak_weight;
    if (peak_magnitude > 0.0 && rest_weight > 0.0001) {
        let rest_average = max(magnitude_sum - peak_magnitude * peak_weight, 0.0) / rest_weight;
        let scale = min(1.0, rest_average * OUTLIER_LIMIT / peak_magnitude);
        delta -= peak * (peak_weight * (1.0 - scale));
    }
    return mix(raw, delta / weight_sum, amount);
}

@fragment
fn main(@location(0) v_ndc: vec2<f32>, @builtin(position) position: vec4<f32>) -> FragmentOutput {
    let source_px = clamp(vec2<i32>(position.xy), vec2<i32>(0), vec2<i32>(params.source_size) - vec2<i32>(1));
    let hdr = textureLoad(hdr_image, source_px, 0);
    let surface = textureLoad(surface_image, source_px, 0);
    let depth = textureLoad(depth_image, source_px, 0);
    if (surface.z < 0.0 || depth >= 0.99999) {
        return FragmentOutput(hdr);
    }

    if (all(params.trace_size == params.source_size)) {
        let raw = textureLoad(delta_image, source_px, 0).xyz;
        let delta = denoiseRough(source_px, raw, surface, depth);
        return FragmentOutput(vec4(max(hdr.xyz + delta, vec3(0.0)), hdr.w));
    }

    let uv = position.xy / vec2<f32>(params.source_size);
    let low_position = uv * vec2<f32>(params.trace_size) - vec2(0.5);
    let base = vec2<i32>(round(low_position));
    let normal = decodeNormal(surface.xy);
    let center_material = unpackRgb(surface.z);
    var delta = vec3(0.0);
    var weight_sum = 0.0;
    for (var y = -1; y <= 1; y += 1) {
        for (var x = -1; x <= 1; x += 1) {
            let trace_px = clamp(base + vec2<i32>(x, y), vec2<i32>(0), vec2<i32>(params.trace_size) - vec2<i32>(1));
            let guide = textureLoad(guide_image, trace_px, 0);
            if (guide.w < 0.0) {
                continue;
            }
            let low_delta = textureLoad(delta_image, trace_px, 0).xyz;
            let guide_normal = decodeNormal(guide.xy);
            let depth_weight = exp(-abs(guide.z - depth) * 256.0);
            let normal_weight = pow(max(dot(normal, guide_normal), 0.0), 16.0);
            let material_weight = exp(-abs(guide.w - center_material.x) * 12.0);
            let offset = vec2<f32>(trace_px) - low_position;
            let spatial = exp(-0.5 * dot(offset, offset));
            let weight = depth_weight * normal_weight * material_weight * spatial;
            delta += low_delta * weight;
            weight_sum += weight;
        }
    }
    let reconstructed = select(vec3(0.0), delta / max(weight_sum, 0.00001), weight_sum > 0.0001);
    return FragmentOutput(vec4(max(hdr.xyz + reconstructed, vec3(0.0)), hdr.w));
}
