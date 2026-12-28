//! Internal WGSL source composition for shader stages that share PBR helpers.

const std = @import("std");

/// Shared WGSL declarations prepended to the base and screen-transport PBR fragment shaders.
pub const common_prefix =
    \\// Shared PBR helpers. Keep names prefixed to avoid colliding with stage-local functions.
    \\fn zengyPerceptualRoughness(value: f32) -> f32 {
    \\    return clamp(value, 0.045, 1.0);
    \\}
    \\fn zengyDistributionGGX(ndoth_in: f32, roughness_in: f32) -> f32 {
    \\    let ndoth = clamp(ndoth_in, 0.0, 1.0);
    \\    let r = zengyPerceptualRoughness(roughness_in);
    \\    let a = r * r;
    \\    let one_minus = 1.0 - ndoth * ndoth;
    \\    let denom = one_minus + (ndoth * a) * (ndoth * a);
    \\    let k = a / max(denom, 1e-12);
    \\    return min((k * k) / 3.14159265, 1e6);
    \\}
    \\fn zengyGeometrySmithGGXCorrelated(ndotv_in: f32, ndotl_in: f32, roughness_in: f32) -> f32 {
    \\    let ndotv = clamp(ndotv_in, 0.0, 1.0);
    \\    let ndotl = clamp(ndotl_in, 0.0, 1.0);
    \\    let roughness = zengyPerceptualRoughness(roughness_in);
    \\    let alpha = roughness * roughness;
    \\    let alpha2 = alpha * alpha;
    \\    if (ndotv <= 0.0 || ndotl <= 0.0) { return 0.0; }
    \\    let lambda_v = ndotl * sqrt(max(ndotv * ndotv * (1.0 - alpha2) + alpha2, 0.0));
    \\    let lambda_l = ndotv * sqrt(max(ndotl * ndotl * (1.0 - alpha2) + alpha2, 0.0));
    \\    return clamp((2.0 * ndotv * ndotl) / max(lambda_v + lambda_l, 1e-8), 0.0, 1.0);
    \\}
    \\fn zengyLocalShadowBias(bias_param: f32, slope_in: f32, is_point: bool) -> f32 {
    \\    let b = max(bias_param, 0.0);
    \\    let slope = clamp(slope_in, 0.0, 1.0);
    \\    let scale = b / 0.02;
    \\    let base = select(0.0012, 0.0015, is_point);
    \\    let slope_k = select(0.004, 0.0045, is_point);
    \\    return scale * (base + slope * slope_k);
    \\}
    \\fn zengyDistanceAttenuation(dist: f32, range_in: f32, radius: f32) -> f32 {
    \\    let range = max(range_in, 0.001);
    \\    if (dist >= range) { return 0.0; }
    \\    let ratio = dist / range;
    \\    let r2 = ratio * ratio;
    \\    let window = clamp(1.0 - r2 * r2, 0.0, 1.0);
    \\    let r_eff = max(radius, 0.01);
    \\    return 0.5 * (window * window) / max(dist * dist, r_eff * r_eff);
    \\}
    \\fn zengyCombineDiffuseAo(mat_ao: f32, ssao: f32) -> f32 {
    \\    return clamp(min(mat_ao, ssao), 0.0, 1.0);
    \\}
    \\fn zengySpecularOcclusion(ndotv: f32, ao: f32, roughness: f32) -> f32 {
    \\    let base = max(ndotv + ao, 0.0001);
    \\    return clamp(pow(base, exp2(-16.0 * roughness - 1.0)) - 1.0 + ao, 0.0, 1.0);
    \\}
    \\fn zengyDistributionAniso(n: vec3<f32>, t: vec3<f32>, b: vec3<f32>, h: vec3<f32>, roughness_in: f32, anisotropy_in: f32) -> f32 {
    \\    let anisotropy = clamp(anisotropy_in, -1.0, 1.0);
    \\    if (anisotropy == 0.0) {
    \\        return zengyDistributionGGX(max(dot(n, h), 0.0), roughness_in);
    \\    }
    \\    let roughness = zengyPerceptualRoughness(roughness_in);
    \\    let alpha = roughness * roughness;
    \\    let at = max(alpha * (1.0 + anisotropy), 0.001);
    \\    let ab = max(alpha * (1.0 - anisotropy), 0.001);
    \\    let tdh = dot(t, h) / at;
    \\    let bdh = dot(b, h) / ab;
    \\    let ndh = dot(n, h);
    \\    let denom = tdh * tdh + bdh * bdh + ndh * ndh;
    \\    return min(1.0 / max(3.14159265 * at * ab * denom * denom, 1e-12), 1e6);
    \\}
    \\fn zengyAnisotropicReflection(n: vec3<f32>, v: vec3<f32>, t: vec3<f32>, b: vec3<f32>, anisotropy_in: f32) -> vec3<f32> {
    \\    let anisotropy = clamp(anisotropy_in, -1.0, 1.0);
    \\    if (anisotropy == 0.0) {
    \\        return reflect(-v, n);
    \\    }
    \\    // Filament bent reflection: positive anisotropy stretches along the bitangent.
    \\    let axis = select(t, b, anisotropy >= 0.0);
    \\    let anisotropic_tangent = cross(axis, v);
    \\    if (dot(anisotropic_tangent, anisotropic_tangent) < 1e-8) {
    \\        return reflect(-v, n);
    \\    }
    \\    var anisotropic_normal = cross(normalize(anisotropic_tangent), axis);
    \\    if (dot(anisotropic_normal, anisotropic_normal) < 1e-8) {
    \\        return reflect(-v, n);
    \\    }
    \\    anisotropic_normal = normalize(anisotropic_normal);
    \\    if (dot(anisotropic_normal, n) < 0.0) {
    \\        anisotropic_normal = -anisotropic_normal;
    \\    }
    \\    let bent = n * (1.0 - anisotropy) + anisotropic_normal * anisotropy;
    \\    if (dot(bent, bent) < 1e-8) {
    \\        return reflect(-v, n);
    \\    }
    \\    return reflect(-v, normalize(bent));
    \\}
    \\fn zengyRefract(incident: vec3<f32>, normal: vec3<f32>, eta: f32) -> vec3<f32> {
    \\    let cosi = clamp(dot(-incident, normal), -1.0, 1.0);
    \\    let k = 1.0 - eta * eta * (1.0 - cosi * cosi);
    \\    if (k < 0.0) {
    \\        return reflect(incident, normal);
    \\    }
    \\    return normalize(eta * incident + (eta * cosi - sqrt(k)) * normal);
    \\}
