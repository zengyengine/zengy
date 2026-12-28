// Camera-facing quad stretched between two world points, one instance per beam.
struct Camera {
    view_proj: mat4x4f,
    position_time: vec4f,
    right: vec4f,
    up: vec4f,
}

@group(0) @binding(0) var<uniform> camera: Camera;

struct Beam {
    from_width: vec4f,
    end: vec4f,
    color: vec4f,
}

@group(0) @binding(1) var<storage, read> beams: array<Beam>;

struct Out {
    @builtin(position) position: vec4f,
    @location(0) color: vec3f,
    @location(1) local: vec2f,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32, @builtin(instance_index) instance: u32) -> Out {
    var corners = array<vec2f, 6>(
        vec2f(0.0, -1.0), vec2f(1.0, -1.0), vec2f(1.0, 1.0),
        vec2f(0.0, -1.0), vec2f(1.0, 1.0), vec2f(0.0, 1.0));
    let beam = beams[instance];
    let corner = corners[vertex];
    let along = beam.end.xyz - beam.from_width.xyz;
    let point = beam.from_width.xyz + along * corner.x;
    let across = cross(along, camera.position_time.xyz - point);
    let world = point + across / max(length(across), 1e-5) * beam.from_width.w * corner.y;
    var out: Out;
    out.position = camera.view_proj * vec4f(world, 1.0);
    out.color = beam.color.rgb;
    out.local = corner;
    return out;
}

@fragment
fn fs_main(in: Out) -> @location(0) vec4f {
    let core = pow(1.0 - abs(in.local.y), 2.0);
    let flicker = 0.85 + 0.15 * sin(in.local.x * 40.0 - camera.position_time.w * 18.0);
    let ends = smoothstep(0.0, 0.08, in.local.x) * smoothstep(1.0, 0.92, in.local.x);
    return vec4f(in.color * core * flicker * ends, core * ends);
}
