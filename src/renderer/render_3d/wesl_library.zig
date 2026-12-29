//! Canonical embedded WESL shader library (`zengy::core::*`, `zengy::math::*`,
//! `zengy::mesh::*`, `zengy::pbr::*`, `zengy::prepass::*`, `zengy::postprocess::*`).
//!
//! Registers built-in shader modules into a `ShaderLibrary` so user `.wesl`
//! materials and PBR extensions can `import zengy::pbr::surface;` etc. without
//! external files on disk.

const std = @import("std");
const shaders = @import("shaders.zig");

/// Camera uniform declarations (`zengy::core::camera`).
pub const CORE_CAMERA_WESL =
    \\struct ZengyCamera {
    \\    view_proj: mat4x4<f32>,
    \\    prev_view_proj: mat4x4<f32>,
    \\    world_pos: vec4<f32>,
    \\    forward: vec4<f32>,
    \\}
    \\
;

/// Model transform declarations and helpers (`zengy::core::transform`).
pub const CORE_TRANSFORM_WESL =
    \\struct ZengyModelTransform {
    \\    model: mat4x4<f32>,
    \\    prev_model: mat4x4<f32>,
    \\    normal_matrix: mat4x4<f32>,
    \\}
    \\fn zengy_transform_point(m: mat4x4<f32>, p: vec3<f32>) -> vec4<f32> {
    \\    return m * vec4<f32>(p, 1.0);
    \\}
    \\fn zengy_transform_normal(normal_mat: mat4x4<f32>, n: vec3<f32>) -> vec3<f32> {
    \\    return normalize((normal_mat * vec4<f32>(n, 0.0)).xyz);
    \\}
    \\
;

/// Frame timing uniform declarations (`zengy::core::time`).
pub const CORE_TIME_WESL =
    \\struct ZengyTime {
    \\    elapsed: f32,
    \\    prev_elapsed: f32,
    \\    delta: f32,
    \\    frame_index: u32,
    \\}
    \\
;

/// GPU instancing payload declarations and helpers (`zengy::core::instances`).
pub const CORE_INSTANCES_WESL =
    \\struct ZengyInstanceData {
    \\    model: mat4x4<f32>,
    \\    prev_model: mat4x4<f32>,
    \\    normal_matrix: mat4x4<f32>,
    \\    color_tint: vec4<f32>,
    \\    custom_data: vec4<u32>,
    \\}
    \\fn zengy_instance_world_pos(inst: ZengyInstanceData, local_pos: vec3<f32>) -> vec4<f32> {
    \\    return inst.model * vec4<f32>(local_pos, 1.0);
    \\}
    \\
;

/// Procedural hash and value/FBM noise helpers (`zengy::math::noise`).
pub const MATH_NOISE_WESL =
    \\fn zengy_hash12(p: vec2<f32>) -> f32 {
    \\    var p3 = fract(vec3<f32>(p.xyx) * 0.1031);
    \\    p3 += dot(p3, p3.yzx + vec3<f32>(33.33));
    \\    return fract((p3.x + p3.y) * p3.z);
    \\}
    \\fn zengy_hash22(p: vec2<f32>) -> vec2<f32> {
    \\    var p3 = fract(vec3<f32>(p.xyx) * vec3<f32>(0.1031, 0.1030, 0.0973));
    \\    p3 += dot(p3, p3.yzx + vec3<f32>(33.33));
    \\    return fract((p3.xx + p3.yz) * p3.zy);
    \\}
    \\fn zengy_value_noise2d(p: vec2<f32>) -> f32 {
    \\    let i = floor(p);
    \\    let f = fract(p);
    \\    let u = f * f * (vec2<f32>(3.0) - 2.0 * f);
    \\    let a = zengy_hash12(i + vec2<f32>(0.0, 0.0));
    \\    let b = zengy_hash12(i + vec2<f32>(1.0, 0.0));
    \\    let c = zengy_hash12(i + vec2<f32>(0.0, 1.0));
    \\    let d = zengy_hash12(i + vec2<f32>(1.0, 1.0));
    \\    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
    \\}
    \\fn zengy_fbm2d(p_in: vec2<f32>) -> f32 {
    \\    var value = 0.0;
    \\    var amp = 0.5;
    \\    var p = p_in;
    \\    for (var i = 0; i < 4; i = i + 1) {
    \\        value += amp * zengy_value_noise2d(p);
    \\        p = p * 2.02 + vec2<f32>(17.1, 31.7);
    \\        amp *= 0.5;
    \\    }
    \\    return value;
    \\}
    \\