;

/// Allocates a WGSL module source with `common` placed before the stage-specific `body`.
pub fn compose(allocator: std.mem.Allocator, common: []const u8, body: []const u8) ![]u8 {
    return std.mem.concat(allocator, u8, &.{ common, "\n", body });
}

/// Explicit WGSL anchor comment required in base vertex shaders for vertex deformation hook injection.
pub const hook_anchor_vertex_deform = "// @zengy:hook vertex_deform";
/// Explicit WGSL anchor comment required in base PBR fragment shaders for alpha/surface hook injection.
pub const hook_anchor_surface_modify = "// @zengy:hook surface_modify";
/// Explicit WGSL anchor comment required in base PBR fragment shaders for post-lighting hook injection.
pub const hook_anchor_post_lighting = "// @zengy:hook post_lighting";

/// Default `ZengyPbrSurface` struct injected for hook-only `ExtendedMaterial` fragment shaders
/// when the user shader does not already declare it (e.g. via `import zengy::pbr::surface`).
pub const default_pbr_surface_struct =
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

/// Returns `true` when `src` defines `zengy_vertex_deform` without providing a full `@vertex` entry point.
pub fn isHookOnlyVertexShader(src: []const u8) bool {
    return std.mem.indexOf(u8, src, "zengy_vertex_deform") != null and
        std.mem.indexOf(u8, src, "@vertex") == null;
}

/// Returns `true` when `src` defines one or more PBR fragment hooks (`zengy_surface_modify`,
/// `zengy_alpha_coverage`, or `zengy_post_lighting`) without providing a full `@fragment` entry point.
pub fn isHookOnlyFragmentShader(src: []const u8) bool {
    if (std.mem.indexOf(u8, src, "@fragment") != null) return false;
    return std.mem.indexOf(u8, src, "zengy_surface_modify") != null or
        std.mem.indexOf(u8, src, "zengy_alpha_coverage") != null or
        std.mem.indexOf(u8, src, "zengy_post_lighting") != null;
}

