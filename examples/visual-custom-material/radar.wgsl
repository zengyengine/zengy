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
@fragment
fn main(@location(2) uv: vec2<f32>) -> FragmentOutput {
    let p = uv * 2.0 - 1.0;
    let radius = length(p);
    let angle = atan2(p.y, p.x);
    let sweep = fract((angle - effect.time * 1.8) / 6.283185);
    let trail = exp(-sweep * 9.0);
    let rings = 1.0 - smoothstep(0.015, 0.035, abs(fract(radius * effect.scale) - 0.5));
    let cross = 1.0 - smoothstep(0.008, 0.02, min(abs(p.x), abs(p.y)));
    let border = 1.0 - smoothstep(0.01, 0.025, abs(radius - 0.92));
    let signal = max(max(rings * 0.5, cross * 0.4), border);
    let color = vec3<f32>(0.008, 0.025, 0.02) + effect.tint.rgb *
        (signal + trail * (1.0 - smoothstep(0.9, 1.0, radius)));
    return FragmentOutput(vec4<f32>(color, 1.0), vec4<f32>(0.0));
}
