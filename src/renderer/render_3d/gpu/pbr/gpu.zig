//! GPU object graph of the PBR renderer: shader modules, bind group layouts, samplers, static textures,
//! persistent buffers and the pipelines of the main chain. Every object is registered in a tracker so that
//! `deinit` releases exactly what was created, in reverse order, even after a partial failure.
//!
//! Bind group conventions (they match `tools/wgpu/port_shaders.py`):
//! - fullscreen passes: group 0 = textures/samplers/buffers, group 1 = one dynamic uniform block
//! - lit pass: group 0 = material textures, 1 = vertex uniforms, 2 = frame resources, 3 = fragment uniforms
//! - depth-only passes: group 1 = vertex uniform (alpha-masked casters also use groups 2 and 3)

const std = @import("std");
const graphics = @import("graphics");
const render_3d = @import("render_3d");
const layout = @import("layout.zig");
const util = @import("util.zig");
const screen_transport = @import("screen_transport.zig");
const shader_source = @import("shader_source.zig");

const gpu = graphics.gpu;
const cluster = render_3d.cluster;
const materials = render_3d.materials;
const ibl = render_3d.ibl;

test "shared PBR WGSL source is composed before both shader variants" {
    inline for (.{ sh.pbr_fs, sh.pbr_screen_fs }) |body| {
        const source = try shader_source.compose(std.testing.allocator, shader_source.common_prefix, body);
        defer std.testing.allocator.free(source);
        try std.testing.expect(std.mem.startsWith(u8, source, shader_source.common_prefix));
        try std.testing.expect(std.mem.endsWith(u8, source, body));
        try std.testing.expect(std.mem.indexOf(u8, body, "var zengy_feature_maps: texture_2d<f32>") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(0u, mapUv(5u), true)") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(0u, mapUv(5u), true).a") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(1u, uv, true)") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(580u, mapUv(8u), true)") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(581u, mapUv(9u), true)") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "anisotropy_frame.x") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "map_uv") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleAtlas(2u, uv, false)") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "shaded * ext.z") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "dielectricSpecularScale()") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "decalProjectUv(") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "texel.rgb * global_4.decal_tint.xyz") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "transmission_view.x") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "pointLightTex(") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "spotLightTex(") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "rectLightTex(") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "spot_pos[0]") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "selectSampleUv") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "zengyDistributionAniso") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "zengyAnisotropicReflection") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "zengyBuildFrame") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "sampleTransmission") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "zengyRefract") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "surface_ior.x") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "zengy_scene_color_tex") != null);
        try std.testing.expect(std.mem.indexOf(u8, body, "0.15 * clamp(ext.y") == null);
        try std.testing.expect(std.mem.indexOf(u8, body, "let transmitted = global_4.ambient_sky.xyz") == null);
        const main_at = std.mem.indexOf(u8, body, "\nfn main(") orelse return error.MissingFragmentMain;
        const before_main = std.mem.trimEnd(u8, body[0..main_at], " \t\r");
        try std.testing.expect(std.mem.endsWith(u8, before_main, "@fragment"));
    }
}

fn blockOf(source: []const u8, header: []const u8) ![]const u8 {
    const start = std.mem.indexOf(u8, source, header) orelse return error.MissingBlock;
    const end = std.mem.indexOfPos(u8, source, start, "\n}\n") orelse return error.MissingBlock;
    return source[start .. end + 2];
}

fn expectBalanced(source: []const u8) !void {
    var depth = [3]i32{ 0, 0, 0 };
    var line_comment = false;
    for (source, 0..) |c, i| {
        if (line_comment) {
            if (c == '\n') line_comment = false;
            continue;
        }
        if (c == '/' and i + 1 < source.len and source[i + 1] == '/') {
            line_comment = true;
            continue;
        }
        switch (c) {
            '(' => depth[0] += 1,
            ')' => depth[0] -= 1,
            '{' => depth[1] += 1,
            '}' => depth[1] -= 1,
            '[' => depth[2] += 1,
            ']' => depth[2] -= 1,
            else => {},
        }
        for (depth) |d| try std.testing.expect(d >= 0);
    }
    try std.testing.expectEqual([3]i32{ 0, 0, 0 }, depth);
}

/// Returns `text` with CRLF line endings replaced by LF. Windows checkouts with `core.autocrlf` carry CRLF
/// into embedded shader text, and the layout checks below search for LF-delimited blocks.
fn lfText(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, allocator, text, "\r\n", "\n");
}

test "morph vertex shaders keep the skinned interface and morph before skinning" {
    // CPU-side checks only; the WGSL itself is compiled by the device when the first morph draw creates it.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pbr_vs = try lfText(a, sh.pbr_vs);
    const pbr_skinned_vs = try lfText(a, sh.pbr_skinned_vs);
    const pbr_skinned_morph_vs = try lfText(a, sh.pbr_skinned_morph_vs);
    const shadow_vs = try lfText(a, sh.shadow_vs);
    const shadow_skinned_vs = try lfText(a, sh.shadow_skinned_vs);
    const shadow_skinned_morph_vs = try lfText(a, sh.shadow_skinned_morph_vs);
    const pbr_instanced_vs = try lfText(a, sh.pbr_instanced_vs);

    try expectBalanced(pbr_skinned_morph_vs);
    try expectBalanced(shadow_skinned_morph_vs);

    // Same varyings as the skinned shader, so the morph pipelines pair with the unchanged PBR fragment shaders.
    try std.testing.expectEqualStrings(
        try blockOf(pbr_skinned_vs, "struct VertexOutput {"),
        try blockOf(pbr_skinned_morph_vs, "struct VertexOutput {"),
    );
    try std.testing.expectEqualStrings(
        try blockOf(shadow_skinned_vs, "struct VertexOutput {"),
        try blockOf(shadow_skinned_morph_vs, "struct VertexOutput {"),
    );
    // The uniform block extends the skinned one by the trailing `morph_info` that `layout.PbrVertUniforms` ends with.
    const base_uniforms = try blockOf(pbr_skinned_vs, "struct PbrVertUniforms {");
    const morph_uniforms = try blockOf(pbr_skinned_morph_vs, "struct PbrVertUniforms {");
    try std.testing.expect(std.mem.startsWith(u8, morph_uniforms, base_uniforms[0 .. base_uniforms.len - 2]));
    try std.testing.expect(std.mem.indexOf(u8, morph_uniforms, "morph_info: vec4<u32>") != null);
    try std.testing.expectEqual(@as(usize, 576), @offsetOf(layout.PbrVertUniforms, "morph_info"));
    try std.testing.expectEqual(@as(usize, 592), @sizeOf(layout.PbrVertUniforms));
    // The depth uniform block keeps the 80-byte skinned layout; skin_info.zw carry the morph weight range.
    inline for (.{ shadow_skinned_vs, shadow_skinned_morph_vs }) |src| {
        const block = try blockOf(src, "struct ShadowSkinnedUniforms {");
        try std.testing.expect(std.mem.indexOf(u8, block, "light_mvp: mat4x4<f32>,\n    skin_info: vec4<u32>,") != null);
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, block, ": "));
    }

    inline for (.{ pbr_skinned_morph_vs, shadow_skinned_morph_vs }) |src| {
        try std.testing.expect(std.mem.indexOf(u8, src, "@group(1) @binding(2)") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "@group(1) @binding(3)") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "var<storage, read> morph_deltas: array<vec4<f32>>;") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "var<storage, read> morph_weights: array<f32>;") != null);
        try std.testing.expect(std.mem.indexOf(u8, src, "@builtin(vertex_index) vertex_index: u32") != null);
    }
    // Displacements are added to the bind-pose attributes, then skinned.
    const lit_main = pbr_skinned_morph_vs[std.mem.indexOf(u8, pbr_skinned_morph_vs, "@vertex").?..];
    try std.testing.expect(std.mem.indexOf(u8, lit_main, "applyMorphTargets(vertex_index").? <
        std.mem.indexOf(u8, lit_main, "computeSkinMatrix(global.skin_info.x").?);
    try std.testing.expect(std.mem.indexOf(u8, lit_main, "skin_mat * vec4<f32>(morphed.position, 1.0)") != null);
    try std.testing.expect(std.mem.indexOf(u8, shadow_skinned_morph_vs, "skinPosition(morphPosition(vertex_index, in_pos)") != null);
    // The base shaders, used by every mesh without morph targets, do not reference the morph bindings.
    inline for (.{ pbr_vs, pbr_skinned_vs, shadow_vs, shadow_skinned_vs, pbr_instanced_vs }) |src| {
        try std.testing.expect(std.mem.indexOf(u8, src, "morph") == null);
    }
}

pub const hdr_format: gpu.TextureFormat = .rgba16_float;
pub const ao_format: gpu.TextureFormat = .rgba8_unorm;
pub const depth_format: gpu.TextureFormat = .depth32_float;

const sh = struct {
    const fullscreen_vs = @embedFile("../shaders/sky_vs.wgsl");
    const sky_fs = @embedFile("../shaders/sky_fs.wgsl");
    const pbr_vs = @embedFile("../shaders/pbr_vs.wgsl");
    const pbr_instanced_vs = @embedFile("../shaders/pbr_instanced_vs.wgsl");
    const pbr_skinned_vs = @embedFile("../shaders/pbr_skinned_vs.wgsl");
    const pbr_fs = @embedFile("../shaders/cascades.wgsl") ++ "\n" ++ @embedFile("../shaders/pbr_fs.wgsl");
    const shadow_vs = @embedFile("../shaders/shadow_vs.wgsl");
    const shadow_skinned_vs = @embedFile("../shaders/shadow_skinned_vs.wgsl");
    const pbr_skinned_morph_vs = @embedFile("../shaders/pbr_skinned_morph_vs.wgsl");
    const shadow_skinned_morph_vs = @embedFile("../shaders/shadow_skinned_morph_vs.wgsl");
    const shadow_fs = @embedFile("../shaders/shadow_fs.wgsl");
    const shadow_mask_fs = @embedFile("../shaders/shadow_mask_fs.wgsl");
    const ssao_fs = @embedFile("../shaders/ssao_fs.wgsl");
    const ssao_blur_fs = @embedFile("../shaders/ssao_blur_fs.wgsl");
    const bloom_down_fs = @embedFile("../shaders/bloom_downsample_fs.wgsl");
    const bloom_up_fs = @embedFile("../shaders/bloom_upsample_fs.wgsl");
    const postfx_fs = @embedFile("../shaders/postfx_fs.wgsl");
    const taa_resolve_fs = @embedFile("../shaders/taa_resolve_fs.wgsl");
    const motion_blur_fs = @embedFile("../shaders/motion_blur_fs.wgsl");
    const depth_of_field_fs = @embedFile("../shaders/depth_of_field_fs.wgsl");
    const pbr_screen_fs = @embedFile("../shaders/cascades.wgsl") ++ "\n" ++ @embedFile("../shaders/pbr_screen_fs.wgsl");
    const screen_transport_fs = @embedFile("../shaders/screen_transport_fs.wgsl");
    const screen_transport_composite_fs = @embedFile("../shaders/screen_transport_composite_fs.wgsl");
    const hiz_reduce_cs = @embedFile("../shaders/hiz_reduce_cs.wgsl");
    const volumetric_fog_fs = @embedFile("../shaders/volumetric_fog_fs.wgsl");
    const volumetric_resolve_fs = @embedFile("../shaders/volumetric_resolve_fs.wgsl");
    const volumetric_composite_fs = @embedFile("../shaders/volumetric_composite_fs.wgsl");
    const froxel_integrate_fs = @embedFile("../shaders/froxel_integrate_fs.wgsl");
    const exposure_hist_cs = @embedFile("../shaders/auto_exposure_hist_cs.wgsl");
    const exposure_adapt_cs = @embedFile("../shaders/auto_exposure_adapt_cs.wgsl");
};

const ltc_table = @embedFile("../shaders/ltc_fit.bin");

pub const TexKind = enum { float, unfilterable, depth };
pub const SampKind = enum { filtering, non_filtering, comparison };

/// Layout entry helpers keep the bind group declarations readable.
pub fn tex(binding: u32, kind: TexKind, stages: gpu.ShaderStages) gpu.BindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = stages, .kind = .{ .texture = .{ .sample_type = switch (kind) {
        .float => .float,
        .unfilterable => .unfilterable_float,
        .depth => .depth,
    } } } };
}

/// Sampled `texture_2d_array`. Custom bindings still use this shape.
pub fn texArray(binding: u32, stages: gpu.ShaderStages) gpu.BindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = stages, .kind = .{ .texture = .{ .sample_type = .float, .view_dimension = .d2_array } } };
}

pub fn samp(binding: u32, kind: SampKind, stages: gpu.ShaderStages) gpu.BindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = stages, .kind = .{ .sampler = .{ .type = switch (kind) {
        .filtering => .filtering,
        .non_filtering => .non_filtering,
        .comparison => .comparison,
    } } } };
}

pub fn ubo(binding: u32, size: u64, stages: gpu.ShaderStages) gpu.BindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = stages, .kind = .{ .buffer = .{ .type = .uniform, .has_dynamic_offset = true, .min_binding_size = size } } };
}

pub fn sbo(binding: u32, read_only: bool, stages: gpu.ShaderStages) gpu.BindGroupLayoutEntry {
    return .{ .binding = binding, .visibility = stages, .kind = .{ .buffer = .{ .type = if (read_only) .read_only_storage else .storage } } };
}