;

/// Color space conversion and luminance helpers (`zengy::math::color`).
pub const MATH_COLOR_WESL =
    \\fn zengy_srgb_to_linear(c: vec3<f32>) -> vec3<f32> {
    \\    let lo = c / 12.92;
    \\    let hi = pow((c + vec3<f32>(0.055)) / 1.055, vec3<f32>(2.4));
    \\    return select(hi, lo, c <= vec3<f32>(0.04045));
    \\}
    \\fn zengy_linear_to_srgb(c: vec3<f32>) -> vec3<f32> {
    \\    let lo = c * 12.92;
    \\    let hi = 1.055 * pow(max(c, vec3<f32>(0.0)), vec3<f32>(1.0 / 2.4)) - vec3<f32>(0.055);
    \\    return select(hi, lo, c <= vec3<f32>(0.0031308));
    \\}
    \\fn zengy_luminance(rgb: vec3<f32>) -> f32 {
    \\    return dot(rgb, vec3<f32>(0.2126, 0.7152, 0.0722));
    \\}
    \\
;

/// Quasi-Monte Carlo and tangent-frame sampling helpers (`zengy::math::sampling`).
pub const MATH_SAMPLING_WESL =
    \\fn zengy_radical_inverse_vdc(bits_in: u32) -> f32 {
    \\    var bits = (bits_in << 16u) | (bits_in >> 16u);
    \\    bits = ((bits & 0x55555555u) << 1u) | ((bits & 0xAAAAAAAAu) >> 1u);
    \\    bits = ((bits & 0x33333333u) << 2u) | ((bits & 0xCCCCCCCCu) >> 2u);
    \\    bits = ((bits & 0x0F0F0F0Fu) << 4u) | ((bits & 0xF0F0F0F0u) >> 4u);
    \\    bits = ((bits & 0x00FF00FFu) << 8u) | ((bits & 0xFF00FF00u) >> 8u);
    \\    return f32(bits) * 2.3283064365386963e-10;
    \\}
    \\fn zengy_hammersley_2d(i: u32, count: u32) -> vec2<f32> {
    \\    return vec2<f32>(f32(i) / max(f32(count), 1.0), zengy_radical_inverse_vdc(i));
    \\}
    \\fn zengy_tangent_to_world(local_dir: vec3<f32>, n: vec3<f32>) -> vec3<f32> {
    \\    let up = select(vec3<f32>(1.0, 0.0, 0.0), vec3<f32>(0.0, 0.0, 1.0), abs(n.z) < 0.999);
    \\    let tangent = normalize(cross(up, n));
    \\    let bitangent = cross(n, tangent);
    \\    return normalize(tangent * local_dir.x + bitangent * local_dir.y + n * local_dir.z);
    \\}
    \\
;

/// Standard mesh vertex input/output contracts (`zengy::mesh::vertex`).
pub const MESH_VERTEX_WESL =
    \\struct ZengyVertexInput {
    \\    position: vec3<f32>,
    \\    normal: vec3<f32>,
    \\    uv: vec2<f32>,
    \\    tangent: vec4<f32>,
    \\}
    \\struct ZengyVertexOutput {
    \\    clip_position: vec4<f32>,
    \\    world_position: vec3<f32>,
    \\    world_normal: vec3<f32>,
    \\    uv: vec2<f32>,
    \\}
    \\
;

