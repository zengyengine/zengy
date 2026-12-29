//! Uniform/storage block layouts and queue types of the PBR renderer.
//!
//! Every `extern struct` mirrors a std140/std430 block in the WGSL shaders field for field. All members are
//! vec4/mat4 (or arrays of them), so there is no implicit padding and the layouts match across languages.

const std = @import("std");
const render_3d = @import("render_3d");

const pbr = render_3d.pbr;
const materials = render_3d.materials;
const math3d = render_3d.math3d;

pub const SHADOW_W: u32 = 2048;
pub const SHADOW_H: u32 = 2048;
pub const BLOOM_MIPS: usize = 4;
pub const ENV_W: u32 = 128;
pub const ENV_H: u32 = 64;
pub const ENV_MIPS: u32 = 5;
pub const BRDF_LUT_SIZE: u32 = 128;
/// HDRI texels converted to half floats per frame while an environment rebuild is time-sliced.
pub const HDRI_PIXELS_PER_SLICE: usize = 1 << 18;

pub const PbrVertUniforms = extern struct {
    model: [16]f32,
    normal_matrix: [16]f32,
    mvp: [16]f32,
    prev_mvp: [16]f32,
    light_vp: [4][16]f32,
    /// x = normal-offset strength in shadow texels (0 = off).
    shadow_offset: [4]f32 = .{ 0, 0, 0, 0 },
    /// World-space size of one shadow texel for each cascade.
    cascade_texel: [4]f32 = .{ 0, 0, 0, 0 },
    /// xyz = direction to the sun.
    to_sun: [4]f32 = .{ 0, 1, 0, 0 },
    /// x = joint_offset into joint_matrices storage buffer, y = joint_count (0 = unskinned).
    skin_info: [4]u32 = .{ 0, 0, 0, 0 },
    /// Read only by `pbr_skinned_morph_vs.wgsl`: x = weight offset into the frame's morph weight buffer,
    /// y = weight count (0 = no morph), z/w = offset/count of the previous frame's weights (w = 0: none).
    /// The other vertex shaders declare the block without this trailing field.
    morph_info: [4]u32 = .{ 0, 0, 0, 0 },
};

/// Per-instance transform data consumed by the opaque instanced PBR vertex shader.
pub const PbrInstanceData = extern struct {
    model: [16]f32,
    normal_matrix: [16]f32,
    mvp: [16]f32,
    prev_mvp: [16]f32,
};

/// Uniforms for `volumetric_resolve.frag`; field order must match its std140 block.
pub const VolResolveParams = extern struct {
    inv_view_proj: [16]f32,
    prev_view_proj: [16]f32,
    cam_pos_max: [4]f32,
    size_blend: [4]f32,
};

