struct BloomDownParams {
    texel_thresh: vec4<f32>,
}

struct FragmentOutput {
    @location(0) frag_color: vec4<f32>,
}

@group(0) @binding(0) 
var zengy_u_src_image: texture_2d<f32>;
@group(0) @binding(32) 
var zengy_u_src_sampler: sampler;
@group(1) @binding(0) 
var<uniform> global: BloomDownParams;

fn readBloom(uv: vec2<f32>) -> vec3<f32> {
    return max(textureSampleLevel(zengy_u_src_image, zengy_u_src_sampler, uv, 0.0).rgb, vec3(0.0));
}

// Normalize the Karis weights so a uniform bright region keeps its energy.
fn bloomGroup(color: vec3<f32>, weight: f32) -> vec4<f32> {
    let luminance = dot(color, vec3(0.2126, 0.7152, 0.0722));
    let scale = max(global.texel_thresh.z, 0.0001);
    let attenuation = select(1.0, scale / (scale + luminance), global.texel_thresh.w > 0.5);
    return vec4(color, 1.0) * (weight * attenuation);
}

@fragment
fn main(@location(0) v_ndc: vec2<f32>) -> FragmentOutput {
    let uv = v_ndc * vec2(0.5, -0.5) + 0.5;
    let t = global.texel_thresh.xy;
    let d = vec2(t.x, -t.y);
    let inner = (readBloom(uv - t) + readBloom(uv + t) + readBloom(uv - d) + readBloom(uv + d)) * 0.25;
    let x = vec2(2.0 * t.x, 0.0);
    let y = vec2(0.0, 2.0 * t.y);
    let center = readBloom(uv);
    let left = readBloom(uv - x);
    let right = readBloom(uv + x);
    let top = readBloom(uv - y);
    let bottom = readBloom(uv + y);
    var total = bloomGroup(inner, 0.5);
    total += bloomGroup((center + left + top + readBloom(uv - x - y)) * 0.25, 0.125);
    total += bloomGroup((center + right + top + readBloom(uv + x - y)) * 0.25, 0.125);
    total += bloomGroup((center + left + bottom + readBloom(uv - x + y)) * 0.25, 0.125);
    total += bloomGroup((center + right + bottom + readBloom(uv + x + y)) * 0.25, 0.125);
    var color = total.rgb / max(total.w, 1e-12);
    if (global.texel_thresh.w > 0.5) {
        let peak = max(color.r, max(color.g, color.b));
        let threshold = global.texel_thresh.z;
        let knee = threshold * 0.5;
        let soft = clamp(peak - threshold + knee, 0.0, 2.0 * knee);
        let contribution = max(soft * soft / max(4.0 * knee, 1e-5), peak - threshold);
        color *= contribution / max(peak, 1e-5);
    }
    return FragmentOutput(vec4(color, 1.0));
}