/// Linear-blend skinning helpers (`zengy::mesh::skinning`).
pub const MESH_SKINNING_WESL =
    \\fn zengy_skin_matrix(joints: vec4<u32>, weights: vec4<f32>, j0: mat4x4<f32>, j1: mat4x4<f32>, j2: mat4x4<f32>, j3: mat4x4<f32>) -> mat4x4<f32> {
    \\    return j0 * weights.x + j1 * weights.y + j2 * weights.z + j3 * weights.w;
    \\}
    \\fn zengy_skin_position(skin_mat: mat4x4<f32>, local_pos: vec3<f32>) -> vec3<f32> {
    \\    return (skin_mat * vec4<f32>(local_pos, 1.0)).xyz;
    \\}
    \\fn zengy_skin_normal(skin_mat: mat4x4<f32>, local_normal: vec3<f32>) -> vec3<f32> {
    \\    return normalize((skin_mat * vec4<f32>(local_normal, 0.0)).xyz);
    \\}
    \\
;

/// Procedural vertex deformation helpers (`zengy::mesh::deformation`).
pub const MESH_DEFORMATION_WESL =
    \\fn zengy_wind_sway(local_pos: vec3<f32>, world_pos: vec3<f32>, time_s: f32, strength: f32) -> vec3<f32> {
    \\    let sway = sin(time_s * 2.1 + world_pos.x * 0.7 + world_pos.z * 0.5) * strength * max(local_pos.y, 0.0);
    \\    return local_pos + vec3<f32>(sway, 0.0, sway * 0.35);
    \\}
    \\fn zengy_wave_displace(local_pos: vec3<f32>, time_s: f32, amplitude: f32, freq: f32) -> vec3<f32> {
    \\    let h = sin(local_pos.x * freq + time_s * 1.7) * cos(local_pos.z * freq + time_s * 1.3) * amplitude;
    \\    return local_pos + vec3<f32>(0.0, h, 0.0);
    \\}
    \\
;

/// Canonical PBR surface descriptor (`zengy::pbr::surface`).
pub const PBR_SURFACE_WESL =
    \\struct ZengyPbrSurface {
    \\    base_color: vec4<f32>,
    \\    metallic: f32,
    \\    roughness: f32,
    \\    emissive: vec3<f32>,
    \\    normal: vec3<f32>,
    \\    ao: f32,
    \\}
    \\
;

