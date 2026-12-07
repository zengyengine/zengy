struct MotionBlurParams {
    dimensions: vec4<f32>,
    motion: vec4<f32>,
    quality: vec4<f32>,
}

@group(0) @binding(0) var source_image: texture_2d<f32>;
@group(0) @binding(1) var motion_image: texture_2d<f32>;
@group(0) @binding(2) var depth_image: texture_depth_2d;
@group(1) @binding(0) var<uniform> params: MotionBlurParams;

fn linear_depth(depth: f32) -> f32 {
    let near = params.quality.y;
    let far = params.quality.z;
    if (params.quality.w > 0.5) {
        return max(near + depth * (far - near), 1.0e-5);
    }
    return (near * far) / max(far - depth * (far - near), 1.0e-5);
}

@fragment
fn main(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let dimensions = vec2<i32>(params.dimensions.xy);
    let pixel = clamp(vec2<i32>(position.xy), vec2<i32>(0), dimensions - vec2<i32>(1));
    let base = textureLoad(source_image, pixel, 0);
    let center_motion = textureLoad(motion_image, pixel, 0);
    if (params.motion.z <= 0.0) {
        return base;
    }

    let center_depth = linear_depth(textureLoad(depth_image, pixel, 0));
    var velocity = vec2<f32>(0.0);
    if (center_motion.z > 0.5) {
        velocity = center_motion.xy - params.motion.xy;
    }
    var best_length = length(velocity);
    // A small neighborhood dilation reduces gaps along fast moving silhouettes.
    for (var y = -2; y <= 2; y += 1) {
        for (var x = -2; x <= 2; x += 1) {
            let sample_pixel = clamp(pixel + vec2<i32>(x, y), vec2<i32>(0), dimensions - vec2<i32>(1));
            let candidate = textureLoad(motion_image, sample_pixel, 0);
            if (candidate.z > 0.5) {
                let candidate_depth = linear_depth(textureLoad(depth_image, sample_pixel, 0));
                if (abs(candidate_depth - center_depth) > max(center_depth * 0.025, 0.02)) {
                    continue;
                }
                let candidate_velocity = candidate.xy - params.motion.xy;
                let candidate_length = length(candidate_velocity);
                if (candidate_length > best_length) {
                    best_length = candidate_length;
                    velocity = candidate_velocity;
                }
            }
        }
    }
    let max_uv = params.motion.w / max(params.dimensions.x, params.dimensions.y);
    let velocity_length = length(velocity);
    if (velocity_length > max_uv) {
        velocity *= max_uv / velocity_length;
    }

    let sample_count = i32(clamp(params.quality.x, 4.0, 16.0));
    var accumulated = base.rgb;
    var weight_sum = 1.0;
    for (var i = 0; i < 16; i += 1) {
        if (i >= sample_count) { break; }
        let t = (f32(i) + 0.5) / f32(sample_count) - 0.5;
        let offset = vec2<i32>(round(-velocity * params.motion.z * t * params.dimensions.xy));
        let sample_pixel = pixel + offset;
        if (all(sample_pixel >= vec2<i32>(0)) && all(sample_pixel < dimensions)) {
            let sample_depth = linear_depth(textureLoad(depth_image, sample_pixel, 0));
            if (abs(sample_depth - center_depth) <= max(center_depth * 0.025, 0.02)) {
                accumulated += textureLoad(source_image, sample_pixel, 0).rgb;
                weight_sum += 1.0;
            }
        }
    }
    return vec4<f32>(accumulated / weight_sum, base.a);
}