pub const PbrFragUniforms = extern struct {
    camera_pos_fog: [4]f32,
    base_color: [4]f32,
    emissive_weight: [4]f32,
    mat_params: [4]f32,
    mat_flags: [4]f32,
    ambient_sky: [4]f32,
    fog_color_start: [4]f32,
    dir_light_dir: [4]f32,
    dir_light_col: [4]f32,
    point_pos: [4][4]f32,
    point_col: [4][4]f32,
    sky_zenith: [4]f32,
    sky_horizon: [4]f32,
    spot_pos: [2][4]f32,
    spot_dir: [2][4]f32,
    spot_col: [2][4]f32,
    sh_coeffs: [9][4]f32,
    camera_fwd_overlap: [4]f32,
    cascade_splits: [4]f32,
    cascade_depth_ranges: [4]f32,
    cascade_texel_world: [4]f32,
    cluster_factors: [4]f32,
    probe_volumetric: [4]f32,
    /// x = receiver layer mask, y = sun layer mask.
    layer_info: [4]f32,
    cascade_info: [4]f32,
    /// x transmission, y anisotropy, z specular factor, w height scale. Defaults keep the previous shading.
    surface_ext: [4]f32 = .{ 0, 0, 1, 0 },
    /// xy UV offset, zw UV scale. Defaults are identity.
    uv_offset_scale: [4]f32 = .{ 0, 0, 1, 1 },
    /// x UV rotation in radians. y is the texture-coordinate set. z is 1 when TEXCOORD_1 was uploaded.
    /// w is 1 when any rectangular light texture was copied into the feature atlas.
    uv_rotation: [4]f32 = .{ 0, 0, 0, 0 },
    /// x specular map, y height map, z any spot light texture, w any point light texture. Zero keeps the previous result.
    feature_flags: [4]f32 = .{ 0, 0, 0, 0 },
    /// xyz decal center, w decal alpha. w is 0 when no decal is in the frame.
    decal_center: [4]f32 = .{ 0, 0, 0, 0 },
    /// xyz decal half extents, w 1 when a decal is present.
    decal_extents: [4]f32 = .{ 0.5, 0.5, 0.5, 0 },
    /// x IOR. y is 1 when the lit pass bound the scene-color copy. z is glass thickness. w is the height step limit.
    /// Defaults keep the previous shading.
    surface_ior: [4]f32 = .{ 1.5, 0, 0, 8 },
    /// xyz specular color, w decal layer mask bits stored as the integer mask. White and all layers keep the previous result.
    specular_color: [4]f32 = .{ 1, 1, 1, @floatFromInt(pbr.ALL_LAYERS) },
    /// xyz decal RGB. White keeps the previous decal.
    decal_tint: [4]f32 = .{ 1, 1, 1, 1 },
    /// x transmission capture expand. 1 keeps a screen-sized copy. The presented view occupies the center.
    /// y is 1 when the specular-color map was copied into the feature atlas.
    /// z is 1 when the transmission map was copied. w is 1 when the anisotropy map was copied.
    transmission_view: [4]f32 = .{ 1, 0, 0, 0 },
    /// Per sampled map, two vec4s: offset.xy and scale.xy, then rotation, texCoord, 0, 0.
    /// Order: base, metallic-roughness, normal, occlusion, emissive, specular, specular-color,
    /// height, transmission, anisotropy. Defaults are identity.
    map_uv: [20][4]f32 = identity_map_uv,
    /// x is `anisotropyRotation` in radians. 0 keeps the mesh tangent frame.
    anisotropy_frame: [4]f32 = .{ 0, 0, 0, 0 },
};

/// Identity `map_uv` packing: each map keeps offset 0, scale 1, rotation 0, and texCoord 0.
pub const identity_map_uv: [20][4]f32 = blk: {
    var values: [20][4]f32 = @splat(.{ 0, 0, 0, 0 });
    for (0..10) |i| values[i * 2] = .{ 0, 0, 1, 1 };
    break :blk values;
};

/// Packs each sampled map's transform for the lit uniform. Base color uses the legacy material fields.
pub fn packMapUv(material: pbr.StandardMaterial) [20][4]f32 {
    const maps = [_]pbr.UvTransform{
        pbr.UvTransform.fromBase(material),
        material.metallic_roughness_uv,
        material.normal_uv,
        material.occlusion_uv,
        material.emissive_uv,
        material.specular_uv,
        material.specular_color_uv,
        material.height_uv,
        material.transmission_uv,
        material.anisotropy_uv,
    };
    var out = identity_map_uv;
    for (maps, 0..) |transform, i| {
        out[i * 2] = .{ transform.offset[0], transform.offset[1], transform.scale[0], transform.scale[1] };
        out[i * 2 + 1] = .{ transform.rotation, @floatFromInt(transform.tex_coord), 0, 0 };
    }
    return out;
}

pub const SsaoParams = extern struct {
    proj: [16]f32,
    inv_proj: [16]f32,
    params: [4]f32,
    sun_view_dir: [4]f32,
    contact_params: [4]f32,
    fade_range: [4]f32,
    ao_fade_range: [4]f32,
};