/// Accurate GGX / height-correlated Smith / Schlick PBR BRDF math matching `brdf_math.zig` (`zengy::pbr::brdf`).
pub const PBR_BRDF_WESL =
    \\const ZENGY_PI: f32 = 3.14159265359;
    \\fn zengy_fresnel_schlick(cos_theta: f32, f0: vec3<f32>) -> vec3<f32> {
    \\    return f0 + (vec3<f32>(1.0) - f0) * pow(clamp(1.0 - cos_theta, 0.0, 1.0), 5.0);
    \\}
    \\fn zengy_fresnel_schlick_roughness(cos_theta: f32, f0: vec3<f32>, roughness: f32) -> vec3<f32> {
    \\    let max_f = max(vec3<f32>(1.0 - roughness), f0);
    \\    return f0 + (max_f - f0) * pow(clamp(1.0 - cos_theta, 0.0, 1.0), 5.0);
    \\}
    \\fn zengy_distribution_ggx(ndoth_in: f32, alpha2_in: f32) -> f32 {
    \\    let ndoth = clamp(ndoth_in, 0.0, 1.0);
    \\    let a = clamp(sqrt(max(alpha2_in, 0.0)), 0.045 * 0.045, 1.0);
    \\    let one_minus = 1.0 - ndoth * ndoth;
    \\    let k = a / max(one_minus + (ndoth * a) * (ndoth * a), 1e-12);
    \\    return min((k * k) / ZENGY_PI, 1e6);
    \\}
    \\fn zengy_smith_ggx_correlated(ndotv_in: f32, ndotl_in: f32, alpha2_in: f32) -> f32 {
    \\    let ndotv = clamp(ndotv_in, 0.0, 1.0);
    \\    let ndotl = clamp(ndotl_in, 0.0, 1.0);
    \\    let alpha2 = clamp(alpha2_in, 0.0, 1.0);
    \\    if (ndotv <= 0.0 || ndotl <= 0.0) {
    \\        return 0.0;
    \\    }
    \\    let lambda_v = ndotl * sqrt(max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    \\    let lambda_l = ndotv * sqrt(max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    \\    let denom = lambda_v + lambda_l;
    \\    if (denom <= 1e-8) {
    \\        return 0.0;
    \\    }
    \\    return clamp((2.0 * ndotv * ndotl) / denom, 0.0, 1.0);
    \\}
    \\fn zengy_visibility_ggx_correlated(ndotv_in: f32, ndotl_in: f32, alpha2_in: f32) -> f32 {
    \\    let ndotv = clamp(ndotv_in, 0.0, 1.0);
    \\    let ndotl = clamp(ndotl_in, 0.0, 1.0);
    \\    let alpha2 = clamp(alpha2_in, 0.0, 1.0);
    \\    if (ndotv <= 0.0 || ndotl <= 0.0) {
    \\        return 0.0;
    \\    }
    \\    let lambda_v = ndotl * sqrt(max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    \\    let lambda_l = ndotv * sqrt(max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    \\    return 0.5 / max(lambda_v + lambda_l, 1e-8);
    \\}
    \\fn zengy_eval_specular_brdf(ndotv: f32, ndotl: f32, ndoth: f32, vdoth: f32, f0: vec3<f32>, perceptual_roughness: f32) -> vec3<f32> {
    \\    let r = clamp(perceptual_roughness, 0.045, 1.0);
    \\    let alpha = r * r;
    \\    let alpha2 = alpha * alpha;
    \\    let d = zengy_distribution_ggx(ndoth, alpha2);
    \\    let vis = zengy_visibility_ggx_correlated(ndotv, ndotl, alpha2);
    \\    let f = zengy_fresnel_schlick(vdoth, f0);
    \\    return f * (d * vis);
    \\}
    \\
;

/// Shadow evaluation and bias helpers (`zengy::pbr::shadows`).
pub const PBR_SHADOWS_WESL =
    \\fn zengy_shadow_attenuation(shadow_depth: f32, frag_depth: f32, bias: f32) -> f32 {
    \\    return select(0.0, 1.0, (frag_depth - bias) <= shadow_depth);
    \\}
    \\fn zengy_shadow_bias_slope(ndotl: f32, base_bias: f32, slope_bias: f32) -> f32 {
    \\    let cos_theta = clamp(ndotl, 0.001, 1.0);
    \\    return base_bias + slope_bias * sqrt(max(1.0 - cos_theta * cos_theta, 0.0)) / cos_theta;
    \\}
    \\
;

/// Direct PBR lighting evaluation using `zengy::pbr::brdf` (`zengy::pbr::lighting`).
pub const PBR_LIGHTING_WESL =
    \\import zengy::pbr::surface;
    \\import zengy::pbr::brdf;
    \\import zengy::pbr::shadows;
    \\fn zengy_eval_direct_light(surf: ZengyPbrSurface, n: vec3<f32>, l: vec3<f32>, v: vec3<f32>, radiance: vec3<f32>) -> vec3<f32> {
    \\    let ndotl = max(dot(n, l), 0.0);
    \\    let ndotv = max(dot(n, v), 1e-4);
    \\    if (ndotl <= 0.0) {
    \\        return vec3<f32>(0.0);
    \\    }
    \\    let h = normalize(l + v);
    \\    let ndoth = max(dot(n, h), 0.0);
    \\    let vdoth = max(dot(v, h), 0.0);
    \\    let f0 = mix(vec3<f32>(0.04), surf.base_color.rgb, surf.metallic);
    \\    let spec = zengy_eval_specular_brdf(ndotv, ndotl, ndoth, vdoth, f0, surf.roughness);
    \\    let f = zengy_fresnel_schlick(vdoth, f0);
    \\    let kd = (vec3<f32>(1.0) - f) * (1.0 - surf.metallic);
    \\    let diff = kd * surf.base_color.rgb / ZENGY_PI;
    \\    return (diff + spec) * radiance * ndotl;
    \\}
    \\
;

/// Environment / IBL ambient lighting approximation (`zengy::pbr::environment`).
pub const PBR_ENVIRONMENT_WESL =
    \\import zengy::pbr::surface;
    \\import zengy::pbr::brdf;
    \\fn zengy_env_brdf_approx(f0: vec3<f32>, roughness: f32, ndotv: f32) -> vec3<f32> {
    \\    let c0 = vec4<f32>(-1.0, -0.0275, -0.572, 0.022);
    \\    let c1 = vec4<f32>(1.0, 0.0425, 1.04, -0.04);
    \\    let r = roughness * c0 + c1;
    \\    let a004 = min(r.x * r.x, exp2(-9.28 * ndotv)) * r.x + r.y;
    \\    let ab = vec2<f32>(-1.04, 1.04) * a004 + r.zw;
    \\    return f0 * ab.x + vec3<f32>(ab.y);
    \\}
    \\fn zengy_eval_ibl_ambient(surf: ZengyPbrSurface, ndotv: f32, irradiance: vec3<f32>, prefiltered_spec: vec3<f32>) -> vec3<f32> {
    \\    let f0 = mix(vec3<f32>(0.04), surf.base_color.rgb, surf.metallic);
    \\    let f = zengy_fresnel_schlick_roughness(ndotv, f0, surf.roughness);
    \\    let kd = (vec3<f32>(1.0) - f) * (1.0 - surf.metallic);
    \\    let diffuse = kd * surf.base_color.rgb * irradiance;
    \\    let specular = prefiltered_spec * zengy_env_brdf_approx(f0, surf.roughness, ndotv);
    \\    return (diffuse + specular) * surf.ao;
    \\}
    \\
;

/// Canonical extensible PBR material hooks (`zengy::pbr::hooks`).
pub const PBR_HOOKS_WESL =
    \\import zengy::core::time;
    \\import zengy::pbr::surface;
    \\@if(!CUSTOM_VERTEX_DEFORM)
    \\fn zengy_vertex_deform(local_pos: vec3<f32>, local_normal: vec3<f32>, uv: vec2<f32>) -> vec3<f32> {
    \\    return local_pos;
    \\}
    \\@if(!CUSTOM_SURFACE_MODIFY)
    \\fn zengy_surface_modify(surface: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>) -> ZengyPbrSurface {
    \\    return surface;
    \\}
    \\@if(!CUSTOM_ALPHA_COVERAGE)
    \\fn zengy_alpha_coverage(alpha: f32, world_pos: vec3<f32>, uv: vec2<f32>) -> bool {
    \\    return alpha >= 0.5;
    \\}
    \\@if(!CUSTOM_POST_LIGHTING)
    \\fn zengy_post_lighting(lit_color: vec3<f32>, world_pos: vec3<f32>, uv: vec2<f32>) -> vec3<f32> {
    \\    return lit_color;
    \\}
    \\fn zengy_pbr_vertex_hooked(local_pos: vec3<f32>, local_normal: vec3<f32>, uv: vec2<f32>) -> vec3<f32> {
    \\    return zengy_vertex_deform(local_pos, local_normal, uv);
    \\}
    \\fn zengy_pbr_surface_hooked(surface_in: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>) -> ZengyPbrSurface {
    \\    return zengy_surface_modify(surface_in, world_pos, uv);
    \\}
    \\
;

/// Prepass depth utilities (`zengy::prepass::depth`).
pub const PREPASS_DEPTH_WESL =
    \\fn zengy_linearize_depth(raw_depth: f32, near: f32, far: f32) -> f32 {
    \\    return (near * far) / max(far - raw_depth * (far - near), 0.0001);
    \\}
    \\
;

/// Prepass normal oct-encoding utilities (`zengy::prepass::normals`).
pub const PREPASS_NORMALS_WESL =
    \\fn zengy_oct_encode(n_in: vec3<f32>) -> vec2<f32> {
    \\    let n = n_in / (abs(n_in.x) + abs(n_in.y) + abs(n_in.z));
    \\    let wrap = (vec2<f32>(1.0) - abs(n.yx)) * select(vec2<f32>(-1.0), vec2<f32>(1.0), n.xy >= vec2<f32>(0.0));
    \\    let enc = select(wrap, n.xy, n.z >= 0.0);
    \\    return enc * 0.5 + vec2<f32>(0.5);
    \\}
    \\fn zengy_oct_decode(enc_in: vec2<f32>) -> vec3<f32> {
    \\    let f = enc_in * 2.0 - vec2<f32>(1.0);
    \\    var n = vec3<f32>(f.x, f.y, 1.0 - abs(f.x) - abs(f.y));
    \\    let t = clamp(-n.z, 0.0, 1.0);
    \\    n = vec3<f32>(n.x + select(t, -t, n.x >= 0.0), n.y + select(t, -t, n.y >= 0.0), n.z);
    \\    return normalize(n);
    \\}
    \\
;

/// Prepass screen-space motion vector helpers (`zengy::prepass::motion_vectors`).
pub const PREPASS_MOTION_VECTORS_WESL =
    \\fn zengy_motion_vector(clip_pos: vec4<f32>, prev_clip_pos: vec4<f32>) -> vec2<f32> {
    \\    let ndc = clip_pos.xy / max(abs(clip_pos.w), 1e-6);
    \\    let prev_ndc = prev_clip_pos.xy / max(abs(prev_clip_pos.w), 1e-6);
    \\    return (ndc - prev_ndc) * vec2<f32>(0.5, -0.5);
    \\}
    \\
;

/// Legacy scene prepass module (`zengy://prepass.wesl`) kept for backward compatibility.
pub const PREPASS_WESL: []const u8 =
    \\@group(2) @binding(18) var zengy_scene_color_tex: texture_2d<f32>;
    \\@group(2) @binding(46) var zengy_scene_color_samp: sampler;
    \\@group(2) @binding(19) var zengy_scene_depth_tex: texture_depth_2d;
    \\
    \\fn zengy_scene_color(uv: vec2<f32>) -> vec3<f32> {
    \\    // The lit pass stores a 2x capture. The presented view occupies the center half.
    \\    let mapped = (uv - vec2<f32>(0.5, 0.5)) / 2.0 + vec2<f32>(0.5, 0.5);
    \\    return textureSampleLevel(zengy_scene_color_tex, zengy_scene_color_samp, clamp(mapped, vec2<f32>(0.001), vec2<f32>(0.999)), 0.0).rgb;
    \\}
    \\
    \\fn zengy_scene_depth(frag_coord: vec4<f32>) -> f32 {
    \\    let dims = vec2<i32>(textureDimensions(zengy_scene_depth_tex, 0));
    \\    let px = clamp(vec2<i32>(frag_coord.xy), vec2<i32>(0), max(dims - vec2<i32>(1), vec2<i32>(0)));
    \\    return textureLoad(zengy_scene_depth_tex, px, 0);
    \\}
    \\
    \\fn zengy_linear_depth(raw_depth: f32, near: f32, far: f32) -> f32 {
    \\    return (near * far) / max(far - raw_depth * (far - near), 0.0001);
    \\}
    \\
    \\fn zengy_water_shore_foam(frag_coord: vec4<f32>, near: f32, far: f32, foam_dist: f32) -> f32 {
    \\    let bg_d = zengy_linear_depth(zengy_scene_depth(frag_coord), near, far);
    \\    let surf_d = zengy_linear_depth(frag_coord.z, near, far);
    \\    let diff = max(bg_d - surf_d, 0.0);
    \\    return 1.0 - smoothstep(0.0, max(foam_dist, 0.001), diff);
    \\}
    \\
;

/// Fullscreen triangle vertex helpers (`zengy::postprocess::fullscreen`).
pub const POSTPROCESS_FULLSCREEN_WESL =
    \\fn zengy_fullscreen_uv(vertex_index: u32) -> vec2<f32> {
    \\    let x = f32((vertex_index & 1u) << 1u);
    \\    let y = f32(vertex_index & 2u);
    \\    return vec2<f32>(x, y);
    \\}
    \\fn zengy_fullscreen_position(uv: vec2<f32>) -> vec4<f32> {
    \\    return vec4<f32>(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0, 0.0, 1.0);
    \\}
    \\
;

/// Postprocess filter sampling helpers (`zengy::postprocess::sampling`).
pub const POSTPROCESS_SAMPLING_WESL =
    \\fn zengy_downsample_box4(tex: texture_2d<f32>, samp: sampler, uv: vec2<f32>, texel_size: vec2<f32>) -> vec4<f32> {
    \\    let a = textureSample(tex, samp, uv + vec2<f32>(-texel_size.x, -texel_size.y));
    \\    let b = textureSample(tex, samp, uv + vec2<f32>( texel_size.x, -texel_size.y));
    \\    let c = textureSample(tex, samp, uv + vec2<f32>(-texel_size.x,  texel_size.y));
    \\    let d = textureSample(tex, samp, uv + vec2<f32>( texel_size.x,  texel_size.y));
    \\    return (a + b + c + d) * 0.25;
    \\}
    \\
;

/// Postprocess tonemapping and vignette helpers (`zengy::postprocess::color`).
pub const POSTPROCESS_COLOR_WESL =
    \\fn zengy_tonemap_reinhard(hdr: vec3<f32>) -> vec3<f32> {
    \\    return hdr / (vec3<f32>(1.0) + hdr);
    \\}
    \\fn zengy_tonemap_aces_fitted(x: vec3<f32>) -> vec3<f32> {
    \\    let a = 2.51;
    \\    let b = 0.03;
    \\    let c = 2.43;
    \\    let d = 0.59;
    \\    let e = 0.14;
    \\    return clamp((x * (a * x + b)) / (x * (c * x + d) + e), vec3<f32>(0.0), vec3<f32>(1.0));
    \\}
    \\fn zengy_vignette(uv: vec2<f32>, intensity: f32) -> f32 {
    \\    let d = uv - vec2<f32>(0.5);
    \\    return clamp(1.0 - dot(d, d) * intensity, 0.0, 1.0);
    \\}
    \\
;

/// Registers all canonical `zengy::...` WESL modules in `lib`.
pub fn registerBuiltinModules(lib: *shaders.ShaderLibrary) !void {
    // Core
    try lib.register("zengy://core/camera.wesl", CORE_CAMERA_WESL);
    try lib.register("zengy://core/transform.wesl", CORE_TRANSFORM_WESL);
    try lib.register("zengy://core/time.wesl", CORE_TIME_WESL);
    try lib.register("zengy://core/instances.wesl", CORE_INSTANCES_WESL);
    // Math
    try lib.register("zengy://math/noise.wesl", MATH_NOISE_WESL);
    try lib.register("zengy://math/color.wesl", MATH_COLOR_WESL);
    try lib.register("zengy://math/sampling.wesl", MATH_SAMPLING_WESL);
    // Mesh
    try lib.register("zengy://mesh/vertex.wesl", MESH_VERTEX_WESL);
    try lib.register("zengy://mesh/skinning.wesl", MESH_SKINNING_WESL);
    try lib.register("zengy://mesh/deformation.wesl", MESH_DEFORMATION_WESL);
    // PBR
    try lib.register("zengy://pbr/surface.wesl", PBR_SURFACE_WESL);
    try lib.register("zengy://pbr/brdf.wesl", PBR_BRDF_WESL);
    try lib.register("zengy://pbr/shadows.wesl", PBR_SHADOWS_WESL);
    try lib.register("zengy://pbr/lighting.wesl", PBR_LIGHTING_WESL);
    try lib.register("zengy://pbr/environment.wesl", PBR_ENVIRONMENT_WESL);
    try lib.register("zengy://pbr/hooks.wesl", PBR_HOOKS_WESL);
    // Prepass (+ legacy alias)
    try lib.register("zengy://prepass/depth.wesl", PREPASS_DEPTH_WESL);
    try lib.register("zengy://prepass/normals.wesl", PREPASS_NORMALS_WESL);
    try lib.register("zengy://prepass/motion_vectors.wesl", PREPASS_MOTION_VECTORS_WESL);
    try lib.register("zengy://prepass.wesl", PREPASS_WESL);
    // Postprocess
    try lib.register("zengy://postprocess/fullscreen.wesl", POSTPROCESS_FULLSCREEN_WESL);
    try lib.register("zengy://postprocess/sampling.wesl", POSTPROCESS_SAMPLING_WESL);
    try lib.register("zengy://postprocess/color.wesl", POSTPROCESS_COLOR_WESL);
}

test "builtin WESL library composes lighting and hooks with custom overrides" {
    var lib = shaders.ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();
    try registerBuiltinModules(&lib);

    try lib.register("game://dissolve.wesl",
        \\import zengy::pbr::lighting;
        \\import zengy::pbr::hooks;
        \\@if(CUSTOM_ALPHA_COVERAGE)
        \\fn zengy_alpha_coverage(alpha: f32, world_pos: vec3<f32>, uv: vec2<f32>) -> bool {
        \\    return (uv.x + uv.y) * 0.5 >= 0.5;
        \\}
        \\
    );

    var composed = try shaders.composeWithFeatures(
        std.testing.allocator,
        "game://dissolve.wesl",
        lib.asResolver(),
        .{ .flags = &.{"CUSTOM_ALPHA_COVERAGE"} },
    );
    defer composed.deinit();

    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_eval_direct_light") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_smith_ggx_correlated") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_pbr_vertex_hooked") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_pbr_surface_hooked") != null);
    try std.testing.expect(std.mem.count(u8, composed.source, "fn zengy_alpha_coverage") == 1);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "(uv.x + uv.y) * 0.5 >= 0.5") != null);
}