pub const frag: gpu.ShaderStages = .{ .fragment = true };
pub const vert: gpu.ShaderStages = .{ .vertex = true };
pub const comp: gpu.ShaderStages = .{ .compute = true };

const mesh_vertex_buffers = [_]gpu.VertexBufferLayout{.{ .stride = 32, .attributes = &.{
    .{ .format = .float32x3, .offset = 0, .shader_location = 0 },
    .{ .format = .float32x3, .offset = 12, .shader_location = 1 },
    .{ .format = .float32x2, .offset = 24, .shader_location = 2 },
} }};

const skinned_mesh_vertex_buffers = [_]gpu.VertexBufferLayout{
    mesh_vertex_buffers[0],
    .{ .stride = 32, .attributes = &.{
        .{ .format = .uint32x4, .offset = 0, .shader_location = 3 },
        .{ .format = .float32x4, .offset = 16, .shader_location = 4 },
    } },
};

const uv1_vertex_buffer = gpu.VertexBufferLayout{ .stride = 8, .attributes = &.{
    .{ .format = .float32x2, .offset = 0, .shader_location = 10 },
} };

/// Lit meshes bind UV0 in the 32-byte vertex and TEXCOORD_1 as a second buffer at location 10.
const lit_mesh_vertex_buffers = [_]gpu.VertexBufferLayout{ mesh_vertex_buffers[0], uv1_vertex_buffer };

const lit_skinned_mesh_vertex_buffers = [_]gpu.VertexBufferLayout{
    mesh_vertex_buffers[0],
    skinned_mesh_vertex_buffers[1],
    uv1_vertex_buffer,
};

/// One persistent uniform slot size: aligned to the device's dynamic offset requirement.
pub fn slotSize(device: gpu.GpuDevice, bytes: usize) u32 {
    const alignment = @max(device.capabilities().limits.min_uniform_buffer_offset_alignment, 16);
    return std.mem.alignForward(u32, @intCast(bytes), alignment);
}

/// Every object created through the tracker is destroyed by `deinit`, in reverse creation order.
const Tracked = union(enum) {
    shader: gpu.ShaderModuleHandle,
    bgl: gpu.BindGroupLayoutHandle,
    bg: gpu.BindGroupHandle,
    pl: gpu.PipelineLayoutHandle,
    rp: gpu.RenderPipelineHandle,
    cp: gpu.ComputePipelineHandle,
    sampler: gpu.SamplerHandle,
    texture: gpu.TextureHandle,
    view: gpu.TextureViewHandle,
    buffer: gpu.BufferHandle,
};