/// Uniforms for `ssao_blur.frag`; layout must match its std140 block.
pub const SsaoBlurParams = extern struct {
    depth_range: [4]f32,
};

/// Uniforms for `volumetric_fog.frag`; field order must match its std140 block.
pub const VolFogParams = extern struct {
    inv_view_proj: [16]f32,
    light_vp: [4][16]f32,
    cam_pos_density: [4]f32,
    sun_dir_int: [4]f32,
    sun_col_aniso: [4]f32,
    fog_col_scat: [4]f32,
    cascade_splits: [4]f32,
    cam_fwd_maxd: [4]f32,
    spot_pos_range: [4][4]f32,
    spot_dir_cos: [4][4]f32,
    spot_col_on: [4][4]f32,
    spot_shadow: [4][4]f32,
    point_pos: [4][4]f32,
    point_col: [4][4]f32,
    point_shadow: [4][4]f32,
    local_vp: [16][16]f32,
    local_rect: [16][4]f32,
    cascade_info: [4]f32,
    froxel_params: [4]f32,
    fog_extra: [4]f32,
};

/// Uniforms for `volumetric_composite.frag`; layout must match its std140 block.
pub const VolCompositeParams = extern struct {
    inv_view_proj: [16]f32,
    cam_pos: [4]f32,
    vol_size_dist: [4]f32,
    fog_color_density: [4]f32,
    fog_extra: [4]f32,
};

pub const GpuPointLight = extern struct {
    pos_range: [4]f32 = .{ 0, 0, 0, 1 },
    col_radius: [4]f32 = .{ 0, 0, 0, -1 },
    /// x = light source radius in metres, y = layer mask, z = specular scale.
    shadow_params: [4]f32 = .{ 0, @floatFromInt(pbr.ALL_LAYERS), 1, 0 },
};

pub const GpuSpotLight = extern struct {
    pos_range: [4]f32 = .{ 0, 0, 0, 1 },
    dir_cos_inner: [4]f32 = .{ 0, -1, 0, 0.9 },
    col_cos_outer: [4]f32 = .{ 0, 0, 0, 0.8 },
    /// x = shadow tile, y = depth bias, z = light source radius, w = layer mask.
    shadow_params: [4]f32 = .{ -1, 0.02, 0, @floatFromInt(pbr.ALL_LAYERS) },
};

