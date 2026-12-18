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
fn main(@location(2) uv: vec2<f32>, @location(1) normal: vec3<f32>) -> FragmentOutput {
    let p = uv * effect.scale;
    let row = floor(p.y);
    let tile = vec2<f32>(p.x + 0.5 * (row - 2.0 * floor(row * 0.5)), p.y);
    let f = fract(tile);
    let edge = min(min(f.x, 1.0 - f.x), min(f.y, 1.0 - f.y));
    let grout = smoothstep(0.025, 0.055, edge);
    let n = normalize(normal);
    let light = normalize(vec3<f32>(0.55, 0.85, 0.45));
    let diffuse = max(dot(n, light), 0.0);
    let variation = 0.75 + 0.25 * sin(dot(floor(tile), vec2<f32>(12.7, 7.3)));
    let glaze = effect.tint.rgb * variation * (0.25 + diffuse);
    let color = mix(vec3<f32>(0.12, 0.10, 0.08), glaze, grout);
    return FragmentOutput(vec4<f32>(color, 1.0), vec4<f32>(0.0));
}
