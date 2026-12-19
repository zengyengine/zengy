// Skinned depth-only vertex shader with morph targets (hand-maintained WGSL), used by shadow maps and the
// depth prepass. Same interface as shadow_skinned_vs.wgsl plus group 1 bindings 2 (per-mesh displacements)
// and 3 (frame weights); skin_info.zw carry the weight offset and count.
struct ShadowSkinnedUniforms {
    light_mvp: mat4x4<f32>,
    skin_info: vec4<u32>, // x = joint_offset, y = joint_count, z = weight_offset, w = weight_count
}

struct VertexOutput {
    @builtin(position) @invariant gl_Position: vec4<f32>,
    @location(0) v_uv: vec2<f32>,
}

@group(1) @binding(0)
var<uniform> global: ShadowSkinnedUniforms;

@group(1) @binding(1)
var<storage, read> joint_matrices: array<mat4x4<f32>>;

// [0] = header (bitcast u32: x = target_count, y = vertex_count); then target-major
// position/normal displacement pairs at 1 + (target * vertex_count + vertex) * 2.
@group(1) @binding(2)
var<storage, read> morph_deltas: array<vec4<f32>>;

@group(1) @binding(3)
var<storage, read> morph_weights: array<f32>;

fn morphPosition(vertex_index: u32, pos: vec3<f32>) -> vec3<f32> {
    let weight_offset = global.skin_info.z;
    let weight_count = global.skin_info.w;
    let header = bitcast<vec4<u32>>(morph_deltas[0]);
    let vertex_count = header.y;
    if (weight_count == 0u || vertex_index >= vertex_count) {
        return pos;
    }
    let target_count = min(header.x, weight_count);
    var out_pos = pos;
    for (var t: u32 = 0u; t < target_count; t = t + 1u) {
        let w = morph_weights[weight_offset + t];
        if (w != 0.0) {
            out_pos = out_pos + w * morph_deltas[1u + (t * vertex_count + vertex_index) * 2u].xyz;
        }
    }
    return out_pos;
}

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
    @builtin(vertex_index) vertex_index: u32,
    @location(0) in_pos: vec3<f32>,
    @location(1) in_normal: vec3<f32>,
    @location(2) in_uv: vec2<f32>,
    @location(3) in_joints: vec4<u32>,
    @location(4) in_weights: vec4<f32>,
) -> VertexOutput {
    _ = in_normal;
    var out: VertexOutput;
    out.v_uv = in_uv;
    let skinned_pos = skinPosition(morphPosition(vertex_index, in_pos), in_joints, in_weights);
    out.gl_Position = global.light_mvp * vec4<f32>(skinned_pos, 1.0);
    return out;
}
