struct PbrVertUniforms {
    model: mat4x4<f32>,
    normal_matrix: mat4x4<f32>,
    mvp: mat4x4<f32>,
    prev_mvp: mat4x4<f32>,
    light_vp: array<mat4x4<f32>, 4>,
    shadow_offset: vec4<f32>,
    cascade_texel: vec4<f32>,
    to_sun: vec4<f32>,
    skin_info: vec4<u32>,
}

struct PbrInstanceData {
    model: mat4x4<f32>,
    normal_matrix: mat4x4<f32>,
    mvp: mat4x4<f32>,
    prev_mvp: mat4x4<f32>,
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
@group(1) @binding(1) var<storage, read> instances: array<PbrInstanceData>;

@vertex
fn main(
    @location(0) in_pos: vec3<f32>,
    @location(1) in_normal: vec3<f32>,
    @location(2) in_uv: vec2<f32>,
    @location(10) in_uv1: vec2<f32>,
    @builtin(instance_index) instance_index: u32,
) -> VertexOutput {
    let instance = instances[instance_index];
    var local_pos = vec4<f32>(in_pos, 1.0);
    let local_norm = in_normal;
    // @zengy:hook vertex_deform
    let world = instance.model * local_pos;
    let world_normal = normalize((instance.normal_matrix * vec4<f32>(in_normal, 0.0)).xyz);
    let n_dot_l = clamp(dot(world_normal, global.to_sun.xyz), 0.0, 1.0);
    let slope = sqrt(max(1.0 - n_dot_l * n_dot_l, 0.0));
    let offset_0 = world_normal * ((global.shadow_offset.x * global.cascade_texel.x) * slope);
    let offset_1 = world_normal * ((global.shadow_offset.x * global.cascade_texel.y) * slope);
    let offset_2 = world_normal * ((global.shadow_offset.x * global.cascade_texel.z) * slope);
    let offset_3 = world_normal * ((global.shadow_offset.x * global.cascade_texel.w) * slope);
    let light_pos_0 = global.light_vp[0] * vec4<f32>(world.xyz + offset_0, 1.0);
    let light_pos_1 = global.light_vp[1] * vec4<f32>(world.xyz + offset_1, 1.0);
    let light_pos_2 = global.light_vp[2] * vec4<f32>(world.xyz + offset_2, 1.0);
    let light_pos_3 = global.light_vp[3] * vec4<f32>(world.xyz + offset_3, 1.0);
    let clip = instance.mvp * local_pos;
    let previous_clip = instance.prev_mvp * local_pos;
    return VertexOutput(
        clip,
        world.xyz,
        world_normal,
        in_uv,
        light_pos_0,
        light_pos_1,
        light_pos_2,
        light_pos_3,
        previous_clip,
        clip,
        global.shadow_offset.w,
        in_uv1,
    );
}
