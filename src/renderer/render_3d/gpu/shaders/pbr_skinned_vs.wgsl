// Skinned PBR vertex shader (hand-maintained WGSL).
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

@group(1) @binding(0) var<uniform> global: PbrVertUniforms;
@group(1) @binding(1) var<storage, read> joint_matrices: array<mat4x4<f32>>;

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
    @location(0) in_pos: vec3<f32>,
    @location(1) in_normal: vec3<f32>,
    @location(2) in_uv: vec2<f32>,
    @location(3) in_joints: vec4<u32>,
    @location(4) in_weights: vec4<f32>,
    @location(10) in_uv1: vec2<f32>,
) -> VertexOutput {
    let skin_mat = computeSkinMatrix(global.skin_info.x, global.skin_info.y, in_joints, in_weights);

    var local_pos = skin_mat * vec4<f32>(in_pos, 1.0);
    let local_norm = (mat3x3<f32>(skin_mat[0].xyz, skin_mat[1].xyz, skin_mat[2].xyz) * in_normal);
    // @zengy:hook vertex_deform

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
    var prev_local_pos = local_pos;
    if (global.skin_info.w > 0u) {
        prev_local_pos = computeSkinMatrix(global.skin_info.z, global.skin_info.w, in_joints, in_weights) * vec4<f32>(in_pos, 1.0);
    }
    let prev_clip_pos = global.prev_mvp * prev_local_pos;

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
        select(0.0, global.shadow_offset.w, global.skin_info.w > 0u),
        in_uv1,
    );
}