/// Composes a hook-only `ExtendedMaterial` vertex shader (`fn zengy_vertex_deform`) into a
/// production vertex shader (`pbr_vs.wgsl`, `pbr_skinned_vs.wgsl`, `shadow_vs.wgsl`, or
/// `shadow_skinned_vs.wgsl`) at the explicit `// @zengy:hook vertex_deform` marker.
/// Returns `error.MissingHookAnchor` if the marker or expected stage variables are absent.
pub fn composeExtendedPbrVertex(
    allocator: std.mem.Allocator,
    base_vs_wgsl: []const u8,
    user_hooks_wgsl: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, user_hooks_wgsl);
    try out.appendSlice(allocator, "\n");

    const has_deform = std.mem.indexOf(u8, user_hooks_wgsl, "zengy_vertex_deform") != null;
    if (!has_deform) {
        try out.appendSlice(allocator, base_vs_wgsl);
        return out.toOwnedSlice(allocator);
    }

    const anchor_idx = std.mem.indexOf(u8, base_vs_wgsl, hook_anchor_vertex_deform) orelse
        return error.MissingHookAnchor;

    const call_line = if (std.mem.indexOf(u8, base_vs_wgsl, "in_pos_1") != null)
        "in_pos_1 = zengy_vertex_deform(in_pos_1, in_normal_1, in_uv_1);"
    else if (std.mem.indexOf(u8, base_vs_wgsl, "local_norm") != null)
        "local_pos = vec4<f32>(zengy_vertex_deform(local_pos.xyz, local_norm, in_uv), 1.0);"
    else if (std.mem.indexOf(u8, base_vs_wgsl, "skinned_pos") != null)
        "skinned_pos = zengy_vertex_deform(skinned_pos, in_normal, in_uv);"
    else
        return error.MissingHookAnchor;

    try out.appendSlice(allocator, base_vs_wgsl[0..anchor_idx]);
    try out.appendSlice(allocator, call_line);
    try out.appendSlice(allocator, base_vs_wgsl[anchor_idx + hook_anchor_vertex_deform.len ..]);
    return out.toOwnedSlice(allocator);
}

/// Composes a hook-only `ExtendedMaterial` fragment shader (`zengy_surface_modify`,
/// `zengy_alpha_coverage`, `zengy_post_lighting`) into a production PBR fragment shader
/// (`pbr_fs.wgsl` or `pbr_screen_fs.wgsl`) at the explicit `// @zengy:hook surface_modify` and
/// `// @zengy:hook post_lighting` markers.
/// Returns `error.MissingHookAnchor` if a required marker is absent.
pub fn composeExtendedPbrFragment(
    allocator: std.mem.Allocator,
    base_fs_wgsl: []const u8,
    user_hooks_wgsl: []const u8,
) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    if (std.mem.indexOf(u8, user_hooks_wgsl, "struct ZengyPbrSurface") == null) {
        try out.appendSlice(allocator, default_pbr_surface_struct);
    }
    try out.appendSlice(allocator, user_hooks_wgsl);
    try out.appendSlice(allocator, "\n");

    const has_alpha = std.mem.indexOf(u8, user_hooks_wgsl, "zengy_alpha_coverage") != null;
    const has_surface = std.mem.indexOf(u8, user_hooks_wgsl, "zengy_surface_modify") != null;
    const has_post = std.mem.indexOf(u8, user_hooks_wgsl, "zengy_post_lighting") != null;

    var cursor: usize = 0;

    if (has_alpha or has_surface) {
        const surf_idx = std.mem.indexOfPos(u8, base_fs_wgsl, cursor, hook_anchor_surface_modify) orelse
            return error.MissingHookAnchor;

        try out.appendSlice(allocator, base_fs_wgsl[cursor..surf_idx]);
        if (has_alpha) {
            try out.appendSlice(allocator, "if (!zengy_alpha_coverage(albedo_a.w, v_world_pos_1, v_uv_1)) { discard; }\n    ");
        }
        if (has_surface) {
            try out.appendSlice(allocator,
                \\var _zengy_surf = ZengyPbrSurface(albedo_a, metallic_10, roughness_18, emissive_rgb, N_22, 1.0);
                \\    _zengy_surf = zengy_surface_modify(_zengy_surf, v_world_pos_1, v_uv_1);
                \\    albedo_a = _zengy_surf.base_color;
                \\    metallic_10 = clamp(_zengy_surf.metallic, 0f, 1f);
                \\    roughness_18 = clamp(_zengy_surf.roughness, 0.045f, 1f);
                \\    emissive_rgb = _zengy_surf.emissive;
                \\    N_22 = normalize(_zengy_surf.normal);
                \\    _zengy_hook_ao = clamp(_zengy_surf.ao, 0.0, 1.0);
            );
        }
        cursor = surf_idx + hook_anchor_surface_modify.len;
    }

    if (has_post) {
        const post_idx = std.mem.indexOfPos(u8, base_fs_wgsl, cursor, hook_anchor_post_lighting) orelse
            return error.MissingHookAnchor;

        try out.appendSlice(allocator, base_fs_wgsl[cursor..post_idx]);
        try out.appendSlice(allocator, "color = zengy_post_lighting(color, v_world_pos_1, v_uv_1);");
        cursor = post_idx + hook_anchor_post_lighting.len;
    }

    try out.appendSlice(allocator, base_fs_wgsl[cursor..]);
    return out.toOwnedSlice(allocator);
}