test "builtin WESL library composes all hierarchy modules cleanly" {
    var lib = shaders.ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();
    try registerBuiltinModules(&lib);

    const uris = [_][]const u8{
        "zengy://core/camera.wesl",
        "zengy://core/transform.wesl",
        "zengy://core/time.wesl",
        "zengy://core/instances.wesl",
        "zengy://math/noise.wesl",
        "zengy://math/color.wesl",
        "zengy://math/sampling.wesl",
        "zengy://mesh/vertex.wesl",
        "zengy://mesh/skinning.wesl",
        "zengy://mesh/deformation.wesl",
        "zengy://pbr/surface.wesl",
        "zengy://pbr/brdf.wesl",
        "zengy://pbr/shadows.wesl",
        "zengy://pbr/lighting.wesl",
        "zengy://pbr/environment.wesl",
        "zengy://pbr/hooks.wesl",
        "zengy://prepass/depth.wesl",
        "zengy://prepass/normals.wesl",
        "zengy://prepass/motion_vectors.wesl",
        "zengy://prepass.wesl",
        "zengy://postprocess/fullscreen.wesl",
        "zengy://postprocess/sampling.wesl",
        "zengy://postprocess/color.wesl",
    };

    for (uris) |uri| {
        var composed = try shaders.compose(std.testing.allocator, uri, lib.asResolver());
        defer composed.deinit();
        try std.testing.expect(composed.source.len > 0);
    }
}

