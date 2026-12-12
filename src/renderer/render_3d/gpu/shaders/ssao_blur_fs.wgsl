struct SsaoBlurParams {
    depth_range: vec4<f32>,
}

@group(0) @binding(0)
var zengy_u_ssao_image: texture_2d<f32>;
@group(0) @binding(32)
var zengy_u_ssao_sampler: sampler;
@group(0) @binding(1)
var zengy_u_depth_image: texture_depth_2d;
@group(0) @binding(33)
var zengy_u_depth_sampler: sampler;
@group(1) @binding(0)
var<uniform> global: SsaoBlurParams;

fn linearDepth(d: f32) -> f32 {
    let n = global.depth_range.x;
    let f = global.depth_range.y;
    return n * f / max(f - d * (f - n), 1e-6);
}

@fragment
fn main(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let depth = textureLoad(zengy_u_depth_image, vec2<i32>(position.xy), 0);
    if (depth >= 0.9999) { return vec4(1.0); }

    let full = vec2<f32>(textureDimensions(zengy_u_depth_image));
    let size = vec2<i32>(textureDimensions(zengy_u_ssao_image));
    let scale = full / vec2<f32>(size);
    let low = position.xy / scale - 0.5;
    let center = vec2<i32>(floor(low + 0.5));
    let z = linearDepth(depth);
    var sum = vec2(0.0);
    var weights = vec2(0.0);
    for (var y = -2; y <= 2; y++) {
        for (var x = -2; x <= 2; x++) {
            let tap = center + vec2<i32>(x, y);
            if (any(tap < vec2<i32>(0)) || any(tap >= size)) { continue; }
            let source = vec2<i32>((vec2<f32>(tap) + 0.5) * full / vec2<f32>(size));
            let sample_depth = textureLoad(zengy_u_depth_image, source, 0);
            if (sample_depth >= 0.9999) { continue; }
            let relative = (linearDepth(sample_depth) - z) / max(z, 0.1);
            let delta = vec2<f32>(tap) - low;
            // Fractional coverage of a four-texel box. On flat surfaces every
            // phase contributes equally as the footprint crosses tile boundaries.
            let coverage = clamp(2.5 - abs(delta), vec2(0.0), vec2(1.0));
            let ao = coverage.x * coverage.y * exp(-400.0 * relative * relative);
            // Contact is independent of the AO pattern and needs a tighter footprint.
            let contact = exp(-0.5 * dot(delta, delta) - 100.0 * relative * relative);
            let weight = vec2(ao, contact);
            sum += textureLoad(zengy_u_ssao_image, tap, 0).xy * weight;
            weights += weight;
        }
    }
    let visibility = select(vec2(1.0), sum / max(weights, vec2(1e-4)), weights > vec2(1e-4));
    return vec4(visibility, 1.0, 1.0);
}
