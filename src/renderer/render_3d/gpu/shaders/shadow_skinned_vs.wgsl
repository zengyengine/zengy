// Hand-maintained skinned shadow vertex shader for zengy.
struct ShadowSkinnedUniforms {
    light_mvp: mat4x4<f32>,
    skin_info: vec4<u32>,
}

struct VertexOutput {
    @builtin(position) @invariant gl_Position: vec4<f32>,
    @location(0) v_uv: vec2<f32>,
}

@group(1) @binding(0)
var<uniform> global: ShadowSkinnedUniforms;

@group(1) @binding(1)
var<storage, read> joint_matrices: array<mat4x4<f32>>;

fn skinPosition(pos: vec3<f32>, joints: vec4<u32>, weights: vec4<f32>) -> vec3<f32> {
    let base = global.skin_info.x;
    let count = global.skin_info.y;
    var w = vec4<f32>(0.0, 0.0, 0.0, 0.0);
    if (count > 0u) {
        if (joints.x < count) { w.x = weights.x; }
        if (joints.y < count) { w.y = weights.y; }
        if (joints.z < count) { w.z = weights.z; }
        if (joints.w < count) { w.w = weights.w; }
    }
    let w_sum = w.x + w.y + w.z + w.w;
    if (w_sum <= 1e-5 || count == 0u) {
        return pos;
    }
    let inv_w = 1.0 / w_sum;
    let p = vec4<f32>(pos, 1.0);
    var out_pos = vec4<f32>(0.0, 0.0, 0.0, 0.0);
    if (w.x > 0.0) { out_pos += (joint_matrices[base + joints.x] * p) * (w.x * inv_w); }
    if (w.y > 0.0) { out_pos += (joint_matrices[base + joints.y] * p) * (w.y * inv_w); }
    if (w.z > 0.0) { out_pos += (joint_matrices[base + joints.z] * p) * (w.z * inv_w); }
    if (w.w > 0.0) { out_pos += (joint_matrices[base + joints.w] * p) * (w.w * inv_w); }
    return out_pos.xyz;
}

@vertex
fn main(
    @location(0) in_pos: vec3<f32>,
    @location(1) in_normal: vec3<f32>,
    @location(2) in_uv: vec2<f32>,
    @location(3) in_joints: vec4<u32>,
    @location(4) in_weights: vec4<f32>,
) -> VertexOutput {
    _ = in_normal;
    var out: VertexOutput;
    out.v_uv = in_uv;
    var skinned_pos = skinPosition(in_pos, in_joints, in_weights);
    // @zengy:hook vertex_deform
    out.gl_Position = global.light_mvp * vec4<f32>(skinned_pos, 1.0);
    return out;
}
