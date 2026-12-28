// Skinned PBR vertex shader with morph targets (hand-maintained WGSL).
// Same interface as pbr_skinned_vs.wgsl plus group 1 bindings 2 (per-mesh displacements) and 3 (frame weights).
// Morph displacements are applied to the bind-pose position and normal before skinning.
struct PbrVertUniforms {
    model: mat4x4<f32>,
    normal_matrix: mat4x4<f32>,
    mvp: mat4x4<f32>,
    prev_mvp: mat4x4<f32>,
    light_vp: array<mat4x4<f32>, 4>,
    shadow_offset: vec4<f32>,
    cascade_texel: vec4<f32>,
    to_sun: vec4<f32>,
    skin_info: vec4<u32>, // x = joint_offset, y = joint_count, z = prev_joint_offset, w = prev_joint_count
    morph_info: vec4<u32>, // x = weight_offset, y = weight_count, z = prev_weight_offset, w = prev_weight_count
}

struct VertexOutput {
    @builtin(position) @invariant gl_Position: vec4<f32>,
    @location(0) v_world_pos: vec3<f32>,
    @location(1) v_world_normal: vec3<f32>,
    @location(2) v_uv: vec2<f32>,
    @location(3) v_light_pos: vec4<f32>,
    @location(4) v_light_pos_1: vec4<f32>,
    @location(5) v_light_pos_2: vec4<f32>,
    @location(6) v_light_pos_3: vec4<f32>,
    @location(7) v_prev_clip_pos: vec4<f32>,
    @location(8) v_curr_clip_pos: vec4<f32>,
    @location(9) motion_history_valid: f32,
    @location(10) v_uv1: vec2<f32>,
}

struct MorphedVertex {
    position: vec3<f32>,
    normal: vec3<f32>,
}

@group(1) @binding(0) var<uniform> global: PbrVertUniforms;
@group(1) @binding(1) var<storage, read> joint_matrices: array<mat4x4<f32>>;
// [0] = header (bitcast u32: x = target_count, y = vertex_count); then target-major
// position/normal displacement pairs at 1 + (target * vertex_count + vertex) * 2.
@group(1) @binding(2) var<storage, read> morph_deltas: array<vec4<f32>>;
@group(1) @binding(3) var<storage, read> morph_weights: array<f32>;

fn applyMorphTargets(vertex_index: u32, weight_offset: u32, weight_count: u32, pos: vec3<f32>, normal: vec3<f32>) -> MorphedVertex {
    var out = MorphedVertex(pos, normal);
    let header = bitcast<vec4<u32>>(morph_deltas[0]);
    let vertex_count = header.y;
    if (weight_count == 0u || vertex_index >= vertex_count) {
        return out;
    }
    let target_count = min(header.x, weight_count);
    for (var t: u32 = 0u; t < target_count; t = t + 1u) {
        let w = morph_weights[weight_offset + t];
        if (w != 0.0) {
            let base = 1u + (t * vertex_count + vertex_index) * 2u;
            out.position = out.position + w * morph_deltas[base].xyz;
            out.normal = out.normal + w * morph_deltas[base + 1u].xyz;
        }
    }
    return out;
}

