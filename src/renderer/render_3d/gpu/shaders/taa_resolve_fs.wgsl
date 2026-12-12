struct TaaParams {
    dimensions_blend_history: vec4<f32>,
    history_exposure: vec4<f32>,
}

struct FragmentOutput {
    @location(0) resolved_hdr: vec4<f32>,
    @location(1) current_depth: vec4<f32>,
}

@group(0) @binding(0)
var current_hdr: texture_2d<f32>;
@group(0) @binding(32)
var current_hdr_sampler: sampler;
@group(0) @binding(1)
var history_hdr: texture_2d<f32>;
@group(0) @binding(33)
var history_hdr_sampler: sampler;
@group(0) @binding(2)
var velocity_texture: texture_2d<f32>;
@group(0) @binding(34)
var velocity_sampler: sampler;
@group(0) @binding(3)
var current_depth_texture: texture_depth_2d;
@group(0) @binding(4)
var history_depth_texture: texture_2d<f32>;
@group(1) @binding(0)
var<uniform> params: TaaParams;

// Bound HDR before accumulating moments. The same scale is applied to
// every channel so a bright highlight retains its chromaticity.
fn encodeHistory(rgb: vec3<f32>) -> vec3<f32> {
    let c = max(rgb, vec3(0.0)) / (1.0 + max(0.0, max(rgb.r, max(rgb.g, rgb.b))));
    let rb = 0.5 * (c.r + c.b);
    return vec3(0.5 * (rb + c.g), 0.5 * (c.r - c.b), 0.5 * (c.g - rb));
}

fn decodeHistory(ycc: vec3<f32>) -> vec3<f32> {
    let rb = ycc.x - ycc.z;
    let c = max(vec3(rb + ycc.y, ycc.x + ycc.z, rb - ycc.y), vec3(0.0));
    return c / max(1.0 - max(c.r, max(c.g, c.b)), 1.0 / 65504.0);
}

@fragment
fn main(@builtin(position) position: vec4<f32>) -> FragmentOutput {
    let dimensions = max(vec2<i32>(params.dimensions_blend_history.xy), vec2<i32>(1));
    let pixel = clamp(vec2<i32>(position.xy), vec2<i32>(0), dimensions - vec2<i32>(1));
    let current_uv = (vec2<f32>(pixel) + vec2<f32>(0.5)) / vec2<f32>(dimensions);
    let current = textureLoad(current_hdr, pixel, 0);
    let depth = textureLoad(current_depth_texture, pixel, 0);

    var output: FragmentOutput;
    output.resolved_hdr = current;
    output.current_depth = vec4<f32>(depth, 0.0, 0.0, 1.0);

    if (params.dimensions_blend_history.w < 0.5) {
        return output;
    }

    let velocity = textureSampleLevel(velocity_texture, velocity_sampler, current_uv, 0.0);
    if (velocity.z < 0.5) {
        return output;
    }

    let previous_uv = current_uv - velocity.xy;
    if (any(previous_uv < vec2<f32>(0.0)) || any(previous_uv >= vec2<f32>(1.0))) {
        return output;
    }

    let previous_pixel = clamp(vec2<i32>(previous_uv * vec2<f32>(dimensions)), vec2<i32>(0), dimensions - vec2<i32>(1));
    let previous_depth = textureLoad(history_depth_texture, previous_pixel, 0).x;
    let expected_previous_depth = velocity.w;
    let depth_tolerance = max(0.0002, abs(expected_previous_depth) * 0.001);
    if (abs(previous_depth - expected_previous_depth) > depth_tolerance) {
        return output;
    }

    var first = vec3(0.0);
    var second = vec3(0.0);
    var peak = vec3(0.0);
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            let tap = clamp(pixel + vec2<i32>(x, y), vec2<i32>(0), dimensions - 1);
            let rgb = textureLoad(current_hdr, tap, 0).rgb;
            let c = encodeHistory(rgb);
            first += c;
            second += c * c;
            peak = max(peak, rgb);
        }
    }
    let mean = first / 9.0;
    let sigma = sqrt(max(second / 9.0 - mean * mean, vec3(0.0)));
    let history = textureSampleLevel(history_hdr, history_hdr_sampler, previous_uv, 0.0);
    let delta = encodeHistory(history.rgb * params.history_exposure.x) - mean;
    // Clip along the line to the mean to preserve hue at the box boundary.
    let extent = max(1.25 * sigma, vec3(1e-5));
    let ratio = abs(delta) / extent;
    let clipped = mean + delta / max(1.0, max(ratio.x, max(ratio.y, ratio.z)));
    let current_weight = clamp(params.dimensions_blend_history.z, 0.0, 1.0);
    let result = decodeHistory(mix(clipped, encodeHistory(current.rgb), current_weight));
    output.resolved_hdr = vec4<f32>(min(result, peak), current.a);
    return output;
}