pub const GpuRectLight = extern struct {
    pos_range: [4]f32 = .{ 0, 0, 0, 1 },
    dir_two: [4]f32 = .{ 0, 0, -1, 0 },
    right_hx: [4]f32 = .{ 1, 0, 0, 1 },
    up_hy: [4]f32 = .{ 0, 1, 0, 0.5 },
    col_pad: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const GpuReflectionProbe = extern struct {
    pos_int: [4]f32 = .{ 0, 0, 0, 0 },
    half_blend: [4]f32 = .{ 1, 1, 1, 1 },
    sky_box: [4]f32 = .{ 0, 0, 0, 1 },
    ground_pad: [4]f32 = .{ 0, 0, 0, 0 },
    environment_info: [4]f32 = .{ 0, 0, 0, 0 },
};

pub const ClusterLightsBuffer = extern struct {
    points: [256]GpuPointLight = @splat(.{}),
    spots: [256]GpuSpotLight = @splat(.{}),
    rects: [64]GpuRectLight = @splat(.{}),
    probes: [32]GpuReflectionProbe = @splat(.{}),
    gi: pbr.DynamicGiGrid = .{},
};

pub const LocalShadowBuffer = extern struct {
    shadow_vp: [16][16]f32 = @splat(math3d.Mat4.identity().m),
    atlas_rect: [16][4]f32 = @splat(.{ 0, 0, 0.25, 0.25 }),
    /// Per tile: x = tan(half fov), y = near, z = far of the tile's perspective projection.
    info: [16][4]f32 = @splat(.{ 1, 0.1, 1, 0 }),
};

pub const SkyUniforms = extern struct {
    inv_view_proj: [16]f32,
    sun_dir_size: [4]f32,
    sky_zenith_thick: [4]f32,
    sky_horizon_mode: [4]f32,
    ground_solid: [4]f32,
    sun_col_intensity: [4]f32,
    hdri_rotation: [4]f32,
};

pub const HistParams = extern struct {
    range_params: [4]f32,
    metering_params: [4]f32,
};

pub const AdaptParams = extern struct {
    ev_bounds: [4]f32,
    speed_dt: [4]f32,
    hist_range: [4]f32,
    physical_params: [4]f32,
};

pub const BloomParams = extern struct {
    p: [4]f32,
};

pub const PostFxParams = extern struct {
    bloom_tint_int: [4]f32,
    grade_params: [4]f32,
    grade_tint_look: [4]f32,
    vignette_params: [4]f32,
    vignette_extra: [4]f32,
    local_exposure: [4]f32,
};

/// Uniforms for `taa_resolve_fs.wgsl`.
pub const TaaParams = extern struct {
    dimensions_blend_history: [4]f32,
    /// x = current pre-exposure gain divided by the gain used to write the temporal history.
    history_exposure: [4]f32,
};

/// Parameters for the motion-vector integration pass.
pub const MotionBlurParams = extern struct {
    dimensions: [4]f32,
    motion: [4]f32,
    quality: [4]f32,
};

/// Parameters for the depth-aware lens blur pass.
pub const DepthOfFieldParams = extern struct {
    dimensions: [4]f32,
    lens: [4]f32,
    quality: [4]f32,
};

pub const DrawOrderEntry = struct {
    index: u32,
    depth: f32,
    blend: bool,
    double_sided: bool,
    batchable: bool = false,
    batch_key: u64 = 0,
    batch_len: u32 = 1,
    instance_offset: u32 = 0,
};

/// Opaque draws first (front to back, double-sided last so single-sided batches stay together);
/// transparent draws after them, back to front. Ties fall back to submission order, so the order is deterministic.
/// A NaN depth sorts as infinitely far.
pub fn drawOrderLess(_: void, a: DrawOrderEntry, b: DrawOrderEntry) bool {
    // A NaN depth (non-finite transform) sorts as infinitely far so the comparison stays a strict total order.
    const da = if (std.math.isNan(a.depth)) std.math.inf(f32) else a.depth;
    const db = if (std.math.isNan(b.depth)) std.math.inf(f32) else b.depth;
    if (a.blend != b.blend) return !a.blend;
    if (a.blend) {
        if (da != db) return da > db;
        return a.index < b.index;
    }
    if (a.batchable != b.batchable) return a.batchable;
    if (a.batchable and a.batch_key != b.batch_key) return a.batch_key < b.batch_key;
    if (a.double_sided != b.double_sided) return !a.double_sided;
    if (da != db) return da < db;
    return a.index < b.index;
}

pub const QueuedPbrDraw = struct {
    entity_key: u64,
    mesh_asset: u64,
    model_matrix: [16]f32,
    prev_model_matrix: [16]f32,
    mvp_matrix: [16]f32,
    /// True only when a matching object transform exists in the last successfully submitted frame.
    motion_history_valid: bool,
    material: pbr.StandardMaterial,
    material_handle: ?pbr.MaterialHandle = null,
    material_type_id: u64 = 0,
    spec_key_hash: u64 = 0,
    pipeline_state: materials.MaterialPipelineState = .{},
    custom_uniforms: ?[]const u8 = null,
    custom_vs_wgsl: ?[]const u8 = null,
    custom_fs_wgsl: ?[]const u8 = null,
    vertex_entry: []const u8 = "main",
    fragment_entry: []const u8 = "main",
    custom_bindings: []const materials.BindingDesc = &.{},
    custom_resources: []const materials.CustomResourceBinding = &.{},
    custom_prepass_vs_wgsl: ?[]const u8 = null,
    custom_prepass_fs_wgsl: ?[]const u8 = null,
    prepass_vertex_entry: []const u8 = "main",
    prepass_fragment_entry: []const u8 = "main",
    custom_shadow_vs_wgsl: ?[]const u8 = null,
    custom_shadow_fs_wgsl: ?[]const u8 = null,
    shadow_vertex_entry: []const u8 = "main",
    shadow_fragment_entry: []const u8 = "main",
    is_skinned: bool = false,
    sample_count: u8 = 1,
    vertex_layout_hash: u64 = 0,
    tint: [4]f32,
    layers: u32 = pbr.DEFAULT_LAYER,
    joint_matrices: ?[]const [16]f32 = null,
    /// Morph weights of this draw as `{ offset, count }` into the renderer's frame weight list (count 0 = none).
    morph_weights: [2]u32 = .{ 0, 0 },
};

pub const QueuedShadowCaster = struct {
    mesh_asset: u64,
    model_matrix: [16]f32,
    layers: u32 = pbr.DEFAULT_LAYER,
    material_type_id: u64 = 0,
    spec_key_hash: u64 = 0,
    pipeline_state: materials.MaterialPipelineState = .{},
    bounds_expansion: f32 = 0.0,
    custom_uniforms: ?[]const u8 = null,
    custom_shadow_vs_wgsl: ?[]const u8 = null,
    custom_shadow_fs_wgsl: ?[]const u8 = null,
    shadow_vertex_entry: []const u8 = "main",
    shadow_fragment_entry: []const u8 = "main",
    custom_bindings: []const materials.BindingDesc = &.{},
    custom_resources: []const materials.CustomResourceBinding = &.{},
    is_skinned: bool = false,
    joint_matrices: ?[]const [16]f32 = null,
};

/// Fragment uniforms for `shadow_mask.frag`; layout must match its std140 block.
pub const ShadowMaskParams = extern struct {
    base_color: [4]f32,
    params: [4]f32,
};

/// Which pass is consuming the queued material draws.
pub const ShadowDrawKind = enum {
    /// Directional cascade or local light tile: uses the light view-projection, includes shadow casters.
    light,
    /// Depth prepass for SSAO and contact shadows: uses the camera MVP, skips transparent materials.
    depth_prepass,
};

/// Uniforms for `froxel_integrate.frag`.
pub const FroxelIntegrateParams = extern struct { inv_view_proj: [16]f32, cam_max: [4]f32, dimensions: [4]f32 };

test "drawOrderLess is a strict total order when a draw depth is NaN" {
    const nan = std.math.nan(f32);
    var entries = [_]DrawOrderEntry{
        .{ .index = 0, .depth = 9.0, .blend = true, .double_sided = false },
        .{ .index = 1, .depth = nan, .blend = true, .double_sided = false },
        .{ .index = 2, .depth = 100.0, .blend = true, .double_sided = false },
        .{ .index = 3, .depth = 25.0, .blend = true, .double_sided = false },
        .{ .index = 4, .depth = 400.0, .blend = false, .double_sided = false },
        .{ .index = 5, .depth = nan, .blend = false, .double_sided = false },
        .{ .index = 6, .depth = 100.0, .blend = false, .double_sided = false },
    };
    // Distinct draws must compare in exactly one direction, or sorting is undefined.
    for (entries) |a| for (entries) |b| {
        if (a.index == b.index) continue;
        try std.testing.expect(drawOrderLess({}, a, b) != drawOrderLess({}, b, a));
    };
    std.mem.sortUnstable(DrawOrderEntry, &entries, {}, drawOrderLess);
    // NaN sorts as infinitely far: last among opaque (front to back), first among transparent (back to front).
    const expected = [_]u32{ 6, 4, 5, 1, 2, 3, 0 };
    for (expected, entries) |index, entry| try std.testing.expectEqual(index, entry.index);
}
