// Camera-facing soft sprites, one instance per CPU particle.
struct Camera {
    view_proj: mat4x4f,
    position_time: vec4f,
    right: vec4f,
    up: vec4f,
}

@group(0) @binding(0) var<uniform> camera: Camera;

struct Particle {
    position_size: vec4f,
    color: vec4f,
}

@group(0) @binding(1) var<storage, read> particles: array<Particle>;

struct Out {
    @builtin(position) position: vec4f,
    @location(0) color: vec4f,
    @location(1) local: vec2f,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Out {
    var corners = array<vec2f, 6>(
        vec2f(-1.0, -1.0), vec2f(1.0, -1.0), vec2f(1.0, 1.0),
        vec2f(-1.0, -1.0), vec2f(1.0, 1.0), vec2f(-1.0, 1.0));
    let particle = particles[instance];
    let corner = corners[vertex];
    let world = particle.position_size.xyz
        + (camera.right.xyz * corner.x + camera.up.xyz * corner.y) * particle.position_size.w;
    var out: Out;
    out.position = camera.view_proj * vec4f(world, 1.0);
    out.color = particle.color;
    out.local = corner;
    return out;
}

@fragment
fn fs_main(in: Out) -> @location(0) vec4f {
    let falloff = max(1.0 - dot(in.local, in.local), 0.0);
    return vec4f(in.color.rgb, in.color.a * falloff);
}
