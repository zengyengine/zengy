// Expanding ring that bends the copied HDR scene and adds a faint rim.
struct Wave {
    shape: vec4f, // centre uv, radius, aspect
}

@group(0) @binding(0) var<uniform> wave: Wave;
@group(0) @binding(1) var scene: texture_2d<f32>;
@group(0) @binding(2) var scene_sampler: sampler;

struct Out {
    @builtin(position) position: vec4f,
    @location(0) uv: vec2f,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32) -> Out {
    let uv = vec2f(f32((vertex << 1u) & 2u), f32(vertex & 2u));
    var out: Out;
    out.position = vec4f(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    out.uv = uv;
    return out;
}

@fragment
fn fs_main(in: Out) -> @location(0) vec4f {
    let delta = (in.uv - wave.shape.xy) * vec2f(wave.shape.w, 1.0);
    let distance = length(delta);
    let width = 0.05;
    let band = max(1.0 - abs(distance - wave.shape.z) / width, 0.0);
    let direction = delta / max(distance, 1e-5) / vec2f(wave.shape.w, 1.0);
    let uv = in.uv - direction * band * 0.045;
    let color = textureSampleLevel(scene, scene_sampler, uv, 0.0);
    return vec4f(color.rgb + vec3f(0.15, 0.35, 0.6) * band * band, color.a);
}
