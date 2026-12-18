struct EffectParams {
    tint: vec4<f32>,
    time: f32,
    scale: f32,
    _pad0: f32,
    _pad1: f32,
}
struct FragmentOutput {
    @location(0) color: vec4<f32>,
    @location(1) motion: vec4<f32>,
}
@group(0) @binding(3) var<uniform> effect: EffectParams;
fn hash_cell(p: vec2<f32>) -> vec2<f32> {
    return fract(sin(vec2<f32>(dot(p, vec2<f32>(127.1, 311.7)),
        dot(p, vec2<f32>(269.5, 183.3)))) * 43758.5453);
}
@fragment
fn main(@location(2) uv: vec2<f32>) -> FragmentOutput {
    let p = uv * effect.scale;
    let cell = floor(p);
    let local = fract(p);
    var first = 8.0;
    var second = 8.0;
    for (var y = -1; y <= 1; y++) {
        for (var x = -1; x <= 1; x++) {
            let offset = vec2<f32>(f32(x), f32(y));
            let seed = hash_cell(cell + offset);
            let point = 0.5 + 0.35 * sin(6.2831 * seed + effect.time * 0.7);
            let d = length(offset + point - local);
            if (d < first) {
                second = first;
                first = d;
            } else {
                second = min(second, d);
            }
        }
    }
    let crack = 1.0 - smoothstep(0.015, 0.12, second - first);
    let heat = 1.0 - smoothstep(0.03, 0.32, second - first);
    let crust = vec3<f32>(0.055, 0.035, 0.03) * (0.6 + first);
    let color = mix(crust, effect.tint.rgb, heat) + vec3<f32>(1.8, 0.65, 0.12) * crack;
    return FragmentOutput(vec4<f32>(color, 1.0), vec4<f32>(0.0));
}