pub const Gpu = struct {
    allocator: std.mem.Allocator,
    device: gpu.GpuDevice,
    tracked: std.ArrayList(Tracked) = .empty,

    // Samplers.
    shadow_cmp: gpu.SamplerHandle = undefined,
    material: gpu.SamplerHandle = undefined,
    ibl: gpu.SamplerHandle = undefined,
    linear: gpu.SamplerHandle = undefined,
    nearest: gpu.SamplerHandle = undefined,

    // Static textures (with default views).
    white: Image = undefined,
    /// White textures for custom bindings of the other shapes. Read them with `whiteView`.
    white_array: gpu.TextureViewHandle = undefined,
    white_cube: gpu.TextureViewHandle = undefined,
    white_cube_array: gpu.TextureViewHandle = undefined,
    white_volume: gpu.TextureViewHandle = undefined,
    black: Image = undefined,
    flat_normal: Image = undefined,
    brdf_lut: Image = undefined,
    ltc: ?Image = null,
    env_prefilter: Image = undefined,
    shadow_atlas: Image = undefined,
    local_shadow: Image = undefined,
    exposure: Image = undefined,

    // Persistent storage buffers.
    cluster_lights: gpu.BufferHandle = undefined,
    cluster_grid: gpu.BufferHandle = undefined,
    cluster_indices: gpu.BufferHandle = undefined,
    local_shadow_buf: gpu.BufferHandle = undefined,
    histogram: gpu.BufferHandle = undefined,

    // Layouts.
    l_material: gpu.BindGroupLayoutHandle = undefined,
    l_material_custom: gpu.BindGroupLayoutHandle = undefined,
    l_vs_pbr: gpu.BindGroupLayoutHandle = undefined,
    l_vs_pbr_instanced: gpu.BindGroupLayoutHandle = undefined,
    pbr_custom_instanced_pl: gpu.PipelineLayoutHandle = undefined,
    l_vs_pbr_skinned: gpu.BindGroupLayoutHandle = undefined,
    l_frame: gpu.BindGroupLayoutHandle = undefined,
    l_fs_pbr: gpu.BindGroupLayoutHandle = undefined,
    l_vs_shadow: gpu.BindGroupLayoutHandle = undefined,
    l_vs_shadow_skinned: gpu.BindGroupLayoutHandle = undefined,
    l_mask_tex: gpu.BindGroupLayoutHandle = undefined,
    l_mask_params: gpu.BindGroupLayoutHandle = undefined,
    l_empty: gpu.BindGroupLayoutHandle = undefined,
    /// WebGPU requires a bind group even for an empty layout slot.
    empty_group: gpu.BindGroupHandle = undefined,

    // Shader modules shared by several pipelines.
    m_fullscreen_vs: gpu.ShaderModuleHandle = undefined,
    m_pbr_vs: gpu.ShaderModuleHandle = undefined,
    m_pbr_instanced_vs: gpu.ShaderModuleHandle = undefined,
    m_pbr_skinned_vs: gpu.ShaderModuleHandle = undefined,
    m_pbr_fs: gpu.ShaderModuleHandle = undefined,
    m_pbr_screen_fs: ?gpu.ShaderModuleHandle = null,
    m_shadow_vs: gpu.ShaderModuleHandle = undefined,
    m_shadow_skinned_vs: gpu.ShaderModuleHandle = undefined,
    m_shadow_fs: gpu.ShaderModuleHandle = undefined,
    pbr_custom_pl: gpu.PipelineLayoutHandle = undefined,
    pbr_custom_skinned_pl: gpu.PipelineLayoutHandle = undefined,
    dummy_ubo: gpu.BufferHandle = undefined,
    dummy_sbo: gpu.BufferHandle = undefined,
    /// Zero tile rects. Bound when a draw has no feature atlas.
    feature_rects: gpu.BufferHandle = undefined,
    custom_bind_group_layouts: std.AutoHashMapUnmanaged(u64, gpu.BindGroupLayoutHandle) = .empty,
    custom_group_layouts: std.AutoHashMapUnmanaged(CustomGroupLayoutKey, gpu.BindGroupLayoutHandle) = .empty,
    custom_pipeline_layouts: std.AutoHashMapUnmanaged(CustomPipelineLayoutKey, gpu.PipelineLayoutHandle) = .empty,

    // Pipelines: lit pass variants.
    pbr_opaque: gpu.RenderPipelineHandle = undefined,
    pbr_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_blend: gpu.RenderPipelineHandle = undefined,
    pbr_reuse: gpu.RenderPipelineHandle = undefined,
    pbr_reuse_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_opaque_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_blend_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_reuse_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_reuse_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_opaque: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_reuse: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_reuse_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_opaque_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_reuse_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_instanced_reuse_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_opaque: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_blend: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_reuse: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_reuse_double_sided: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_opaque_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_blend_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_reuse_no_motion: gpu.RenderPipelineHandle = undefined,
    pbr_skinned_reuse_double_sided_no_motion: gpu.RenderPipelineHandle = undefined,

    // Pipelines: depth-only.
    shadow_opaque: gpu.RenderPipelineHandle = undefined,
    shadow_double_sided: gpu.RenderPipelineHandle = undefined,
    shadow_skinned_opaque: gpu.RenderPipelineHandle = undefined,
    shadow_skinned_double_sided: gpu.RenderPipelineHandle = undefined,
    shadow_mask: gpu.RenderPipelineHandle = undefined,
    shadow_mask_double_sided: gpu.RenderPipelineHandle = undefined,
    shadow_mask_skinned: gpu.RenderPipelineHandle = undefined,
    shadow_mask_skinned_double_sided: gpu.RenderPipelineHandle = undefined,
    depth_clear: gpu.RenderPipelineHandle = undefined,

    // Pipelines: fullscreen chain (format-independent).
    sky: gpu.RenderPipelineHandle = undefined,
    ssao: gpu.RenderPipelineHandle = undefined,
    ssao_blur: gpu.RenderPipelineHandle = undefined,
    bloom_down: gpu.RenderPipelineHandle = undefined,
    bloom_up: gpu.RenderPipelineHandle = undefined,

    // Layouts reused by the pass bind groups created in the renderer.
    l_sky: gpu.BindGroupLayoutHandle = undefined,
    l_ssao: gpu.BindGroupLayoutHandle = undefined,
    l_ssao_blur: gpu.BindGroupLayoutHandle = undefined,
    l_float1: gpu.BindGroupLayoutHandle = undefined,
    l_post: gpu.BindGroupLayoutHandle = undefined,
    l_u_sky: gpu.BindGroupLayoutHandle = undefined,
    l_u_ssao: gpu.BindGroupLayoutHandle = undefined,
    l_u_blur: gpu.BindGroupLayoutHandle = undefined,
    l_u_bloom: gpu.BindGroupLayoutHandle = undefined,
    l_u_post: gpu.BindGroupLayoutHandle = undefined,

    /// Volumetric fog pipelines, created on first use.
    volumetric_gpu: ?Volumetric = null,

    /// Screen-space transport pipelines, created on first use.
    screen_gpu: ?Screen = null,

    /// Morph target layouts and shaders, created on the first morph draw; pipelines are created per variant.
    morph_gpu: ?Morph = null,

    /// Automatic exposure compute pipelines, created on first use.
    exposure_gpu: ?Exposure = null,

    /// TAA resolve pipeline, created on first use.
    taa_gpu: ?Taa = null,
    /// Motion blur and depth of field are created only when requested.
    post_effects: ?PostEffects = null,

    // Post-process pipeline depends on the frame target format.
    postfx_pl: gpu.PipelineLayoutHandle = undefined,
    m_postfx_fs: gpu.ShaderModuleHandle = undefined,
    postfx: ?gpu.RenderPipelineHandle = null,
    postfx_format: ?gpu.TextureFormat = null,

    pub const Image = struct { texture: gpu.TextureHandle, view: gpu.TextureViewHandle };

    /// Cache key for custom bind group layouts on groups 1..3.
    pub const CustomGroupLayoutKey = struct {
        bindings_hash: u64,
        group: u32,
        is_skinned: bool,
        pass_kind: materials.PassKind,
    };

    /// Cache key for custom pipeline layouts specialized by bindings, skinning, and pass kind.
    pub const CustomPipelineLayoutKey = struct {
        bindings_hash: u64,
        is_skinned: bool,
        pass_kind: materials.PassKind,
    };

    /// Colour bytes per sample of the transport lit pass, including HDR motion vectors.
    pub const screen_color_bytes: u32 = screen_transport.MIN_PBR_COLOR_ATTACHMENT_BYTES_PER_SAMPLE;

    /// Lit-pass variants that also write the screen-transport metadata, plus the Hi-Z reduce and resolve passes.
    pub const Screen = struct {
        pbr_opaque: gpu.RenderPipelineHandle,
        pbr_double_sided: gpu.RenderPipelineHandle,
        pbr_blend: gpu.RenderPipelineHandle,
        pbr_reuse: gpu.RenderPipelineHandle,
        pbr_reuse_double_sided: gpu.RenderPipelineHandle,
        pbr_skinned_opaque: gpu.RenderPipelineHandle,
        pbr_skinned_double_sided: gpu.RenderPipelineHandle,
        pbr_skinned_blend: gpu.RenderPipelineHandle,
        pbr_skinned_reuse: gpu.RenderPipelineHandle,
        pbr_skinned_reuse_double_sided: gpu.RenderPipelineHandle,
        resolve: gpu.RenderPipelineHandle,
        composite: gpu.RenderPipelineHandle,
        reduce: gpu.ComputePipelineHandle,
        l_resolve: gpu.BindGroupLayoutHandle,
        l_composite: gpu.BindGroupLayoutHandle,
        l_reduce_depth: gpu.BindGroupLayoutHandle,
        l_reduce_bounds: gpu.BindGroupLayoutHandle,
        g_u_resolve: gpu.BindGroupHandle,
        g_u_composite: gpu.BindGroupHandle,
        g_u_reduce: gpu.BindGroupHandle,
    };

    /// Skinned-pipeline variants that also apply morph targets before skinning (`*_skinned_morph_vs.wgsl`).
    /// Group 1 adds binding 2 (the mesh's displacement buffer) and binding 3 (the frame's weight buffer) to the
    /// skinned layouts. Only meshes uploaded with morph targets and drawn with weights use them, so every other
    /// draw keeps its existing shaders and pipelines.
    pub const Morph = struct {
        l_vs_pbr: gpu.BindGroupLayoutHandle,
        l_vs_shadow: gpu.BindGroupLayoutHandle,
        m_pbr_vs: gpu.ShaderModuleHandle,
        m_shadow_vs: gpu.ShaderModuleHandle,
        pbr_pl: gpu.PipelineLayoutHandle,
        shadow_pl: gpu.PipelineLayoutHandle,
        mask_pl: gpu.PipelineLayoutHandle,
        shadow_mask_fs: gpu.ShaderModuleHandle,
        /// Lit variants indexed by `morphLitIndex`.
        lit: [32]?gpu.RenderPipelineHandle = @splat(null),
        /// Depth-only variants indexed by `alpha_mask * 2 + double_sided`.
        depth: [4]?gpu.RenderPipelineHandle = @splat(null),
    };

    /// Ray-marched (or froxel) volumetric fog, temporal resolve and physically based composite.
    pub const Volumetric = struct {
        fog: gpu.RenderPipelineHandle,
        resolve: gpu.RenderPipelineHandle,
        composite: gpu.RenderPipelineHandle,
        transmittance: gpu.RenderPipelineHandle,
        froxel: gpu.RenderPipelineHandle,
        l_fog: gpu.BindGroupLayoutHandle,
        l_resolve: gpu.BindGroupLayoutHandle,
        l_composite: gpu.BindGroupLayoutHandle,
        l_froxel: gpu.BindGroupLayoutHandle,
        g_u_fog: gpu.BindGroupHandle,
        g_u_resolve: gpu.BindGroupHandle,
        g_u_composite: gpu.BindGroupHandle,
        g_u_froxel: gpu.BindGroupHandle,
    };

    /// Histogram + adaptation compute passes of the automatic exposure.
    pub const Exposure = struct {
        hist: gpu.ComputePipelineHandle,
        adapt: gpu.ComputePipelineHandle,
        l_hist_hdr: gpu.BindGroupLayoutHandle,
        /// Static: the histogram buffer for the histogram pass (group 1).
        g_hist_buffer: gpu.BindGroupHandle,
        /// Static: exposure storage texture + histogram buffer for the adaptation pass (group 1).
        g_adapt_out: gpu.BindGroupHandle,
        /// Dynamic-offset uniform groups over the renderer's uniform ring (group 2).
        g_hist_uniform: gpu.BindGroupHandle,
        g_adapt_uniform: gpu.BindGroupHandle,
    };

    /// TAA resolve pipeline and its frame-uniform bind group.
    pub const Taa = struct {
        resolve: gpu.RenderPipelineHandle,
        l_resolve: gpu.BindGroupLayoutHandle,
        g_u_resolve: gpu.BindGroupHandle,
    };

    /// On-demand full-resolution post effects that operate on HDR color and scene depth.
    pub const PostEffects = struct {
        motion_blur: gpu.RenderPipelineHandle,
        l_motion: gpu.BindGroupLayoutHandle,
        g_u_motion: gpu.BindGroupHandle,
        depth_of_field: gpu.RenderPipelineHandle,
        l_dof: gpu.BindGroupLayoutHandle,
        g_u_dof: gpu.BindGroupHandle,
    };

    pub fn init(allocator: std.mem.Allocator, device: gpu.GpuDevice) !*Gpu {
        const self = try allocator.create(Gpu);
        self.* = .{ .allocator = allocator, .device = device };
        errdefer {
            self.deinit();
        }
        try self.build();
        return self;
    }

    pub fn deinit(self: *Gpu) void {
        const allocator = self.allocator;
        self.custom_bind_group_layouts.deinit(allocator);
        self.custom_group_layouts.deinit(allocator);
        self.custom_pipeline_layouts.deinit(allocator);
        self.rollbackTracked(0);
        self.tracked.deinit(allocator);
        allocator.destroy(self);
    }

    pub fn rollbackTracked(self: *Gpu, checkpoint: usize) void {
        var i = self.tracked.items.len;
        while (i > checkpoint) {
            i -= 1;
            switch (self.tracked.items[i]) {
                .shader => |h| self.device.destroyShaderModule(h),
                .bgl => |h| self.device.destroyBindGroupLayout(h),
                .bg => |h| self.device.destroyBindGroup(h),
                .pl => |h| self.device.destroyPipelineLayout(h),
                .rp => |h| self.device.destroyRenderPipeline(h),
                .cp => |h| self.device.destroyComputePipeline(h),
                .sampler => |h| self.device.destroySampler(h),
                .texture => |h| self.device.destroyTexture(h),
                .view => |h| self.device.destroyTextureView(h),
                .buffer => |h| self.device.destroyBuffer(h),
            }
        }
        self.tracked.shrinkRetainingCapacity(checkpoint);
    }

    // ------------------------------------------------------------ tracked creators

    pub fn newShader(self: *Gpu, label: []const u8, source: []const u8) !gpu.ShaderModuleHandle {
        const h = try self.device.createShaderModule(.{ .label = label, .wgsl = source });
        errdefer self.device.destroyShaderModule(h);
        try self.tracked.append(self.allocator, .{ .shader = h });
        return h;
    }

    pub fn newLayout(self: *Gpu, entries: []const gpu.BindGroupLayoutEntry) !gpu.BindGroupLayoutHandle {
        const h = try self.device.createBindGroupLayout(.{ .entries = entries });
        errdefer self.device.destroyBindGroupLayout(h);
        try self.tracked.append(self.allocator, .{ .bgl = h });
        return h;
    }

    pub fn newPipelineLayout(self: *Gpu, groups: []const gpu.BindGroupLayoutHandle) !gpu.PipelineLayoutHandle {
        const h = try self.device.createPipelineLayout(.{ .bind_group_layouts = groups });
        errdefer self.device.destroyPipelineLayout(h);
        try self.tracked.append(self.allocator, .{ .pl = h });
        return h;
    }

    pub fn newRender(self: *Gpu, desc: gpu.RenderPipelineDesc) !gpu.RenderPipelineHandle {
        const h = try self.device.createRenderPipeline(desc);
        errdefer self.device.destroyRenderPipeline(h);
        try self.tracked.append(self.allocator, .{ .rp = h });
        return h;
    }

    pub fn newCompute(self: *Gpu, desc: gpu.ComputePipelineDesc) !gpu.ComputePipelineHandle {
        const h = try self.device.createComputePipeline(desc);
        errdefer self.device.destroyComputePipeline(h);
        try self.tracked.append(self.allocator, .{ .cp = h });
        return h;
    }

    pub fn newSampler(self: *Gpu, desc: gpu.SamplerDesc) !gpu.SamplerHandle {
        const h = try self.device.createSampler(desc);
        errdefer self.device.destroySampler(h);
        try self.tracked.append(self.allocator, .{ .sampler = h });
        return h;
    }

    pub fn newBuffer(self: *Gpu, desc: gpu.BufferDesc) !gpu.BufferHandle {
        const h = try self.device.createBuffer(desc);
        errdefer self.device.destroyBuffer(h);
        try self.tracked.append(self.allocator, .{ .buffer = h });
        return h;
    }

    pub fn newBindGroup(self: *Gpu, desc: gpu.BindGroupDesc) !gpu.BindGroupHandle {
        const h = try self.device.createBindGroup(desc);
        errdefer self.device.destroyBindGroup(h);
        try self.tracked.append(self.allocator, .{ .bg = h });
        return h;
    }

    pub fn newImage(self: *Gpu, desc: gpu.TextureDesc) !Image {
        const t = try self.device.createTexture(desc);
        errdefer self.device.destroyTexture(t);
        const v = try self.device.createTextureView(.{ .texture = t });
        errdefer self.device.destroyTextureView(v);
        try self.tracked.ensureUnusedCapacity(self.allocator, 2);
        self.tracked.appendAssumeCapacity(.{ .texture = t });
        self.tracked.appendAssumeCapacity(.{ .view = v });
        return .{ .texture = t, .view = v };
    }

    /// Uploads one level of tightly packed texels.
    pub fn upload(self: *Gpu, image: Image, mip: u32, width: u32, height: u32, bytes: []const u8, bytes_per_texel: u32) !void {
        try self.device.writeTexture(.{ .texture = image.texture, .mip_level = mip }, bytes, .{ .bytes_per_row = width * bytes_per_texel, .rows_per_image = height }, .{ .width = width, .height = height });
    }

    fn solid(self: *Gpu, rgba: [4]u8) !Image {
        const image = try self.newImage(.{ .width = 1, .height = 1, .format = .rgba8_unorm, .usage = .{ .texture_binding = true, .copy_dst = true } });
        try self.upload(image, 0, 1, 1, &rgba, 4);
        return image;
    }

    fn buildWhiteShapes(self: *Gpu) !void {
        const usage: gpu.TextureUsage = .{ .texture_binding = true, .copy_dst = true };
        const texels: [6 * 4]u8 = @splat(255);
        const layers = try self.device.createTexture(.{ .label = "white layers", .width = 1, .height = 1, .depth_or_layers = 6, .format = .rgba8_unorm, .usage = usage });
        try self.trackTexture(layers);
        try self.device.writeTexture(.{ .texture = layers }, &texels, .{}, .{ .width = 1, .height = 1, .depth_or_layers = 6 });
        const volume = try self.device.createTexture(.{ .label = "white volume", .dimension = .d3, .width = 1, .height = 1, .format = .rgba8_unorm, .usage = usage });
        try self.trackTexture(volume);
        try self.device.writeTexture(.{ .texture = volume }, texels[0..4], .{}, .{ .width = 1, .height = 1 });
        self.white_array = try self.trackedView(.{ .texture = layers, .dimension = .d2_array });
        self.white_cube = try self.trackedView(.{ .texture = layers, .dimension = .cube });
        self.white_cube_array = try self.trackedView(.{ .texture = layers, .dimension = .cube_array });
        self.white_volume = try self.trackedView(.{ .texture = volume, .dimension = .d3 });
    }

    fn trackTexture(self: *Gpu, texture: gpu.TextureHandle) !void {
        errdefer self.device.destroyTexture(texture);
        try self.tracked.append(self.allocator, .{ .texture = texture });
    }

    fn trackedView(self: *Gpu, desc: gpu.TextureViewDesc) !gpu.TextureViewHandle {
        const view = try self.device.createTextureView(desc);
        errdefer self.device.destroyTextureView(view);
        try self.tracked.append(self.allocator, .{ .view = view });
        return view;
    }

    /// View of a white texture that a custom binding of this shape accepts.
    pub fn whiteView(self: *const Gpu, dimension: materials.TextureDimension) gpu.TextureViewHandle {
        return switch (dimension) {
            .d2 => self.white.view,
            .d2_array => self.white_array,
            .cube => self.white_cube,
            .cube_array => self.white_cube_array,
            .d3 => self.white_volume,
        };
    }

    // ----------------------------------------------------------------- build

    fn build(self: *Gpu) !void {
        const f = frag;
        // --- samplers (same sampling as the legacy backend)
        self.shadow_cmp = try self.newSampler(.{ .mag_filter = .linear, .min_filter = .linear, .mipmap_filter = .nearest, .compare = .less_equal });
        self.material = try self.newSampler(.{ .address_u = .repeat, .address_v = .repeat, .address_w = .repeat, .max_anisotropy = 8, .lod_max = 16 });
        self.ibl = try self.newSampler(.{ .address_u = .repeat, .lod_max = 16 });
        self.linear = try self.newSampler(.{ .lod_max = 16 });
        self.nearest = try self.newSampler(.{ .mag_filter = .nearest, .min_filter = .nearest, .mipmap_filter = .nearest });

        // --- layouts
        self.l_empty = try self.newLayout(&.{});
        self.empty_group = try self.newBindGroup(.{ .layout = self.l_empty, .entries = &.{} });
        self.l_material = try self.newLayout(&.{
            tex(0, .float, f), samp(32, .filtering, f),
            tex(1, .float, f), samp(33, .filtering, f),
            tex(2, .float, f), samp(34, .filtering, f),
            tex(8, .float, f), samp(40, .filtering, f),
            tex(9, .float, f), samp(41, .filtering, f),
            tex(20, .float, f), samp(47, .filtering, f),
            sbo(21, true, f),
        });
        self.l_material_custom = try self.newLayout(&.{
            tex(0, .float, f),                                samp(32, .filtering, f),
            tex(1, .float, f),                                samp(33, .filtering, f),
            tex(2, .float, f),                                samp(34, .filtering, f),
            tex(8, .float, f),                                samp(40, .filtering, f),
            tex(9, .float, f),                                samp(41, .filtering, f),
            tex(20, .float, f),                               samp(47, .filtering, f),
            sbo(21, true, f),
            ubo(3, 0, .{ .vertex = true, .fragment = true }),
        });
        self.l_vs_pbr = try self.newLayout(&.{ubo(0, @sizeOf(layout.PbrVertUniforms), vert)});
        self.l_vs_pbr_instanced = try self.newLayout(&.{
            ubo(0, @sizeOf(layout.PbrVertUniforms), vert),
            sbo(1, true, vert),
        });
        self.l_vs_pbr_skinned = try self.newLayout(&.{
            ubo(0, @sizeOf(layout.PbrVertUniforms), vert),
            sbo(1, true, vert),
        });
        self.l_frame = try self.newLayout(&.{
            tex(3, .depth, f),         samp(35, .comparison, f),
            tex(4, .float, f),         samp(36, .filtering, f),
            tex(5, .float, f),         samp(37, .filtering, f),
            tex(6, .float, f),         samp(38, .filtering, f),
            tex(7, .depth, f),         samp(39, .comparison, f),
            tex(10, .unfilterable, f), samp(42, .non_filtering, f),
            tex(11, .unfilterable, f), samp(43, .non_filtering, f),
            tex(12, .float, f),        samp(44, .filtering, f),
            tex(13, .unfilterable, f), samp(45, .non_filtering, f),
            sbo(14, true, f),          sbo(15, true, f),
            sbo(16, true, f),          sbo(17, true, f),
            tex(18, .float, f),        samp(46, .filtering, f),
            tex(19, .depth, f),
        });
        self.l_fs_pbr = try self.newLayout(&.{ubo(0, @sizeOf(layout.PbrFragUniforms), f)});
        self.l_vs_shadow = try self.newLayout(&.{ubo(0, 64, vert)});
        self.l_vs_shadow_skinned = try self.newLayout(&.{ ubo(0, 80, vert), sbo(1, true, vert) });
        self.l_mask_tex = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f) });
        self.l_mask_params = try self.newLayout(&.{ubo(0, @sizeOf(layout.ShadowMaskParams), f)});

        // --- shader modules
        self.m_fullscreen_vs = try self.newShader("fullscreen", sh.fullscreen_vs);
        const pbr_vs = try self.newShader("pbr vs", sh.pbr_vs);
        self.m_pbr_vs = pbr_vs;
        const pbr_instanced_vs = try self.newShader("pbr instanced vs", sh.pbr_instanced_vs);
        self.m_pbr_instanced_vs = pbr_instanced_vs;
        const pbr_skinned_vs = try self.newShader("pbr skinned vs", sh.pbr_skinned_vs);
        self.m_pbr_skinned_vs = pbr_skinned_vs;
        const pbr_fs_source = try shader_source.compose(self.allocator, shader_source.common_prefix, sh.pbr_fs);
        defer self.allocator.free(pbr_fs_source);
        const pbr_fs = try self.newShader("pbr fs", pbr_fs_source);
        self.m_pbr_fs = pbr_fs;
        self.m_shadow_vs = try self.newShader("shadow vs", sh.shadow_vs);
        self.m_shadow_skinned_vs = try self.newShader("shadow skinned vs", sh.shadow_skinned_vs);
        const shadow_fs = try self.newShader("shadow fs", sh.shadow_fs);
        self.m_shadow_fs = shadow_fs;
        const shadow_mask_fs = try self.newShader("shadow mask fs", sh.shadow_mask_fs);

        // --- lit pass pipelines
        const pbr_pl = try self.newPipelineLayout(&.{ self.l_material, self.l_vs_pbr, self.l_frame, self.l_fs_pbr });
        self.pbr_custom_pl = try self.newPipelineLayout(&.{ self.l_material_custom, self.l_vs_pbr, self.l_frame, self.l_fs_pbr });
        self.pbr_custom_instanced_pl = try self.newPipelineLayout(&.{ self.l_material_custom, self.l_vs_pbr_instanced, self.l_frame, self.l_fs_pbr });
        self.pbr_opaque = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, false, false, true);
        self.pbr_double_sided = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, false, false, true);
        self.pbr_blend = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, true, false, false, true);
        self.pbr_reuse = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, true, false, true);
        self.pbr_reuse_double_sided = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, true, false, true);
        self.pbr_opaque_no_motion = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, false, false, false);
        self.pbr_double_sided_no_motion = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, false, false, false);
        self.pbr_blend_no_motion = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, true, false, false, false);
        self.pbr_reuse_no_motion = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, true, false, false);
        self.pbr_reuse_double_sided_no_motion = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, true, false, false);
        const pbr_instanced_pl = try self.newPipelineLayout(&.{ self.l_material, self.l_vs_pbr_instanced, self.l_frame, self.l_fs_pbr });
        self.pbr_instanced_opaque = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, false, false, false, false, true);
        self.pbr_instanced_double_sided = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, true, false, false, false, true);
        self.pbr_instanced_reuse = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, false, false, true, false, true);
        self.pbr_instanced_reuse_double_sided = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, true, false, true, false, true);
        self.pbr_instanced_opaque_no_motion = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, false, false, false, false, false);
        self.pbr_instanced_double_sided_no_motion = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, true, false, false, false, false);
        self.pbr_instanced_reuse_no_motion = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, false, false, true, false, false);
        self.pbr_instanced_reuse_double_sided_no_motion = try self.pbrPipeline(pbr_instanced_pl, pbr_instanced_vs, pbr_fs, true, false, true, false, false);
        const pbr_skinned_pl = try self.newPipelineLayout(&.{ self.l_material, self.l_vs_pbr_skinned, self.l_frame, self.l_fs_pbr });
        self.pbr_custom_skinned_pl = try self.newPipelineLayout(&.{ self.l_material_custom, self.l_vs_pbr_skinned, self.l_frame, self.l_fs_pbr });
        self.pbr_skinned_opaque = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, false, false, true);
        self.pbr_skinned_double_sided = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, false, false, true);
        self.pbr_skinned_blend = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, true, false, false, true);
        self.pbr_skinned_reuse = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, true, false, true);
        self.pbr_skinned_reuse_double_sided = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, true, false, true);
        self.pbr_skinned_opaque_no_motion = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, false, false, false);
        self.pbr_skinned_double_sided_no_motion = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, false, false, false);
        self.pbr_skinned_blend_no_motion = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, true, false, false, false);
        self.pbr_skinned_reuse_no_motion = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, true, false, false);
        self.pbr_skinned_reuse_double_sided_no_motion = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, true, false, false);

        // --- depth-only pipelines
        const shadow_pl = try self.newPipelineLayout(&.{ self.l_empty, self.l_vs_shadow });
        const mask_pl = try self.newPipelineLayout(&.{ self.l_empty, self.l_vs_shadow, self.l_mask_tex, self.l_mask_params });
        self.shadow_opaque = try self.shadowPipeline(shadow_pl, shadow_fs, false);
        self.shadow_double_sided = try self.shadowPipeline(shadow_pl, shadow_fs, true);
        const shadow_skinned_pl = try self.newPipelineLayout(&.{ self.l_empty, self.l_vs_shadow_skinned });
        self.shadow_skinned_opaque = try self.newRender(.{
            .label = "shadow skinned",
            .layout = shadow_skinned_pl,
            .shader = self.m_shadow_skinned_vs,
            .fragment_shader = shadow_fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &skinned_mesh_vertex_buffers,
            .color_targets = &.{},
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = .back,
        });
        self.shadow_skinned_double_sided = try self.newRender(.{
            .label = "shadow skinned double sided",
            .layout = shadow_skinned_pl,
            .shader = self.m_shadow_skinned_vs,
            .fragment_shader = shadow_fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &skinned_mesh_vertex_buffers,
            .color_targets = &.{},
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = .none,
        });
        self.shadow_mask = try self.shadowPipeline(mask_pl, shadow_mask_fs, false);
        self.shadow_mask_double_sided = try self.shadowPipeline(mask_pl, shadow_mask_fs, true);
        const mask_skinned_pl = try self.newPipelineLayout(&.{ self.l_empty, self.l_vs_shadow_skinned, self.l_mask_tex, self.l_mask_params });
        self.shadow_mask_skinned = try self.newRender(.{
            .label = "shadow mask skinned",
            .layout = mask_skinned_pl,
            .shader = self.m_shadow_skinned_vs,
            .fragment_shader = shadow_mask_fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &skinned_mesh_vertex_buffers,
            .color_targets = &.{},
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = .back,
        });
        self.shadow_mask_skinned_double_sided = try self.newRender(.{
            .label = "shadow mask skinned 2s",
            .layout = mask_skinned_pl,
            .shader = self.m_shadow_skinned_vs,
            .fragment_shader = shadow_mask_fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &skinned_mesh_vertex_buffers,
            .color_targets = &.{},
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = .none,
        });
        // Fullscreen triangle that always passes and writes far depth: with a scissor it clears one atlas region.
        self.depth_clear = try self.newRender(.{
            .label = "depth clear",
            .layout = try self.newPipelineLayout(&.{}),
            .shader = self.m_fullscreen_vs,
            .fragment_shader = shadow_fs,
            .vertex_entry = "main",
            .fragment_entry = null,
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .always },
        });

        // --- fullscreen chain
        self.l_sky = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f) });
        self.l_ssao = try self.newLayout(&.{ tex(0, .depth, f), samp(32, .non_filtering, f) });
        self.l_ssao_blur = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f), tex(1, .depth, f), samp(33, .non_filtering, f) });
        self.l_float1 = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f) });
        self.l_post = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f), tex(1, .float, f), samp(33, .filtering, f), tex(2, .unfilterable, f), samp(34, .non_filtering, f) });
        self.l_u_sky = try self.newLayout(&.{ubo(0, @sizeOf(layout.SkyUniforms), f)});
        self.l_u_ssao = try self.newLayout(&.{ubo(0, @sizeOf(layout.SsaoParams), f)});
        self.l_u_blur = try self.newLayout(&.{ubo(0, @sizeOf(layout.SsaoBlurParams), f)});
        self.l_u_bloom = try self.newLayout(&.{ubo(0, @sizeOf(layout.BloomParams), f)});
        self.l_u_post = try self.newLayout(&.{ubo(0, @sizeOf(layout.PostFxParams), f)});

        self.sky = try self.fullscreen("sky", sh.sky_fs, &.{ self.l_sky, self.l_u_sky }, hdr_format, .none);
        self.ssao = try self.fullscreen("ssao", sh.ssao_fs, &.{ self.l_ssao, self.l_u_ssao }, ao_format, .none);
        self.ssao_blur = try self.fullscreen("ssao blur", sh.ssao_blur_fs, &.{ self.l_ssao_blur, self.l_u_blur }, ao_format, .none);
        self.bloom_down = try self.fullscreen("bloom down", sh.bloom_down_fs, &.{ self.l_float1, self.l_u_bloom }, hdr_format, .none);
        self.bloom_up = try self.fullscreen("bloom up", sh.bloom_up_fs, &.{ self.l_float1, self.l_u_bloom }, hdr_format, .additive);

        self.postfx_pl = try self.newPipelineLayout(&.{ self.l_post, self.l_u_post });
        self.m_postfx_fs = try self.newShader("postfx fs", sh.postfx_fs);

        try self.buildStatic();
    }

    pub const Blend = enum { none, additive, multiply };

    /// Creates a fullscreen pipeline from a fragment shader source, reusing the shared fullscreen vertex shader.
    pub fn fullscreen(self: *Gpu, label: []const u8, fs_source: []const u8, groups: []const gpu.BindGroupLayoutHandle, format: gpu.TextureFormat, blend: Blend) !gpu.RenderPipelineHandle {
        const fs = try self.newShader(label, fs_source);
        const pl = try self.newPipelineLayout(groups);
        return self.fullscreenWith(label, fs, pl, format, blend);
    }

    pub fn fullscreenWith(self: *Gpu, label: []const u8, fs: gpu.ShaderModuleHandle, pl: gpu.PipelineLayoutHandle, format: gpu.TextureFormat, blend: Blend) !gpu.RenderPipelineHandle {
        return self.newRender(.{
            .label = label,
            .layout = pl,
            .shader = self.m_fullscreen_vs,
            .fragment_shader = fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .color_targets = &.{.{
                .format = format,
                .blend = switch (blend) {
                    .none => null,
                    .additive => gpu.BlendState.additive,
                    // dst = dst * src; alpha is left alone so the transmittance pass cannot change HDR alpha.
                    .multiply => .{
                        .color = .{ .operation = .add, .src_factor = .zero, .dst_factor = .src },
                        .alpha = .{ .operation = .add, .src_factor = .zero, .dst_factor = .one },
                    },
                },
            }},
        });
    }

    /// `transport` adds the three screen-transport metadata targets (never blended: a blended draw rewrites them as "no data").
    fn pbrPipeline(self: *Gpu, pl: gpu.PipelineLayoutHandle, vs: gpu.ShaderModuleHandle, fs: gpu.ShaderModuleHandle, double_sided: bool, alpha_blend: bool, depth_equal_ok: bool, transport: bool, motion: bool) !gpu.RenderPipelineHandle {
        return self.pbrPipelineWithBuffers(pl, vs, fs, &lit_mesh_vertex_buffers, double_sided, alpha_blend, depth_equal_ok, transport, motion);
    }

    fn pbrPipelineWithBuffers(self: *Gpu, pl: gpu.PipelineLayoutHandle, vs: gpu.ShaderModuleHandle, fs: gpu.ShaderModuleHandle, vertex_buffers: []const gpu.VertexBufferLayout, double_sided: bool, alpha_blend: bool, depth_equal_ok: bool, transport: bool, motion: bool) !gpu.RenderPipelineHandle {
        const hdr_target: gpu.ColorTargetState = .{ .format = hdr_format, .blend = if (alpha_blend) gpu.BlendState.alpha_blend else null };
        const targets = [_]gpu.ColorTargetState{ hdr_target, .{ .format = .rgba16_float }, .{ .format = .rgba32_float }, .{ .format = hdr_format }, .{ .format = hdr_format } };
        const transport_targets = [_]gpu.ColorTargetState{ hdr_target, .{ .format = .rgba32_float }, .{ .format = hdr_format }, .{ .format = hdr_format }, .{ .format = .rgba16_float } };
        return self.newRender(.{
            .label = "pbr",
            .layout = pl,
            .shader = vs,
            .fragment_shader = fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = vertex_buffers,
            .color_targets = if (transport) &transport_targets else targets[0..if (motion) 2 else 1],
            // Blended surfaces test depth but do not write it.
            .depth_stencil = .{ .format = depth_format, .depth_write = !alpha_blend, .depth_compare = if (depth_equal_ok) .less_equal else .less },
            .cull_mode = if (double_sided) .none else .back,
        });
    }

    fn shadowPipeline(self: *Gpu, pl: gpu.PipelineLayoutHandle, fs: gpu.ShaderModuleHandle, double_sided: bool) !gpu.RenderPipelineHandle {
        return self.newRender(.{
            .label = "shadow",
            .layout = pl,
            .shader = self.m_shadow_vs,
            .fragment_shader = fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &mesh_vertex_buffers,
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = if (double_sided) .none else .back,
        });
    }

    /// Persistent GPU data that never changes after startup.
    fn buildStatic(self: *Gpu) !void {
        self.white = try self.solid(.{ 255, 255, 255, 255 });
        try self.buildWhiteShapes();
        self.black = try self.solid(.{ 0, 0, 0, 255 });
        self.flat_normal = try self.solid(.{ 128, 128, 255, 255 });

        const depth_usage: gpu.TextureUsage = .{ .render_attachment = true, .texture_binding = true };
        self.shadow_atlas = try self.newImage(.{ .label = "shadow atlas", .width = layout.SHADOW_W, .height = layout.SHADOW_H, .format = depth_format, .usage = depth_usage });
        self.local_shadow = try self.newImage(.{ .label = "local shadow atlas", .width = 2048, .height = 2048, .format = depth_format, .usage = depth_usage });
        self.exposure = try self.newImage(.{ .label = "exposure", .width = 1, .height = 1, .format = .r32_float, .usage = .{ .texture_binding = true, .storage_binding = true, .copy_dst = true, .copy_src = true } });
        try self.upload(self.exposure, 0, 1, 1, &std.mem.toBytes(@as(f32, 1.0)), 4);

        // BRDF lookup table generated on the CPU (unchanged algorithm).
        const lut = try ibl.generateBrdfLutRgba8(self.allocator, layout.BRDF_LUT_SIZE);
        defer self.allocator.free(lut);
        self.brdf_lut = try self.newImage(.{ .label = "brdf lut", .width = layout.BRDF_LUT_SIZE, .height = layout.BRDF_LUT_SIZE, .format = .rgba8_unorm, .usage = .{ .texture_binding = true, .copy_dst = true } });
        try self.upload(self.brdf_lut, 0, layout.BRDF_LUT_SIZE, layout.BRDF_LUT_SIZE, lut, 4);

        // LTC table (16x32 RGBA32F). It is optional: a failure leaves area lights on the quadrature path.
        if (ltc_table.len == 16 * 32 * 16) {
            if (self.newImage(.{ .label = "ltc", .width = 16, .height = 32, .format = .rgba32_float, .usage = .{ .texture_binding = true, .copy_dst = true } })) |image| {
                self.upload(image, 0, 16, 32, ltc_table, 16) catch {};
                self.ltc = image;
            } else |_| {}
        }

        self.env_prefilter = try self.newImage(.{ .label = "env prefilter", .width = layout.ENV_W, .height = layout.ENV_H, .mip_levels = layout.ENV_MIPS, .format = .rgba16_float, .usage = .{ .texture_binding = true, .copy_dst = true } });

        const storage: gpu.BufferUsage = .{ .storage = true, .copy_dst = true };
        self.cluster_lights = try self.newBuffer(.{ .label = "cluster lights", .size = @sizeOf(layout.ClusterLightsBuffer), .usage = .{ .storage = true, .copy_dst = true, .copy_src = true } });
        self.cluster_grid = try self.newBuffer(.{ .label = "cluster grid", .size = cluster.CLUSTER_COUNT * @sizeOf(cluster.ClusterEntry), .usage = storage });
        self.cluster_indices = try self.newBuffer(.{ .label = "cluster indices", .size = 65536 * 4, .usage = storage });
        self.local_shadow_buf = try self.newBuffer(.{ .label = "local shadow", .size = @sizeOf(layout.LocalShadowBuffer), .usage = storage });
        self.histogram = try self.newBuffer(.{ .label = "exposure histogram", .size = 66 * 4, .usage = .{ .storage = true, .copy_dst = true } });
        const zeros = std.mem.zeroes([66 * 4]u8);
        try self.device.writeBuffer(self.histogram, 0, &zeros);

        self.dummy_ubo = try self.newBuffer(.{ .label = "custom dummy ubo", .size = 256, .usage = .{ .uniform = true, .copy_dst = true } });
        self.dummy_sbo = try self.newBuffer(.{ .label = "custom dummy sbo", .size = 256, .usage = .{ .storage = true, .copy_dst = true } });
        const zeros256 = std.mem.zeroes([256]u8);
        try self.device.writeBuffer(self.dummy_ubo, 0, &zeros256);
        try self.device.writeBuffer(self.dummy_sbo, 0, &zeros256);
        const rect_bytes = render_3d.pbr.feature_slot_count * 16;
        self.feature_rects = try self.newBuffer(.{ .label = "feature rects", .size = rect_bytes, .usage = .{ .storage = true, .copy_dst = true } });
        const rect_zeros = try self.allocator.alloc(u8, rect_bytes);
        defer self.allocator.free(rect_zeros);
        @memset(rect_zeros, 0);
        try self.device.writeBuffer(self.feature_rects, 0, rect_zeros);
    }

    /// True when the adapter can hold the five colour attachments of the transport lit pass.
    pub fn supportsScreenTransport(self: *const Gpu) bool {
        const limits = self.device.capabilities().limits;
        return screen_transport.supportsPbrColorAttachments(limits.max_color_attachments, limits.max_color_attachment_bytes_per_sample);
    }

    /// Creates the morph target layouts and shader modules on the first morph draw.
    pub fn ensureMorph(self: *Gpu) !*Morph {
        if (self.morph_gpu) |*m| return m;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const l_vs_pbr = try self.newLayout(&.{
            ubo(0, @sizeOf(layout.PbrVertUniforms), vert),
            sbo(1, true, vert),
            sbo(2, true, vert),
            sbo(3, true, vert),
        });
        const l_vs_shadow = try self.newLayout(&.{ ubo(0, 80, vert), sbo(1, true, vert), sbo(2, true, vert), sbo(3, true, vert) });
        const morph: Morph = .{
            .l_vs_pbr = l_vs_pbr,
            .l_vs_shadow = l_vs_shadow,
            .m_pbr_vs = try self.newShader("pbr skinned morph vs", sh.pbr_skinned_morph_vs),
            .m_shadow_vs = try self.newShader("shadow skinned morph vs", sh.shadow_skinned_morph_vs),
            .pbr_pl = try self.newPipelineLayout(&.{ self.l_material, l_vs_pbr, self.l_frame, self.l_fs_pbr }),
            .shadow_pl = try self.newPipelineLayout(&.{ self.l_empty, l_vs_shadow }),
            .mask_pl = try self.newPipelineLayout(&.{ self.l_empty, l_vs_shadow, self.l_mask_tex, self.l_mask_params }),
            .shadow_mask_fs = try self.newShader("shadow mask fs (morph)", sh.shadow_mask_fs),
        };
        self.morph_gpu = morph;
        return &self.morph_gpu.?;
    }

    /// Index of a lit morph pipeline variant in `Morph.lit`.
    pub fn morphLitIndex(double_sided: bool, alpha_blend: bool, depth_equal_ok: bool, transport: bool, motion: bool) usize {
        return @as(usize, @intFromBool(double_sided)) |
            (@as(usize, @intFromBool(alpha_blend)) << 1) |
            (@as(usize, @intFromBool(depth_equal_ok)) << 2) |
            (@as(usize, @intFromBool(transport)) << 3) |
            (@as(usize, @intFromBool(motion)) << 4);
    }

    /// Lit pipeline of the morph path with the same render state as the matching skinned pipeline.
    /// Transport variants require `ensureScreen` to have run.
    pub fn morphLitPipeline(self: *Gpu, double_sided: bool, alpha_blend: bool, depth_equal_ok: bool, transport: bool, motion: bool) !gpu.RenderPipelineHandle {
        const m = try self.ensureMorph();
        const index = morphLitIndex(double_sided, alpha_blend, depth_equal_ok, transport, motion);
        if (m.lit[index]) |p| return p;
        const fs = if (transport) (self.m_pbr_screen_fs orelse return error.ScreenTransportNotReady) else self.m_pbr_fs;
        const p = try self.pbrPipelineWithBuffers(m.pbr_pl, m.m_pbr_vs, fs, &lit_skinned_mesh_vertex_buffers, double_sided, alpha_blend, depth_equal_ok, transport, motion);
        m.lit[index] = p;
        return p;
    }

    /// Depth-only pipeline of the morph path (shadow maps and depth prepass), with the same render state as
    /// the matching skinned depth pipeline.
    pub fn morphDepthPipeline(self: *Gpu, alpha_mask: bool, double_sided: bool) !gpu.RenderPipelineHandle {
        const m = try self.ensureMorph();
        const index = @as(usize, @intFromBool(alpha_mask)) * 2 + @intFromBool(double_sided);
        if (m.depth[index]) |p| return p;
        const p = try self.newRender(.{
            .label = "shadow skinned morph",
            .layout = if (alpha_mask) m.mask_pl else m.shadow_pl,
            .shader = m.m_shadow_vs,
            .fragment_shader = if (alpha_mask) m.shadow_mask_fs else self.m_shadow_fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .vertex_buffers = &skinned_mesh_vertex_buffers,
            .color_targets = &.{},
            .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
            .cull_mode = if (double_sided) .none else .back,
        });
        m.depth[index] = p;
        return p;
    }

    /// Builds the screen-transport pipelines the first time a view enables SSR/SSGI.
    pub fn ensureScreen(self: *Gpu, ring_buffer: gpu.BufferHandle) !*const Screen {
        if (self.screen_gpu) |*s| return s;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const f = frag;
        const c = comp;
        const pbr_vs = try self.newShader("pbr vs (transport)", sh.pbr_vs);
        const pbr_skinned_vs = try self.newShader("pbr skinned vs (transport)", sh.pbr_skinned_vs);
        const pbr_fs_source = try shader_source.compose(self.allocator, shader_source.common_prefix, sh.pbr_screen_fs);
        defer self.allocator.free(pbr_fs_source);
        const pbr_fs = try self.newShader("pbr fs (transport)", pbr_fs_source);
        self.m_pbr_screen_fs = pbr_fs;
        const pbr_pl = try self.newPipelineLayout(&.{ self.l_material, self.l_vs_pbr, self.l_frame, self.l_fs_pbr });
        const pbr_skinned_pl = try self.newPipelineLayout(&.{ self.l_material, self.l_vs_pbr_skinned, self.l_frame, self.l_fs_pbr });
        self.pbr_custom_skinned_pl = try self.newPipelineLayout(&.{ self.l_material_custom, self.l_vs_pbr_skinned, self.l_frame, self.l_fs_pbr });
        const l_resolve = try self.newLayout(&.{
            tex(0, .float, f),        samp(32, .filtering, f),
            tex(1, .unfilterable, f), samp(33, .non_filtering, f),
            tex(2, .unfilterable, f), samp(34, .non_filtering, f),
            tex(3, .unfilterable, f), samp(35, .non_filtering, f),
            tex(4, .unfilterable, f), samp(36, .non_filtering, f),
            tex(5, .float, f),        samp(37, .filtering, f),
            sbo(6, true, f),          tex(7, .unfilterable, f),
            tex(8, .unfilterable, f), tex(9, .unfilterable, f),
        });
        const l_u_resolve = try self.newLayout(&.{ubo(0, @sizeOf(screen_transport.Params), f)});
        const l_composite = try self.newLayout(&.{
            tex(0, .unfilterable, f),
            tex(1, .unfilterable, f),
            tex(2, .unfilterable, f),
            tex(3, .depth, f),
            tex(4, .unfilterable, f),
        });
        const l_u_composite = try self.newLayout(&.{ubo(0, @sizeOf(screen_transport.CompositeParams), f)});
        const l_reduce_depth = try self.newLayout(&.{ tex(0, .unfilterable, c), samp(32, .non_filtering, c) });
        const l_reduce_bounds = try self.newLayout(&.{sbo(0, false, c)});
        const l_u_reduce = try self.newLayout(&.{ubo(0, @sizeOf(screen_transport.ReduceParams), c)});
        const reduce_pl = try self.newPipelineLayout(&.{ l_reduce_depth, l_reduce_bounds, l_u_reduce });
        self.screen_gpu = .{
            .pbr_opaque = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, false, true, true),
            .pbr_double_sided = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, false, true, true),
            .pbr_blend = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, true, false, true, true),
            .pbr_reuse = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, false, false, true, true, true),
            .pbr_reuse_double_sided = try self.pbrPipeline(pbr_pl, pbr_vs, pbr_fs, true, false, true, true, true),
            .pbr_skinned_opaque = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, false, true, true),
            .pbr_skinned_double_sided = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, false, true, true),
            .pbr_skinned_blend = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, true, false, true, true),
            .pbr_skinned_reuse = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, false, false, true, true, true),
            .pbr_skinned_reuse_double_sided = try self.pbrPipelineWithBuffers(pbr_skinned_pl, pbr_skinned_vs, pbr_fs, &lit_skinned_mesh_vertex_buffers, true, false, true, true, true),
            .resolve = try self.newRender(.{
                .label = "screen transport",
                .layout = try self.newPipelineLayout(&.{ l_resolve, l_u_resolve }),
                .shader = self.m_fullscreen_vs,
                .fragment_shader = try self.newShader("screen transport fs", sh.screen_transport_fs),
                .vertex_entry = "main",
                .fragment_entry = "main",
                .color_targets = &.{ .{ .format = hdr_format }, .{ .format = hdr_format }, .{ .format = hdr_format }, .{ .format = hdr_format } },
            }),
            .composite = try self.fullscreen("screen transport composite", sh.screen_transport_composite_fs, &.{ l_composite, l_u_composite }, hdr_format, .none),
            .reduce = try self.newCompute(.{ .label = "hiz reduce", .layout = reduce_pl, .shader = try self.newShader("hiz reduce", sh.hiz_reduce_cs), .entry = "main" }),
            .l_resolve = l_resolve,
            .l_composite = l_composite,
            .l_reduce_depth = l_reduce_depth,
            .l_reduce_bounds = l_reduce_bounds,
            .g_u_resolve = try self.ringGroup(l_u_resolve, ring_buffer, @sizeOf(screen_transport.Params)),
            .g_u_composite = try self.ringGroup(l_u_composite, ring_buffer, @sizeOf(screen_transport.CompositeParams)),
            .g_u_reduce = try self.ringGroup(l_u_reduce, ring_buffer, @sizeOf(screen_transport.ReduceParams)),
        };
        return &self.screen_gpu.?;
    }

    /// Builds the volumetric pipelines the first time fog is rendered.
    pub fn ensureVolumetric(self: *Gpu, ring_buffer: gpu.BufferHandle) !*const Volumetric {
        if (self.volumetric_gpu) |*v| return v;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const f = frag;
        const l_fog = try self.newLayout(&.{ tex(0, .unfilterable, f), samp(32, .non_filtering, f), tex(1, .depth, f), samp(33, .comparison, f), tex(2, .depth, f), samp(34, .comparison, f) });
        const l_resolve = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f), tex(1, .float, f), samp(33, .filtering, f), tex(2, .unfilterable, f), samp(34, .non_filtering, f) });
        const l_composite = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f), tex(1, .unfilterable, f), samp(33, .non_filtering, f) });
        const l_froxel = try self.newLayout(&.{ tex(0, .float, f), samp(32, .filtering, f), tex(1, .unfilterable, f), samp(33, .non_filtering, f) });
        const l_u_fog = try self.newLayout(&.{ubo(0, @sizeOf(layout.VolFogParams), f)});
        const l_u_resolve = try self.newLayout(&.{ubo(0, @sizeOf(layout.VolResolveParams), f)});
        const l_u_composite = try self.newLayout(&.{ubo(0, @sizeOf(layout.VolCompositeParams), f)});
        const l_u_froxel = try self.newLayout(&.{ubo(0, @sizeOf(layout.FroxelIntegrateParams), f)});
        const composite_fs = try self.newShader("volumetric composite", sh.volumetric_composite_fs);
        const composite_pl = try self.newPipelineLayout(&.{ l_composite, l_u_composite });
        self.volumetric_gpu = .{
            // The ray march writes into a cleared target, so it does not need additive blending.
            .fog = try self.fullscreen("volumetric fog", sh.volumetric_fog_fs, &.{ l_fog, l_u_fog }, hdr_format, .none),
            .resolve = try self.fullscreen("volumetric resolve", sh.volumetric_resolve_fs, &.{ l_resolve, l_u_resolve }, hdr_format, .none),
            .composite = try self.fullscreenWith("volumetric composite", composite_fs, composite_pl, hdr_format, .additive),
            .transmittance = try self.fullscreenWith("volumetric transmittance", composite_fs, composite_pl, hdr_format, .multiply),
            .froxel = try self.fullscreen("froxel integrate", sh.froxel_integrate_fs, &.{ l_froxel, l_u_froxel }, hdr_format, .none),
            .l_fog = l_fog,
            .l_resolve = l_resolve,
            .l_composite = l_composite,
            .l_froxel = l_froxel,
            .g_u_fog = try self.ringGroup(l_u_fog, ring_buffer, @sizeOf(layout.VolFogParams)),
            .g_u_resolve = try self.ringGroup(l_u_resolve, ring_buffer, @sizeOf(layout.VolResolveParams)),
            .g_u_composite = try self.ringGroup(l_u_composite, ring_buffer, @sizeOf(layout.VolCompositeParams)),
            .g_u_froxel = try self.ringGroup(l_u_froxel, ring_buffer, @sizeOf(layout.FroxelIntegrateParams)),
        };
        return &self.volumetric_gpu.?;
    }

    /// Bind group exposing `size` bytes of the uniform ring through a dynamic-offset binding.
    pub fn ringGroup(self: *Gpu, lay: gpu.BindGroupLayoutHandle, ring_buffer: gpu.BufferHandle, size: u64) !gpu.BindGroupHandle {
        return self.newBindGroup(.{ .layout = lay, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = ring_buffer, .size = size } } }} });
    }

    /// Builds the exposure compute pipelines the first time automatic exposure is used.
    pub fn ensureExposure(self: *Gpu, ring_buffer: gpu.BufferHandle) !*const Exposure {
        if (self.exposure_gpu) |*e| return e;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const c = comp;
        const l_hdr = try self.newLayout(&.{tex(0, .unfilterable, c)});
        const l_hist_buf = try self.newLayout(&.{sbo(0, false, c)});
        const l_adapt_out = try self.newLayout(&.{
            .{ .binding = 0, .visibility = c, .kind = .{ .storage_texture = .{ .access = .write_only, .format = .r32_float } } },
            sbo(1, false, c),
        });
        const l_u_hist = try self.newLayout(&.{ubo(0, @sizeOf(layout.HistParams), c)});
        const l_u_adapt = try self.newLayout(&.{ubo(0, @sizeOf(layout.AdaptParams), c)});
        const hist_pl = try self.newPipelineLayout(&.{ l_hdr, l_hist_buf, l_u_hist });
        const adapt_pl = try self.newPipelineLayout(&.{ self.l_empty, l_adapt_out, l_u_adapt });
        const hist = try self.newCompute(.{ .label = "exposure histogram", .layout = hist_pl, .shader = try self.newShader("exposure hist", sh.exposure_hist_cs), .entry = "main" });
        const adapt = try self.newCompute(.{ .label = "exposure adapt", .layout = adapt_pl, .shader = try self.newShader("exposure adapt", sh.exposure_adapt_cs), .entry = "main" });
        self.exposure_gpu = .{
            .hist = hist,
            .adapt = adapt,
            .l_hist_hdr = l_hdr,
            .g_hist_buffer = try self.newBindGroup(.{ .layout = l_hist_buf, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.histogram } } }} }),
            .g_adapt_out = try self.newBindGroup(.{ .layout = l_adapt_out, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = self.exposure.view } },
                .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = self.histogram } } },
            } }),
            .g_hist_uniform = try self.newBindGroup(.{ .layout = l_u_hist, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = ring_buffer, .size = @sizeOf(layout.HistParams) } } }} }),
            .g_adapt_uniform = try self.newBindGroup(.{ .layout = l_u_adapt, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = ring_buffer, .size = @sizeOf(layout.AdaptParams) } } }} }),
        };
        return &self.exposure_gpu.?;
    }

    /// Builds the TAA resolve pipeline on first use.
    pub fn ensureTaa(self: *Gpu, ring_buffer: gpu.BufferHandle) !*const Taa {
        if (self.taa_gpu) |*taa| return taa;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const f = frag;
        const l_resolve = try self.newLayout(&.{
            tex(0, .float, f), samp(32, .filtering, f),
            tex(1, .float, f), samp(33, .filtering, f),
            tex(2, .float, f), samp(34, .filtering, f),
            tex(3, .depth, f), tex(4, .unfilterable, f),
        });
        const l_u_resolve = try self.newLayout(&.{ubo(0, @sizeOf(layout.TaaParams), f)});
        const resolve_pl = try self.newPipelineLayout(&.{ l_resolve, l_u_resolve });
        const fs = try self.newShader("taa resolve", sh.taa_resolve_fs);
        const resolve = try self.newRender(.{
            .label = "taa resolve",
            .layout = resolve_pl,
            .shader = self.m_fullscreen_vs,
            .fragment_shader = fs,
            .vertex_entry = "main",
            .fragment_entry = "main",
            .color_targets = &.{ .{ .format = hdr_format }, .{ .format = .r32_float } },
        });
        self.taa_gpu = .{
            .resolve = resolve,
            .l_resolve = l_resolve,
            .g_u_resolve = try self.ringGroup(l_u_resolve, ring_buffer, @sizeOf(layout.TaaParams)),
        };
        return &self.taa_gpu.?;
    }

    /// Builds the optional motion blur and depth-of-field pipelines on first use.
    pub fn ensurePostEffects(self: *Gpu, ring_buffer: gpu.BufferHandle) !*const PostEffects {
        if (self.post_effects) |*effects| return effects;
        const checkpoint = self.tracked.items.len;
        errdefer self.rollbackTracked(checkpoint);
        const f = frag;
        const l_motion = try self.newLayout(&.{
            tex(0, .unfilterable, f),
            tex(1, .unfilterable, f),
            tex(2, .depth, f),
        });
        const l_motion_u = try self.newLayout(&.{ubo(0, @sizeOf(layout.MotionBlurParams), f)});
        const motion_pl = try self.newPipelineLayout(&.{ l_motion, l_motion_u });
        const motion_blur = try self.newRender(.{
            .label = "motion blur",
            .layout = motion_pl,
            .shader = self.m_fullscreen_vs,
            .fragment_shader = try self.newShader("motion blur fs", sh.motion_blur_fs),
            .vertex_entry = "main",
            .fragment_entry = "main",
            .color_targets = &.{.{ .format = hdr_format }},
        });
        const l_dof = try self.newLayout(&.{ tex(0, .unfilterable, f), tex(1, .depth, f) });
        const l_dof_u = try self.newLayout(&.{ubo(0, @sizeOf(layout.DepthOfFieldParams), f)});
        const dof_pl = try self.newPipelineLayout(&.{ l_dof, l_dof_u });
        const depth_of_field = try self.newRender(.{
            .label = "depth of field",
            .layout = dof_pl,
            .shader = self.m_fullscreen_vs,
            .fragment_shader = try self.newShader("depth of field fs", sh.depth_of_field_fs),
            .vertex_entry = "main",
            .fragment_entry = "main",
            .color_targets = &.{.{ .format = hdr_format }},
        });
        self.post_effects = .{
            .motion_blur = motion_blur,
            .l_motion = l_motion,
            .g_u_motion = try self.ringGroup(l_motion_u, ring_buffer, @sizeOf(layout.MotionBlurParams)),
            .depth_of_field = depth_of_field,
            .l_dof = l_dof,
            .g_u_dof = try self.ringGroup(l_dof_u, ring_buffer, @sizeOf(layout.DepthOfFieldParams)),
        };
        return &self.post_effects.?;
    }

    /// Returns the post-process pipeline for `format`, rebuilding it if the target format changed.
    pub fn postfxFor(self: *Gpu, format: gpu.TextureFormat) !gpu.RenderPipelineHandle {
        if (self.postfx) |existing| {
            if (self.postfx_format == format) return existing;
            self.device.destroyRenderPipeline(existing);
            self.untrackRender(existing);
            self.postfx = null;
        }
        const pipeline = try self.fullscreenWith("postfx", self.m_postfx_fs, self.postfx_pl, format, .none);
        self.postfx = pipeline;
        self.postfx_format = format;
        return pipeline;
    }

    const error_fallback_fs =
        \\struct FragOut {
        \\    @location(0) color: vec4<f32>,
        \\    @location(1) motion: vec4<f32>,
        \\}
        \\@fragment
        \\fn main(@location(0) v_world_pos: vec3<f32>) -> FragOut {
        \\    let cell = floor(v_world_pos * 4.0);
        \\    let chk = ((i32(cell.x) + i32(cell.y) + i32(cell.z)) & 1) == 0;
        \\    let col = select(vec3<f32>(0.08, 0.02, 0.08), vec3<f32>(1.0, 0.0, 0.85), chk);
        \\    return FragOut(vec4<f32>(col, 1.0), vec4<f32>(0.0));
        \\}
    ;

    /// Options controlling custom material pipeline compilation across forward, shadow, and prepass passes.
    pub const CustomPipelineOptions = struct {
        vs_wgsl: ?[]const u8 = null,
        fs_wgsl: ?[]const u8 = null,
        vertex_entry: []const u8 = "main",
        fragment_entry: []const u8 = "main",
        bindings: []const materials.BindingDesc = &.{},
        bindings_hash: u64 = 0,
        pass_kind: materials.PassKind = .forward,
        pipeline_state: materials.MaterialPipelineState = .{},
        double_sided_fallback: bool = false,
        blend_fallback: bool = false,
        reuse_depth: bool = false,
        is_skinned: bool = false,
        transport: bool = false,
        motion_vectors: bool = false,
        instanced: bool = false,
    };

    /// Computes a deterministic 64-bit hash over `bindings` matching `MaterialSpecializationKey.fromDescriptor`.
    pub fn hashBindings(bindings: []const materials.BindingDesc) u64 {
        if (bindings.len == 0) return 0;
        var bh = std.hash.Wyhash.init(0x42494E44);
        for (bindings) |b| {
            bh.update(std.mem.asBytes(&b.group));
            bh.update(std.mem.asBytes(&b.binding));
            bh.update(std.mem.asBytes(&@backingInt(b.kind)));
            bh.update(std.mem.asBytes(&b.min_size));
            bh.update(std.mem.asBytes(&b.visibility.vertex));
            bh.update(std.mem.asBytes(&b.visibility.fragment));
            bh.update(std.mem.asBytes(&b.visibility.compute));
            bh.update(std.mem.asBytes(&@backingInt(b.texture_dimension)));
        }
        return bh.final();
    }

    /// Converts a compute binding without PBR's dynamic uniform offset convention.
    pub fn toComputeLayoutEntry(b: materials.BindingDesc) !gpu.BindGroupLayoutEntry {
        var entry = try toGpuLayoutEntry(b);
        if (b.kind == .uniform_buffer) {
            entry.kind.buffer.has_dynamic_offset = false;
        }
        return entry;
    }

    /// Converts a `materials.BindingDesc` into a backend-neutral `gpu.BindGroupLayoutEntry`.
    pub fn toGpuLayoutEntry(b: materials.BindingDesc) !gpu.BindGroupLayoutEntry {
        const stages: gpu.ShaderStages = .{
            .vertex = b.visibility.vertex,
            .fragment = b.visibility.fragment,
            .compute = b.visibility.compute,
        };
        const kind: gpu.BindingKind = switch (b.kind) {
            .uniform_buffer => .{ .buffer = .{
                .type = .uniform,
                .has_dynamic_offset = (b.group == 0 and b.binding == 3),
                .min_binding_size = b.min_size,
            } },
            .sampled_texture => .{ .texture = .{
                .sample_type = .float,
                .view_dimension = switch (b.texture_dimension) {
                    .d2 => .d2,
                    .d2_array => .d2_array,
                    .cube => .cube,
                    .cube_array => .cube_array,
                    .d3 => .d3,
                },
                .multisampled = false,
            } },
            .sampler => .{ .sampler = .{ .type = .filtering } },
            .read_only_storage_buffer => .{ .buffer = .{
                .type = .read_only_storage,
                .has_dynamic_offset = false,
                .min_binding_size = b.min_size,
            } },
            .storage_buffer => .{ .buffer = .{
                .type = .storage,
                .has_dynamic_offset = false,
                .min_binding_size = b.min_size,
            } },
            .storage_texture => .{ .storage_texture = .{
                .access = switch (b.access orelse .write_only) {
                    .read_only => .read_only,
                    .write_only => .write_only,
                    .read_write => .read_write,
                },
                .format = switch (b.texture_format orelse .rgba16_float) {
                    .rgba8_unorm, .rgba8_snorm => .rgba8_unorm,
                    .rgba16_float => .rgba16_float,
                    .rgba32_float => .rgba32_float,
                    .r32_float => .r32_float,
                    .r32_uint => .r32_uint,
                    .rg32_float => .rg32_float,
                    .bgra8_unorm => .bgra8_unorm,
                },
                .view_dimension = .d2,
            } },
        };
        return .{ .binding = b.binding, .visibility = stages, .kind = kind };
    }

    fn hasWgslFn(wgsl: []const u8, name: []const u8) bool {
        if (name.len == 0) return false;
        var pos: usize = 0;
        while (std.mem.indexOfPos(u8, wgsl, pos, "fn")) |fn_idx| {
            const before_ok = fn_idx == 0 or (!std.ascii.isAlphanumeric(wgsl[fn_idx - 1]) and wgsl[fn_idx - 1] != '_');
            var p = fn_idx + 2;
            const has_ws = p < wgsl.len and (wgsl[p] == ' ' or wgsl[p] == '\t' or wgsl[p] == '\n' or wgsl[p] == '\r');
            if (before_ok and has_ws) {
                while (p < wgsl.len and (wgsl[p] == ' ' or wgsl[p] == '\t' or wgsl[p] == '\n' or wgsl[p] == '\r')) : (p += 1) {}
                if (p + name.len <= wgsl.len and std.mem.eql(u8, wgsl[p .. p + name.len], name)) {
                    const after = p + name.len;
                    if (after < wgsl.len and (wgsl[after] == '(' or wgsl[after] == ' ' or wgsl[after] == '\t')) {
                        return true;
                    }
                }
            }
            pos = fn_idx + 2;
        }
        return false;
    }

    /// Resolves the effective WGSL entry point, defaulting empty strings to `"main"` and falling back to
    /// `"main"` when a custom shader defines `fn main` instead of the default `vs_main` / `fs_main` name.
    pub fn resolveEntryPoint(wgsl: []const u8, requested: []const u8) []const u8 {
        if (requested.len == 0) return "main";
        if (hasWgslFn(wgsl, requested)) return requested;
        if (!std.mem.eql(u8, requested, "main") and hasWgslFn(wgsl, "main")) return "main";
        return requested;
    }

    /// Returns or creates the group-0 `BindGroupLayoutHandle` for custom material `bindings`.
    /// Falls back to `l_material_custom` when `bindings.len == 0`.
    pub fn getOrCreateCustomBindGroupLayout(
        self: *Gpu,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
    ) !gpu.BindGroupLayoutHandle {
        if (bindings.len == 0) return self.l_material_custom;
        const effective_hash = if (bindings_hash != 0) bindings_hash else hashBindings(bindings);
        if (self.custom_bind_group_layouts.get(effective_hash)) |cached| return cached;

        const f = frag;
        var entries: std.ArrayList(gpu.BindGroupLayoutEntry) = .empty;
        defer entries.deinit(self.allocator);
        try entries.appendSlice(self.allocator, &.{
            tex(0, .float, f), samp(32, .filtering, f),
            tex(1, .float, f), samp(33, .filtering, f),
            tex(2, .float, f), samp(34, .filtering, f),
            tex(8, .float, f), samp(40, .filtering, f),
            tex(9, .float, f), samp(41, .filtering, f),
            tex(20, .float, f), samp(47, .filtering, f),
            sbo(21, true, f),
        });
        var has_g0_b3 = false;
        for (bindings) |b| {
            if (b.group == 0 and b.binding == 3) {
                has_g0_b3 = true;
                break;
            }
        }
        if (!has_g0_b3) {
            try entries.append(self.allocator, ubo(3, 0, .{ .vertex = true, .fragment = true }));
        }
        for (bindings) |b| {
            if (b.group != 0) continue;
            try entries.append(self.allocator, try toGpuLayoutEntry(b));
        }
        const bgl = try self.newLayout(entries.items);
        try self.custom_bind_group_layouts.put(self.allocator, effective_hash, bgl);
        return bgl;
    }

    /// Returns or creates a cached `BindGroupLayoutHandle` for group `1..3` combining standard
    /// pass bindings with any custom material `bindings` declared for that group.
    pub fn getOrCreateCustomGroupLayout(
        self: *Gpu,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        group: u32,
        is_skinned: bool,
        pass_kind: materials.PassKind,
    ) !gpu.BindGroupLayoutHandle {
        const is_depth_pass = pass_kind == .shadow_pass or pass_kind == .depth_prepass;
        var has_group_bindings = false;
        for (bindings) |b| {
            if (b.group == group) {
                has_group_bindings = true;
                break;
            }
        }
        if (!has_group_bindings) {
            return switch (group) {
                1 => if (is_depth_pass)
                    (if (is_skinned) self.l_vs_shadow_skinned else self.l_vs_shadow)
                else
                    (if (is_skinned) self.l_vs_pbr_skinned else self.l_vs_pbr),
                2 => if (is_depth_pass) self.l_mask_tex else self.l_frame,
                3 => if (is_depth_pass) self.l_mask_params else self.l_fs_pbr,
                else => self.l_empty,
            };
        }
        const effective_hash = if (bindings_hash != 0) bindings_hash else hashBindings(bindings);
        const key = CustomGroupLayoutKey{
            .bindings_hash = effective_hash,
            .group = group,
            .is_skinned = is_skinned,
            .pass_kind = if (is_depth_pass) .shadow_pass else .forward,
        };
        if (self.custom_group_layouts.get(key)) |cached| return cached;

        var entries: std.ArrayList(gpu.BindGroupLayoutEntry) = .empty;
        defer entries.deinit(self.allocator);
        switch (group) {
            1 => {
                if (is_depth_pass) {
                    if (is_skinned) {
                        try entries.appendSlice(self.allocator, &.{ ubo(0, 80, vert), sbo(1, true, vert) });
                    } else {
                        try entries.append(self.allocator, ubo(0, 64, vert));
                    }
                } else {
                    if (is_skinned) {
                        try entries.appendSlice(self.allocator, &.{ ubo(0, @sizeOf(layout.PbrVertUniforms), vert), sbo(1, true, vert) });
                    } else {
                        try entries.append(self.allocator, ubo(0, @sizeOf(layout.PbrVertUniforms), vert));
                    }
                }
            },
            2 => {
                if (is_depth_pass) {
                    try entries.appendSlice(self.allocator, &.{ tex(0, .float, frag), samp(32, .filtering, frag) });
                } else {
                    const f = frag;
                    try entries.appendSlice(self.allocator, &.{
                        tex(3, .depth, f),         samp(35, .comparison, f),
                        tex(4, .float, f),         samp(36, .filtering, f),
                        tex(5, .float, f),         samp(37, .filtering, f),
                        tex(6, .float, f),         samp(38, .filtering, f),
                        tex(7, .depth, f),         samp(39, .comparison, f),
                        tex(10, .unfilterable, f), samp(42, .non_filtering, f),
                        tex(11, .unfilterable, f), samp(43, .non_filtering, f),
                        tex(12, .float, f),        samp(44, .filtering, f),
                        tex(13, .unfilterable, f), samp(45, .non_filtering, f),
                        sbo(14, true, f),          sbo(15, true, f),
                        sbo(16, true, f),          sbo(17, true, f),
                        tex(18, .float, f),        samp(46, .filtering, f),
                        tex(19, .depth, f),
                    });
                }
            },
            3 => {
                if (is_depth_pass) {
                    try entries.append(self.allocator, ubo(0, @sizeOf(layout.ShadowMaskParams), frag));
                } else {
                    try entries.append(self.allocator, ubo(0, @sizeOf(layout.PbrFragUniforms), frag));
                }
            },
            else => {},
        }
        for (bindings) |b| {
            if (b.group != group) continue;
            try entries.append(self.allocator, try toGpuLayoutEntry(b));
        }
        const bgl = try self.newLayout(entries.items);
        try self.custom_group_layouts.put(self.allocator, key, bgl);
        return bgl;
    }

    /// Returns or creates a `PipelineLayoutHandle` specialized by `bindings_hash`, `is_skinned`, and `pass_kind`
    /// across bind groups 0..3. Uses `pbr_custom_pl` / `pbr_custom_skinned_pl` when `bindings.len == 0` for forward passes.
    pub fn getOrCreateCustomPipelineLayout(
        self: *Gpu,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        is_skinned: bool,
        pass_kind: materials.PassKind,
    ) !gpu.PipelineLayoutHandle {
        const is_depth_pass = pass_kind == .shadow_pass or pass_kind == .depth_prepass;
        if (bindings.len == 0 and !is_depth_pass) {
            return if (is_skinned) self.pbr_custom_skinned_pl else self.pbr_custom_pl;
        }
        const effective_hash = if (bindings.len == 0) 0 else if (bindings_hash != 0) bindings_hash else hashBindings(bindings);
        const key = CustomPipelineLayoutKey{
            .bindings_hash = effective_hash,
            .is_skinned = is_skinned,
            .pass_kind = if (is_depth_pass) .shadow_pass else .forward,
        };
        if (self.custom_pipeline_layouts.get(key)) |cached| return cached;

        const g0 = if (bindings.len == 0 and is_depth_pass)
            self.l_empty
        else
            try self.getOrCreateCustomBindGroupLayout(effective_hash, bindings);
        const g1 = try self.getOrCreateCustomGroupLayout(effective_hash, bindings, 1, is_skinned, pass_kind);
        const g2 = try self.getOrCreateCustomGroupLayout(effective_hash, bindings, 2, is_skinned, pass_kind);
        const g3 = try self.getOrCreateCustomGroupLayout(effective_hash, bindings, 3, is_skinned, pass_kind);
        const pl = try self.newPipelineLayout(&.{ g0, g1, g2, g3 });
        try self.custom_pipeline_layouts.put(self.allocator, key, pl);
        return pl;
    }

    /// Converts live `device.capabilities().limits` into `materials.DeviceLimits` with safe defaults.
    pub fn deviceLimits(device: gpu.GpuDevice) materials.DeviceLimits {
        const l = device.capabilities().limits;
        return .{
            .max_bind_groups = if (l.max_bind_groups > 0) l.max_bind_groups else 4,
            .max_bindings_per_group = if (l.max_bindings_per_bind_group > 0) l.max_bindings_per_bind_group else 16,
            .max_uniform_buffer_size = if (l.max_uniform_buffer_binding_size > 0) l.max_uniform_buffer_binding_size else 65536,
            .min_uniform_offset_alignment = if (l.min_uniform_buffer_offset_alignment > 0) l.min_uniform_buffer_offset_alignment else 256,
        };
    }

    /// Reconciles `requested` material limits against `device` capabilities.
    pub fn reconcileDeviceLimits(device: gpu.GpuDevice, requested: materials.DeviceLimits) materials.DeviceLimits {
        return requested.reconcile(deviceLimits(device));
    }

    /// Reconciles `requested` material limits against `GraphicsDeviceService` when a GPU device is active.
    pub fn reconcileServiceLimits(service: *const graphics.GraphicsDeviceService, requested: materials.DeviceLimits) materials.DeviceLimits {
        const dev = service.gpu_device orelse return requested;
        return reconcileDeviceLimits(dev, requested);
    }

    /// Validates `mat_desc` against the reconciled device limits of `device`.
    pub fn validateMaterialForDevice(device: gpu.GpuDevice, mat_desc: materials.MaterialDescriptor) !void {
        try materials.validateDescriptor(mat_desc, deviceLimits(device));
    }

    /// Attempts to compile a custom material render pipeline without falling back on error,
    /// allowing callers to preserve the last valid revision on hot-reload failure.
    pub fn tryCompileCustomPipeline(self: *Gpu, opts: CustomPipelineOptions) !gpu.RenderPipelineHandle {
        const pl = if (opts.instanced) self.pbr_custom_instanced_pl else try self.getOrCreateCustomPipelineLayout(opts.bindings_hash, opts.bindings, opts.is_skinned, opts.pass_kind);
        const depth_pass = opts.pass_kind == .shadow_pass or opts.pass_kind == .depth_prepass;
        const vbufs = if (opts.is_skinned)
            (if (depth_pass) &skinned_mesh_vertex_buffers else &lit_skinned_mesh_vertex_buffers)
        else
            (if (depth_pass) &mesh_vertex_buffers else &lit_mesh_vertex_buffers);
        const cull_mode: gpu.CullMode = if (opts.double_sided_fallback) .none else switch (opts.pipeline_state.cull) {
            .none => .none,
            .front => .front,
            .back => .back,
        };

        if (opts.pass_kind == .shadow_pass or opts.pass_kind == .depth_prepass) {
            const default_vs = if (opts.is_skinned) self.m_shadow_skinned_vs else self.m_shadow_vs;
            var composed_vs: ?[]u8 = null;
            defer if (composed_vs) |buf| self.allocator.free(buf);
            var vs_mod = default_vs;
            var vs_entry: []const u8 = "main";
            if (opts.vs_wgsl) |src| {
                if (shader_source.isHookOnlyVertexShader(src)) {
                    const base_vs = if (opts.is_skinned) sh.shadow_skinned_vs else sh.shadow_vs;
                    composed_vs = try shader_source.composeExtendedPbrVertex(self.allocator, base_vs, src);
                    vs_mod = try self.newShader("custom shadow vs (extended)", composed_vs.?);
                    vs_entry = "main";
                } else {
                    vs_mod = try self.newShader("custom shadow vs", src);
                    vs_entry = resolveEntryPoint(src, opts.vertex_entry);
                }
            }
            defer if (opts.vs_wgsl != null) self.destroyTemporaryShader(vs_mod);
            const fs_mod = if (opts.fs_wgsl) |src| try self.newShader("custom shadow fs", src) else self.m_shadow_fs;
            defer if (opts.fs_wgsl != null) self.destroyTemporaryShader(fs_mod);
            const fs_entry: ?[]const u8 = if (opts.fs_wgsl) |src| resolveEntryPoint(src, opts.fragment_entry) else "main";
            return self.newRender(.{
                .label = if (opts.pass_kind == .shadow_pass) "custom shadow" else "custom depth prepass",
                .layout = pl,
                .shader = vs_mod,
                .fragment_shader = fs_mod,
                .vertex_entry = vs_entry,
                .fragment_entry = fs_entry,
                .vertex_buffers = vbufs,
                .color_targets = &.{},
                .depth_stencil = .{ .format = depth_format, .depth_write = true, .depth_compare = .less },
                .cull_mode = cull_mode,
            });
        }

        const effective_blend: materials.BlendMode = if (opts.pipeline_state.blend != .none)
            opts.pipeline_state.blend
        else if (opts.blend_fallback)
            .alpha
        else
            .none;
        const blend_state: ?gpu.BlendState = switch (effective_blend) {
            .none => null,
            .alpha => gpu.BlendState.alpha_blend,
            .additive => .{
                .color = .{ .src_factor = .src_alpha, .dst_factor = .one, .operation = .add },
                .alpha = .{ .src_factor = .one, .dst_factor = .one, .operation = .add },
            },
            .multiply => .{
                .color = .{ .src_factor = .dst, .dst_factor = .zero, .operation = .add },
                .alpha = .{ .src_factor = .dst_alpha, .dst_factor = .zero, .operation = .add },
            },
        };
        const depth_write = opts.pipeline_state.depth_write and (effective_blend == .none);
        const default_vs = if (opts.instanced) self.m_pbr_instanced_vs else if (opts.is_skinned) self.m_pbr_skinned_vs else self.m_pbr_vs;
        const default_fs = if (opts.transport) (self.m_pbr_screen_fs orelse self.m_pbr_fs) else self.m_pbr_fs;

        var composed_vs: ?[]u8 = null;
        defer if (composed_vs) |buf| self.allocator.free(buf);
        var vs_mod = default_vs;
        var vs_entry: []const u8 = "main";
        if (opts.vs_wgsl) |src| {
            if (shader_source.isHookOnlyVertexShader(src)) {
                const base_vs = if (opts.instanced) sh.pbr_instanced_vs else if (opts.is_skinned) sh.pbr_skinned_vs else sh.pbr_vs;
                composed_vs = try shader_source.composeExtendedPbrVertex(self.allocator, base_vs, src);
                vs_mod = try self.newShader("custom vs (extended)", composed_vs.?);
                vs_entry = "main";
            } else {
                vs_mod = try self.newShader("custom vs", src);
                vs_entry = resolveEntryPoint(src, opts.vertex_entry);
            }
        }
        defer if (opts.vs_wgsl != null) self.destroyTemporaryShader(vs_mod);

        var composed_fs: ?[]u8 = null;
        defer if (composed_fs) |buf| self.allocator.free(buf);
        var fs_mod = default_fs;
        var fs_entry: []const u8 = "main";
        if (opts.fs_wgsl) |src| {
            if (shader_source.isHookOnlyFragmentShader(src)) {
                const raw_fs = if (opts.transport) sh.pbr_screen_fs else sh.pbr_fs;
                const prefixed = try shader_source.compose(self.allocator, shader_source.common_prefix, raw_fs);
                defer self.allocator.free(prefixed);
                composed_fs = try shader_source.composeExtendedPbrFragment(self.allocator, prefixed, src);
                fs_mod = try self.newShader("custom fs (extended)", composed_fs.?);
                fs_entry = "main";
            } else {
                fs_mod = try self.newShader("custom fs", src);
                fs_entry = resolveEntryPoint(src, opts.fragment_entry);
            }
        }
        defer if (opts.fs_wgsl != null) self.destroyTemporaryShader(fs_mod);

        const hdr_target: gpu.ColorTargetState = .{ .format = hdr_format, .blend = blend_state };
        const targets = [_]gpu.ColorTargetState{ hdr_target, .{ .format = .rgba16_float } };
        const transport_targets = [_]gpu.ColorTargetState{ hdr_target, .{ .format = .rgba32_float }, .{ .format = hdr_format }, .{ .format = hdr_format }, .{ .format = .rgba16_float } };
        return self.newRender(.{
            .label = "custom material",
            .layout = pl,
            .shader = vs_mod,
            .fragment_shader = fs_mod,
            .vertex_entry = vs_entry,
            .fragment_entry = fs_entry,
            .vertex_buffers = vbufs,
            .color_targets = if (opts.transport) &transport_targets else targets[0..if (opts.motion_vectors) 2 else 1],
            .depth_stencil = .{ .format = depth_format, .depth_write = depth_write, .depth_compare = if (opts.reuse_depth) .less_equal else .less },
            .cull_mode = cull_mode,
        });
    }

    /// Compiles the visible magenta/black checkerboard fallback pipeline when no valid revision exists.
    pub fn compileCustomErrorPipeline(
        self: *Gpu,
        reuse_depth: bool,
        is_skinned: bool,
        transport: bool,
        motion_vectors: bool,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
    ) !gpu.RenderPipelineHandle {
        const pl = try self.getOrCreateCustomPipelineLayout(bindings_hash, bindings, is_skinned, .forward);
        const vbufs = if (is_skinned) &lit_skinned_mesh_vertex_buffers else &lit_mesh_vertex_buffers;
        const default_vs = if (is_skinned) self.m_pbr_skinned_vs else self.m_pbr_vs;
        const err_fs = try self.newShader("custom error fs", error_fallback_fs);
        defer self.destroyTemporaryShader(err_fs);
        return self.pbrPipelineWithBuffers(pl, default_vs, err_fs, vbufs, true, false, reuse_depth, transport, motion_vectors);
    }

    /// Destroys a temporary `ShaderModuleHandle` immediately after pipeline creation and untracks it.
    pub fn destroyTemporaryShader(self: *Gpu, handle: gpu.ShaderModuleHandle) void {
        self.device.destroyShaderModule(handle);
        for (self.tracked.items, 0..) |item, i| switch (item) {
            .shader => |tracked| if (tracked.eql(handle)) {
                _ = self.tracked.orderedRemove(i);
                return;
            },
            else => {},
        };
    }

    /// Destroys a retired custom pipeline and removes it from the GPU tracker.
    pub fn destroyCustomPipeline(self: *Gpu, handle: gpu.RenderPipelineHandle) void {
        self.device.destroyRenderPipeline(handle);
        self.untrackRender(handle);
    }

    /// Removes a pipeline from the tracker after it was destroyed explicitly (format rebuilds).
    fn untrackRender(self: *Gpu, handle: gpu.RenderPipelineHandle) void {
        for (self.tracked.items, 0..) |item, i| switch (item) {
            .rp => |h| if (h.eql(handle)) {
                _ = self.tracked.orderedRemove(i);
                return;
            },
            else => {},
        };
    }
};