test "WGSL composition places shared declarations before the shader body" {
    const source = try compose(std.testing.allocator, "fn shared() {}", "@fragment fn main() {}");
    defer std.testing.allocator.free(source);

    try std.testing.expectEqualStrings("fn shared() {}\n@fragment fn main() {}", source);
}

test "composeExtendedPbrVertex and Fragment require explicit hook anchors and inject canonical calls" {
    const vs_hook = "fn zengy_vertex_deform(local_pos: vec3<f32>, local_normal: vec3<f32>, uv: vec2<f32>) -> vec3<f32> { return local_pos + local_normal * 0.1; }";
    try std.testing.expect(isHookOnlyVertexShader(vs_hook));
    try std.testing.expect(!isHookOnlyVertexShader("@vertex fn main() {}"));

    const fake_vs =
        \\fn main_1() {}
        \\@vertex fn main() {
        \\    var in_pos_1 = vec3<f32>(0.0);
        \\    // @zengy:hook vertex_deform
        \\    main_1();
        \\}
    ;
    const composed_vs = try composeExtendedPbrVertex(std.testing.allocator, fake_vs, vs_hook);
    defer std.testing.allocator.free(composed_vs);
    try std.testing.expect(std.mem.indexOf(u8, composed_vs, "in_pos_1 = zengy_vertex_deform(in_pos_1, in_normal_1, in_uv_1);") != null);

    try std.testing.expectError(
        error.MissingHookAnchor,
        composeExtendedPbrVertex(std.testing.allocator, "@vertex fn main() {}", vs_hook),
    );

    const fs_hook =
        \\fn zengy_alpha_coverage(alpha: f32, world_pos: vec3<f32>, uv: vec2<f32>) -> bool { return alpha > 0.5; }
        \\fn zengy_surface_modify(surface: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>) -> ZengyPbrSurface { return surface; }
        \\fn zengy_post_lighting(lit_color: vec3<f32>, world_pos: vec3<f32>, uv: vec2<f32>) -> vec3<f32> { return lit_color; }
    ;
    try std.testing.expect(isHookOnlyFragmentShader(fs_hook));
    try std.testing.expect(!isHookOnlyFragmentShader("@fragment fn main() {}"));

    const fake_fs =
        \\fn main_1() {
        \\    var _zengy_hook_ao: f32 = 1.0;
        \\    // @zengy:hook surface_modify
        \\    F0_14 = mix(vec3(0.04), albedo_a.xyz, vec3(metallic_10));
        \\    // @zengy:hook post_lighting
        \\    frag_color = vec4<f32>(color * global_4.layer_info.z, albedo_a.w);
        \\    return;
        \\}
    ;
    const composed_fs = try composeExtendedPbrFragment(std.testing.allocator, fake_fs, fs_hook);
    defer std.testing.allocator.free(composed_fs);
    try std.testing.expect(std.mem.indexOf(u8, composed_fs, "struct ZengyPbrSurface") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed_fs, "zengy_alpha_coverage(albedo_a.w, v_world_pos_1, v_uv_1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed_fs, "zengy_surface_modify(_zengy_surf, v_world_pos_1, v_uv_1)") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed_fs, "_zengy_hook_ao = clamp(_zengy_surf.ao, 0.0, 1.0);") != null);
    try std.testing.expect(std.mem.indexOf(u8, composed_fs, "color = zengy_post_lighting(color, v_world_pos_1, v_uv_1);") != null);

    try std.testing.expectError(
        error.MissingHookAnchor,
        composeExtendedPbrFragment(std.testing.allocator, "fn main_1() {}", fs_hook),
    );
}

test "instanced vertex shader accepts deformation hooks" {
    const source = try composeExtendedPbrVertex(
        std.testing.allocator,
        "var local_pos = vec4<f32>(in_pos, 1.0);\nlet local_norm = in_normal;\n// @zengy:hook vertex_deform\nlet previous_clip = instance.prev_mvp * local_pos;",
        "fn zengy_vertex_deform(p: vec3<f32>, n: vec3<f32>, uv: vec2<f32>) -> vec3<f32> { return p; }",
    );
    defer std.testing.allocator.free(source);
    try std.testing.expect(std.mem.indexOf(u8, source, "local_pos = vec4<f32>(zengy_vertex_deform") != null);
    try std.testing.expect(std.mem.indexOf(u8, source, "instance.prev_mvp * local_pos") != null);
}
