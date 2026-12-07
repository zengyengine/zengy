struct DepthOfFieldParams {
    dimensions: vec4<f32>,
    lens: vec4<f32>,
    quality: vec4<f32>,
}

@group(0) @binding(0) var source_image: texture_2d<f32>;
@group(0) @binding(1) var depth_image: texture_depth_2d;
@group(1) @binding(0) var<uniform> params: DepthOfFieldParams;

fn linear_depth(depth: f32) -> f32 {
    let near = params.quality.y;
    let far = params.quality.z;
    if (params.dimensions.z > 0.5) {
        return max(near + depth * (far - near), 1.0e-5);
    }
    return (near * far) / max(far - depth * (far - near), 1.0e-5);
}

fn circle_of_confusion_pixels(depth_m: f32) -> f32 {
    let focal_mm = params.lens.x;
    let focus_mm = params.lens.y * 1000.0;
    let f_stop = max(params.lens.z, 0.7);
    let sensor_mm = max(params.lens.w, 1.0);
    let depth_mm = max(depth_m * 1000.0, focal_mm + 1.0);
    let denominator = f_stop * depth_mm * max(focus_mm - focal_mm, 1.0);
    let coc_mm = focal_mm * focal_mm * (depth_mm - focus_mm) / denominator;
    return clamp(coc_mm * params.dimensions.x / sensor_mm, -params.quality.x, params.quality.x);
}

@fragment
fn main(@builtin(position) position: vec4<f32>) -> @location(0) vec4<f32> {
    let dimensions = vec2<i32>(params.dimensions.xy);
    let pixel = clamp(vec2<i32>(position.xy), vec2<i32>(0), dimensions - vec2<i32>(1));
    let center = textureLoad(source_image, pixel, 0);
    let center_depth = linear_depth(textureLoad(depth_image, pixel, 0));
    let radius = abs(circle_of_confusion_pixels(center_depth));
    if (radius < 0.75) { return center; }

    let sample_count = i32(clamp(params.quality.w, 4.0, 16.0));
    let golden_angle = 2.39996323;
    var sum = center.rgb;
    var weight_sum = 1.0;
    for (var i = 0; i < 16; i += 1) {
        if (i >= sample_count) { break; }
        let radial = sqrt((f32(i) + 0.5) / f32(sample_count));
        let angle = f32(i) * golden_angle;
        let offset = vec2<i32>(round(vec2<f32>(cos(angle), sin(angle)) * radial * radius));
        let sample_pixel = pixel + offset;
        if (all(sample_pixel >= vec2<i32>(0)) && all(sample_pixel < dimensions)) {
            let sample_depth = linear_depth(textureLoad(depth_image, sample_pixel, 0));
            // Reject samples across strong depth discontinuities to limit foreground/background bleeding.
            if (abs(sample_depth - center_depth) <= max(center_depth * 0.04, 0.03)) {
                sum += textureLoad(source_image, sample_pixel, 0).rgb;
                weight_sum += 1.0;
            }
        }
    }
    return vec4<f32>(sum / weight_sum, center.a);
}
