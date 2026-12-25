// Ribbon expanded from a point list: two vertices per point, facing the camera.
struct Camera {
    view_proj: mat4x4f,
    position_time: vec4f,
    right: vec4f,
    up: vec4f,
}

@group(0) @binding(0) var<uniform> camera: Camera;

struct Point {
    position_width: vec4f,
    color: vec4f,
}

@group(0) @binding(1) var<storage, read> points: array<Point>;

struct Out {
    @builtin(position) position: vec4f,
    @location(0) color: vec4f,
    @location(1) side: f32,
}

@vertex
fn vs_main(@builtin(vertex_index) vertex: u32) -> Out {
    let index = vertex / 2u;
    let last = arrayLength(&points) - 1u;
    let point = points[index];
    let previous = points[max(index, 1u) - 1u].position_width.xyz;
    let next = points[min(index + 1u, last)].position_width.xyz;
    let tangent = next - previous;
    let to_camera = camera.position_time.xyz - point.position_width.xyz;
    let across = cross(tangent, to_camera);
    let side = select(-1.0, 1.0, (vertex & 1u) == 1u);
    let offset = across / max(length(across), 1e-5) * point.position_width.w * side;
    var out: Out;
    out.position = camera.view_proj * vec4f(point.position_width.xyz + offset, 1.0);
    out.color = point.color;
    out.side = side;
    return out;
}

@fragment
fn fs_main(in: Out) -> @location(0) vec4f {
    let core = 1.0 - in.side * in.side;
    return vec4f(in.color.rgb * (0.35 + core), in.color.a * core);
}