fn computeSkinMatrix(base: u32, count: u32, in_joints: vec4<u32>, in_weights: vec4<f32>) -> mat4x4<f32> {
    var w = vec4<f32>(0.0, 0.0, 0.0, 0.0);
    if (count > 0u) {
        if (in_joints.x < count) { w.x = in_weights.x; }
        if (in_joints.y < count) { w.y = in_weights.y; }
        if (in_joints.z < count) { w.z = in_weights.z; }
        if (in_joints.w < count) { w.w = in_weights.w; }
    }
    let w_sum = w.x + w.y + w.z + w.w;
    var skin_mat = mat4x4<f32>(
        vec4<f32>(1.0, 0.0, 0.0, 0.0),
        vec4<f32>(0.0, 1.0, 0.0, 0.0),
        vec4<f32>(0.0, 0.0, 1.0, 0.0),
        vec4<f32>(0.0, 0.0, 0.0, 1.0),
    );
    if (w_sum > 1e-5 && count > 0u) {
        let inv_w = 1.0 / w_sum;
        skin_mat = mat4x4<f32>(
            vec4<f32>(0.0, 0.0, 0.0, 0.0),
            vec4<f32>(0.0, 0.0, 0.0, 0.0),
            vec4<f32>(0.0, 0.0, 0.0, 0.0),
            vec4<f32>(0.0, 0.0, 0.0, 0.0),
        );
        if (w.x > 0.0) { skin_mat += joint_matrices[base + in_joints.x] * (w.x * inv_w); }
        if (w.y > 0.0) { skin_mat += joint_matrices[base + in_joints.y] * (w.y * inv_w); }
        if (w.z > 0.0) { skin_mat += joint_matrices[base + in_joints.z] * (w.z * inv_w); }
        if (w.w > 0.0) { skin_mat += joint_matrices[base + in_joints.w] * (w.w * inv_w); }
    }
    return skin_mat;
}

@vertex
fn main(
    @builtin(vertex_index) vertex_index: u32,
    @location(0) in_pos: vec3<f32>,
    @location(1) in_normal: vec3<f32>,
    @location(2) in_uv: vec2<f32>,
    @location(3) in_joints: vec4<u32>,
    @location(4) in_weights: vec4<f32>,
    @location(10) in_uv1: vec2<f32>,
) -> VertexOutput {
    let morphed = applyMorphTargets(vertex_index, global.morph_info.x, global.morph_info.y, in_pos, in_normal);
    let skin_mat = computeSkinMatrix(global.skin_info.x, global.skin_info.y, in_joints, in_weights);

    var local_pos = skin_mat * vec4<f32>(morphed.position, 1.0);
    let local_norm = (mat3x3<f32>(skin_mat[0].xyz, skin_mat[1].xyz, skin_mat[2].xyz) * morphed.normal);

    let wp = global.model * local_pos;
    let world_normal = normalize(mat3x3<f32>(global.normal_matrix[0].xyz, global.normal_matrix[1].xyz, global.normal_matrix[2].xyz) * local_norm);

    let n_dot_l = clamp(dot(world_normal, global.to_sun.xyz), 0.0, 1.0);
    let slope = sqrt(max(1.0 - n_dot_l * n_dot_l, 0.0));

    var light_pos: array<vec4<f32>, 4>;
    for (var i: i32 = 0; i < 4; i = i + 1) {
        let offset = world_normal * (global.shadow_offset.x * global.cascade_texel[i] * slope);
        light_pos[i] = global.light_vp[i] * vec4<f32>(wp.xyz + offset, 1.0);
    }

    let clip_pos = global.mvp * local_pos;
    // Previous position: previous joints (when recorded) applied to the previous weights (when recorded).
    var prev_skin_mat = skin_mat;
    if (global.skin_info.w > 0u) {
        prev_skin_mat = computeSkinMatrix(global.skin_info.z, global.skin_info.w, in_joints, in_weights);
    }
    var prev_morph_pos = morphed.position;
    if (global.morph_info.w > 0u) {
        prev_morph_pos = applyMorphTargets(vertex_index, global.morph_info.z, global.morph_info.w, in_pos, in_normal).position;
    }
    let prev_clip_pos = global.prev_mvp * (prev_skin_mat * vec4<f32>(prev_morph_pos, 1.0));
    // Motion history is valid only when every deformation present this frame was also recorded last frame.
    let skin_history = global.skin_info.y == 0u || global.skin_info.w > 0u;
    let morph_history = global.morph_info.y == 0u || global.morph_info.w > 0u;

    return VertexOutput(
        clip_pos,
        wp.xyz,
        world_normal,
        in_uv,
        light_pos[0],
        light_pos[1],
        light_pos[2],
        light_pos[3],
        prev_clip_pos,
        clip_pos,
        select(0.0, global.shadow_offset.w, skin_history && morph_history),
        in_uv1,
    );
}