test "resolveEntryPoint falls back to main when custom shader defines fn main" {
    const wgsl_main =
        \\@vertex
        \\fn main(@location(0) pos: vec3<f32>) -> @builtin(position) vec4<f32> {
        \\    return vec4<f32>(pos, 1.0);
        \\}
    ;
    const wgsl_named =
        \\@vertex
        \\fn vs_custom(@location(0) pos: vec3<f32>) -> @builtin(position) vec4<f32> {
        \\    return vec4<f32>(pos, 1.0);
        \\}
    ;
    try std.testing.expectEqualStrings("main", Gpu.resolveEntryPoint(wgsl_main, ""));
    try std.testing.expectEqualStrings("main", Gpu.resolveEntryPoint(wgsl_main, "vs_main"));
    try std.testing.expectEqualStrings("vs_custom", Gpu.resolveEntryPoint(wgsl_named, "vs_custom"));
}

test "toGpuLayoutEntry maps custom BindingDesc kinds accurately" {
    const sbo_ro = try Gpu.toGpuLayoutEntry(.{ .group = 0, .binding = 4, .kind = .read_only_storage_buffer, .min_size = 64 });
    try std.testing.expectEqual(gpu.BufferBindingType.read_only_storage, sbo_ro.kind.buffer.type);
    try std.testing.expectEqual(@as(u64, 64), sbo_ro.kind.buffer.min_binding_size);

    const stex = try Gpu.toGpuLayoutEntry(.{
        .group = 0,
        .binding = 5,
        .kind = .storage_texture,
        .texture_format = .rgba16_float,
        .access = .read_write,
        .visibility = .{ .compute = true },
    });
    try std.testing.expectEqual(gpu.StorageTextureAccess.read_write, stex.kind.storage_texture.access);
    try std.testing.expectEqual(gpu.TextureFormat.rgba16_float, stex.kind.storage_texture.format);
    try std.testing.expect(stex.visibility.compute);
}