test "P0-03 canonical ZengyPbrSurface and hook signatures" {
    var lib = shaders.ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();
    try registerBuiltinModules(&lib);

    var composed = try shaders.compose(std.testing.allocator, "zengy://pbr/hooks.wesl", lib.asResolver());
    defer composed.deinit();

    // Canonical ZengyPbrSurface fields
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "base_color: vec4<f32>,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "metallic: f32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "roughness: f32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "emissive: vec3<f32>,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "normal: vec3<f32>,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "ao: f32,") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "reflectance:") == null);

    // Canonical hook signatures
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_vertex_deform(local_pos: vec3<f32>, local_normal: vec3<f32>, uv: vec2<f32>) -> vec3<f32>") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_surface_modify(surface: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>) -> ZengyPbrSurface") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_alpha_coverage(alpha: f32, world_pos: vec3<f32>, uv: vec2<f32>) -> bool") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_post_lighting(lit_color: vec3<f32>, world_pos: vec3<f32>, uv: vec2<f32>) -> vec3<f32>") != null);
}

test "zengy::pbr::brdf exposes numerically stable zengy_distribution_ggx" {
    var lib = shaders.ShaderLibrary.init(std.testing.allocator);
    defer lib.deinit();
    try registerBuiltinModules(&lib);

    var composed = try shaders.compose(std.testing.allocator, "zengy://pbr/brdf.wesl", lib.asResolver());
    defer composed.deinit();

    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_distribution_ggx(ndoth_in: f32, alpha2_in: f32) -> f32") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "let one_minus = 1.0 - ndoth * ndoth;") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "return min((k * k) / ZENGY_PI, 1e6);") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "zengy_distribution_ggx(ndoth, alpha2)") != null);
}
