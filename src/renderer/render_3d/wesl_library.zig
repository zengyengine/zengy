//! Canonical embedded WESL shader library (`zengy::core::*`, `zengy::pbr::*`).
//!
//! Registers built-in shader modules into a `ShaderLibrary` so user `.wesl`
//! materials and PBR extensions can `import zengy::pbr::surface;` etc. without
//! external files on disk.

const shaders = @import("shaders.zig");

pub const CORE_CAMERA_WESL =
    \\struct ZengyCamera {
    \\    view_proj: mat4x4<f32>,
    \\    prev_view_proj: mat4x4<f32>,
    \\    world_pos: vec4<f32>,
    \\    forward: vec4<f32>,
    \\}
    \\
;

pub const CORE_TRANSFORM_WESL =
    \\struct ZengyModelTransform {
    \\    model: mat4x4<f32>,
    \\    prev_model: mat4x4<f32>,
    \\    normal_matrix: mat4x4<f32>,
    \\}
    \\fn zengy_transform_point(m: mat4x4<f32>, p: vec3<f32>) -> vec4<f32> {
    \\    return m * vec4<f32>(p, 1.0);
    \\}
    \\
;

pub const CORE_TIME_WESL =
    \\struct ZengyTime {
    \\    elapsed: f32,
    \\    prev_elapsed: f32,
    \\    delta: f32,
    \\    frame_index: u32,
    \\}
    \\
;

pub const PBR_SURFACE_WESL =
    \\struct ZengyPbrSurface {
    \\    base_color: vec4<f32>,
    \\    emissive: vec3<f32>,
    \\    metallic: f32,
    \\    roughness: f32,
    \\    reflectance: f32,
    \\    ao: f32,
    \\    world_normal: vec3<f32>,
    \\    alpha_cutoff: f32,
    \\}
    \\
;

pub const PBR_BRDF_WESL =
    \\fn zengy_fresnel_schlick(cos_theta: f32, f0: vec3<f32>) -> vec3<f32> {
    \\    return f0 + (vec3<f32>(1.0) - f0) * pow(clamp(1.0 - cos_theta, 0.0, 1.0), 5.0);
    \\}
    \\
;

pub const PBR_SHADOWS_WESL =
    \\fn zengy_shadow_attenuation(shadow_depth: f32, frag_depth: f32, bias: f32) -> f32 {
    \\    return select(0.0, 1.0, (frag_depth - bias) <= shadow_depth);
    \\}
    \\
;

pub const PBR_LIGHTING_WESL =
    \\import zengy::pbr::surface;
    \\import zengy::pbr::brdf;
    \\import zengy::pbr::shadows;
    \\fn zengy_eval_direct_light(surf: ZengyPbrSurface, n: vec3<f32>, l: vec3<f32>, v: vec3<f32>, radiance: vec3<f32>) -> vec3<f32> {
    \\    let ndotl = max(dot(n, l), 0.0);
    \\    let f0 = mix(vec3<f32>(0.04 * surf.reflectance), surf.base_color.rgb, surf.metallic);
    \\    let h = normalize(l + v);
    \\    let f = zengy_fresnel_schlick(max(dot(h, v), 0.0), f0);
    \\    let kd = (vec3<f32>(1.0) - f) * (1.0 - surf.metallic);
    \\    return (kd * surf.base_color.rgb / 3.14159265 + f * 0.25) * radiance * ndotl;
    \\}
    \\
;

pub const PBR_HOOKS_WESL =
    \\import zengy::core::time;
    \\import zengy::pbr::surface;
    \\@if(!CUSTOM_VERTEX_DEFORM)
    \\fn zengy_vertex_deform(local_pos: vec3<f32>, local_normal: vec3<f32>, world_pos: vec3<f32>, uv: vec2<f32>, time_s: f32) -> vec3<f32> {
    \\    return local_pos;
    \\}
    \\@if(!CUSTOM_SURFACE_MODIFY)
    \\fn zengy_surface_modify(surf: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>, time_s: f32) -> ZengyPbrSurface {
    \\    return surf;
    \\}
    \\@if(!CUSTOM_ALPHA_COVERAGE)
    \\fn zengy_alpha_coverage(alpha: f32, cutoff: f32, world_pos: vec3<f32>, uv: vec2<f32>, time_s: f32) -> f32 {
    \\    return alpha - cutoff;
    \\}
    \\@if(!CUSTOM_POST_LIGHTING)
    \\fn zengy_post_lighting(lit_rgb: vec3<f32>, surf: ZengyPbrSurface, uv: vec2<f32>, time_s: f32) -> vec3<f32> {
    \\    return lit_rgb + surf.emissive;
    \\}
    \\
;

pub const PREPASS_WESL: []const u8 =
    \\@group(2) @binding(18) var zengy_scene_color_tex: texture_2d<f32>;
    \\@group(2) @binding(46) var zengy_scene_color_samp: sampler;
    \\@group(2) @binding(19) var zengy_scene_depth_tex: texture_depth_2d;
    \\
    \\fn zengy_scene_color(uv: vec2<f32>) -> vec3<f32> {
    \\    return textureSampleLevel(zengy_scene_color_tex, zengy_scene_color_samp, clamp(uv, vec2<f32>(0.001), vec2<f32>(0.999)), 0.0).rgb;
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

/// Registers all canonical `zengy::...` WESL modules in `lib`.
pub fn registerBuiltinModules(lib: *shaders.ShaderLibrary) !void {
    try lib.register("zengy://core/camera.wesl", CORE_CAMERA_WESL);
    try lib.register("zengy://core/transform.wesl", CORE_TRANSFORM_WESL);
    try lib.register("zengy://core/time.wesl", CORE_TIME_WESL);
    try lib.register("zengy://pbr/surface.wesl", PBR_SURFACE_WESL);
    try lib.register("zengy://pbr/brdf.wesl", PBR_BRDF_WESL);
    try lib.register("zengy://pbr/shadows.wesl", PBR_SHADOWS_WESL);
    try lib.register("zengy://pbr/lighting.wesl", PBR_LIGHTING_WESL);
    try lib.register("zengy://pbr/hooks.wesl", PBR_HOOKS_WESL);
    try lib.register("zengy://prepass.wesl", PREPASS_WESL);
}

test "builtin WESL library composes lighting and hooks with custom overrides" {
    var lib = shaders.ShaderLibrary.init(@import("std").testing.allocator);
    defer lib.deinit();
    try registerBuiltinModules(&lib);

    try lib.register("game://dissolve.wesl",
        \\import zengy::pbr::lighting;
        \\import zengy::pbr::hooks;
        \\@if(CUSTOM_ALPHA_COVERAGE)
        \\fn zengy_alpha_coverage(alpha: f32, cutoff: f32, world_pos: vec3<f32>, uv: vec2<f32>, time_s: f32) -> f32 {
        \\    return (uv.x + uv.y) * 0.5 - cutoff;
        \\}
        \\
    );

    var composed = try shaders.composeWithFeatures(
        @import("std").testing.allocator,
        "game://dissolve.wesl",
        lib.asResolver(),
        .{ .flags = &.{"CUSTOM_ALPHA_COVERAGE"} },
    );
    defer composed.deinit();

    const std = @import("std");
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "fn zengy_eval_direct_light") != null);
    try std.testing.expect(std.mem.count(u8, composed.source, "fn zengy_alpha_coverage") == 1);
    try std.testing.expect(std.mem.indexOf(u8, composed.source, "(uv.x + uv.y) * 0.5 - cutoff") != null);
}