test "hashBindings is zero for empty and distinct for different bindings" {
    try std.testing.expectEqual(@as(u64, 0), Gpu.hashBindings(&.{}));
    const a = Gpu.hashBindings(&.{.{ .group = 0, .binding = 4, .kind = .sampled_texture }});
    const b = Gpu.hashBindings(&.{.{ .group = 0, .binding = 5, .kind = .sampled_texture }});
    try std.testing.expect(a != 0 and a != b);
}

test "ExtendedMaterial hooks compose cleanly into production PBR and shadow WGSL shaders" {
    const vs_hook = "fn zengy_vertex_deform(local_pos: vec3<f32>, local_normal: vec3<f32>, uv: vec2<f32>) -> vec3<f32> { return local_pos + local_normal * 0.05; }";
    for ([_][]const u8{ sh.pbr_vs, sh.shadow_vs, sh.pbr_skinned_vs, sh.shadow_skinned_vs }) |base_vs| {
        const composed = try shader_source.composeExtendedPbrVertex(std.testing.allocator, base_vs, vs_hook);
        defer std.testing.allocator.free(composed);
        try std.testing.expect(std.mem.indexOf(u8, composed, "zengy_vertex_deform(") != null);
        const first = std.mem.indexOf(u8, composed, "zengy_vertex_deform(").?;
        try std.testing.expect(std.mem.indexOfPos(u8, composed, first + 1, "zengy_vertex_deform(") != null);
    }

    const fs_hook =
        \\fn zengy_alpha_coverage(alpha: f32, world_pos: vec3<f32>, uv: vec2<f32>) -> bool { return alpha > 0.25; }
        \\fn zengy_surface_modify(surface: ZengyPbrSurface, world_pos: vec3<f32>, uv: vec2<f32>) -> ZengyPbrSurface { return surface; }
        \\fn zengy_post_lighting(lit_color: vec3<f32>, world_pos: vec3<f32>, uv: vec2<f32>) -> vec3<f32> { return lit_color; }
    ;
    for ([_][]const u8{ sh.pbr_fs, sh.pbr_screen_fs }) |base_fs| {
        const composed = try shader_source.composeExtendedPbrFragment(std.testing.allocator, base_fs, fs_hook);
        defer std.testing.allocator.free(composed);
        try std.testing.expect(std.mem.indexOf(u8, composed, "zengy_alpha_coverage(albedo_a.w, v_world_pos_1, v_uv_1)") != null);
        try std.testing.expect(std.mem.indexOf(u8, composed, "zengy_surface_modify(_zengy_surf, v_world_pos_1, v_uv_1)") != null);
        try std.testing.expect(std.mem.indexOf(u8, composed, "color = zengy_post_lighting(color, v_world_pos_1, v_uv_1);") != null);
    }
}
