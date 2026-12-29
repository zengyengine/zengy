//! PBR forward+ renderer on the neutral `graphics.gpu` contract.
//!
//! Port of the previous SDL_GPU backend, pass for pass and with the same algorithms: directional cascades, local
//! shadow atlas, clustered point/spot/rect lights, depth prepass with SSAO and contact shadows, sky, the lit pass,
//! bloom and the post-process composite. It implements `render_3d.pbr.PbrBackendVTable`, so the ECS-facing frontend
//! (materials, lights, cameras) is unchanged.

const std = @import("std");
const graphics = @import("graphics");
const prism = @import("prism");
const render_3d = @import("render_3d");
const layout = @import("layout.zig");
const util = @import("util.zig");
const shadow_cull = @import("shadow_cull.zig");
const shadow_plan = @import("shadow_plan.zig");
const volumetric_lights = @import("volumetric_lights.zig");
const gpu_gi = @import("gpu_gi.zig");
const screen_transport = @import("screen_transport.zig");
const gpu_timing = @import("gpu_timing.zig");

/// Receiver of GPU pass timings (see `PbrRenderer.setTimingSink`).
pub const TimingSink = gpu_timing.Sink;
/// CPU-side object and draw counts published by the lit pass.
pub const SubmissionStats = gpu_timing.SubmissionStats;
/// Pass groups reported through `TimingSink`.
pub const TimingCategory = gpu_timing.Category;
const gpu_objects = @import("gpu.zig");
const frame_res = @import("frame_res.zig");
const base = @import("../renderer.zig");

fn anyLightTexture(ids: []const u64) u64 {
    for (ids) |id| if (id != 0) return id;
    return 0;
}

fn featureSlots(self: *const PbrRenderer, material: pbr.StandardMaterial, out: *[pbr.feature_slot_count]u64) void {
    @memset(out, 0);
    out[0] = material.specular_tex;
    out[1] = material.height_tex;
    out[2] = if (self.frame_data.decal) |decal| decal.texture else 0;
    out[pbr.feature_specular_color_slot] = material.specular_color_tex;
    out[pbr.feature_transmission_slot] = material.transmission_tex;
    out[pbr.feature_anisotropy_slot] = material.anisotropy_tex;
    const points = @min(self.frame_data.point_lights.len, @as(usize, pbr.feature_point_slots));
    for (0..points) |i| out[pbr.featurePointSlot(@intCast(i))] = self.frame_data.point_lights[i].light_texture;
    const spots = @min(self.frame_data.spot_lights.len, @as(usize, pbr.feature_spot_slots));
    for (0..spots) |i| out[pbr.featureSpotSlot(@intCast(i))] = self.frame_data.spot_lights[i].light_texture;
    const rects = @min(self.frame_data.rect_lights.len, @as(usize, pbr.feature_rect_slots));
    for (0..rects) |i| out[pbr.featureRectSlot(@intCast(i))] = self.frame_data.rect_lights[i].light_texture;
}

fn featureFlagsForDraw(self: *const PbrRenderer, material: pbr.StandardMaterial) [4]f32 {
    var slots: [pbr.feature_slot_count]u64 = undefined;
    featureSlots(self, material, &slots);
    const spot_tex = anyLightTexture(slots[pbr.featureSpotSlot(0)..pbr.featureRectSlot(0)]);
    const point_tex = anyLightTexture(slots[pbr.featurePointSlot(0)..pbr.featureSpotSlot(0)]);
    var flags = pbr.litFeatureFlags(material, spot_tex, point_tex);
    const copied = self.featureCopied(material);
    if ((copied & 1) == 0) flags[0] = 0;
    if ((copied & 2) == 0) flags[1] = 0;
    if ((copied & 4) == 0) flags[2] = 0;
    if ((copied & 8) == 0) flags[3] = 0;
    return flags;
}

fn rectLightSampled(self: *const PbrRenderer, material: pbr.StandardMaterial) f32 {
    return if ((self.featureCopied(material) & 32) != 0) 1 else 0;
}

fn decalLayerMask(decal: ?pbr.ExtractedDecal) u32 {
    const value = decal orelse return pbr.ALL_LAYERS;
    return value.layers;
}

fn decalCenter(decal: ?pbr.ExtractedDecal) [4]f32 {
    const value = decal orelse return .{ 0, 0, 0, 0 };
    return .{ value.center[0], value.center[1], value.center[2], value.color[3] };
}

fn decalTint(decal: ?pbr.ExtractedDecal) [4]f32 {
    const value = decal orelse return .{ 1, 1, 1, 1 };
    return .{ value.color[0], value.color[1], value.color[2], 1 };
}

fn scaleClipXY(matrix: [16]f32, expand: f32) [16]f32 {
    var out = matrix;
    const scale = 1.0 / @max(expand, 1.0);
    out[0] *= scale;
    out[4] *= scale;
    out[8] *= scale;
    out[12] *= scale;
    out[1] *= scale;
    out[5] *= scale;
    out[9] *= scale;
    out[13] *= scale;
    return out;
}

fn decalExtents(decal: ?pbr.ExtractedDecal, copied: u16) [4]f32 {
    const value = decal orelse return .{ 0.5, 0.5, 0.5, 0 };
    if ((copied & 16) == 0 and value.texture != 0) return .{ value.half_extents[0], value.half_extents[1], value.half_extents[2], 0 };
    return .{ value.half_extents[0], value.half_extents[1], value.half_extents[2], 1 };
}

const gpu = graphics.gpu;
const frame = graphics.frame;
const pbr = render_3d.pbr;
const materials = render_3d.materials;
const shaders = render_3d.shaders;
const shader_buffer = render_3d.shader_buffer;
const pipeline_cache = render_3d.pipeline_cache;
const ibl = render_3d.ibl;
const cluster = render_3d.cluster;
const instance_upload = render_3d.instance_upload;
const cluster_compute = @import("cluster_compute.zig");
const math3d = render_3d.math3d;
const Gpu = gpu_objects.Gpu;

const hdr_format = gpu_objects.hdr_format;
const ao_format = gpu_objects.ao_format;
const shadow_mask_fs_wgsl = @embedFile("../shaders/shadow_mask_fs.wgsl");
/// Largest morph weight set a submission carries (`animation.MorphWeights.MAX_WEIGHTS`).
const max_morph_weights = render_3d.gltf.MAX_MORPH_TARGETS;

/// Render target owned by the renderer, recreated when the frame size changes.
const Target = struct {
    texture: gpu.TextureHandle,
    view: gpu.TextureViewHandle,
    width: u32,
    height: u32,
};

/// Renderer-owned copy of a caller HDRI. Requests keep the pixels alive while a (possibly sliced) job reads
/// them, so the caller may free its buffer at any time. One snapshot is shared by every request that sees the
/// same source (pointer, length and sampled hash), so a moving sun does not copy the whole image each frame.
const HdriSnapshot = struct {
    pixels: [][4]f32,
    source_ptr: usize,
    source_len: usize,
    source_hash: u64,
    refs: usize,

    fn retain(self: *HdriSnapshot) *HdriSnapshot {
        self.refs += 1;
        return self;
    }

    fn release(self: *HdriSnapshot, allocator: std.mem.Allocator) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        allocator.free(self.pixels);
        allocator.destroy(self);
    }
};

/// In-flight environment rebuild. Stages: convert a new HDRI to half floats (only when its content changed),
/// build the equirectangular sky, prefilter one mip per step, then upload and swap everything at once.
const IblRequest = struct {
    sky: pbr.SkyEnvironment,
    sun_dir: [3]f32,
    sun_col: [3]f32,
    sun_int: f32,
    analytic_sun: bool,
    hdri_ptr: usize,
    hdri_hash: u64,
    /// Reference to the snapshot `sky.hdri_pixels` points into, when the sky has HDRI pixels.
    hdri_snapshot: ?*HdriSnapshot = null,

    fn deinit(self: *IblRequest, allocator: std.mem.Allocator) void {
        if (self.hdri_snapshot) |snapshot| snapshot.release(allocator);
        self.* = undefined;
    }
};

const IblJob = struct {
    const Stage = enum { hdri_convert, sky, mips, finish };
    request: IblRequest,
    stage: Stage,
    /// Sky image without the sun, used for the diffuse SH when `analytic_sun` and the quality switch ask for it.
    sky_no_sun: ?[][4]f32 = null,
    /// Half-float copy of a new HDRI, filled in slices and uploaded once complete.
    hdri_cpu: ?[]f16 = null,
    next_pixel: usize = 0,
    sky_next_row: u32 = 0,
    sky: ?[][4]f32 = null,
    mips: [layout.ENV_MIPS]?[][4]f32 = @splat(null),
    next_level: u32 = 1,
};

pub const PbrRenderer = struct {
    allocator: std.mem.Allocator,
    base: *base.Renderer3D,
    gpu: ?*Gpu = null,
    ring: ?frame_res.Ring = null,
    groups: ?frame_res.GroupCache = null,
    device: ?gpu.GpuDevice = null,
    prism_service: ?*prism.PrismService = null,
    prism_view: ?prism.RenderViewId = null,
    /// Camera without temporal jitter, set once the temporal resolve of the frame was recorded. Extensions drawn from
    /// there on use it, because nothing removes the jitter of what they draw. Transparent plugins draw before the
    /// resolve, so they keep the jittered scene camera.
    prism_resolved_camera: ?prism.coordinates.ResolvedCamera = null,
    prism_graph_epoch: ?u64 = null,
    prism_graph_pass_count: usize = 0,
    prism_graph_last_pass: ?prism.PassKind = null,
    view_renderers: std.ArrayList(*PbrRenderer) = .empty,
    active_view_renderer: ?*PbrRenderer = null,
    /// Camera drawn by this renderer itself; null until the first frame and after an idle release. Every other
    /// active camera has an entry in `view_renderers`.
    primary_camera_key: ?u64 = null,
    /// Consecutive frames in which other cameras rendered and the primary camera did not.
    primary_idle_frames: u32 = 0,
    /// Submissions begun so far on the owner; stamps `submission_order` of each view.
    submission_count: u64 = 0,
    /// Position of this view's latest submission. Views draw in this order, which is the camera order.
    submission_order: u64 = 0,
    rendering_view_renderer: ?*PbrRenderer = null,

    // Fullscreen pass uniform bind groups over the ring.
    g_sky: gpu.BindGroupHandle = undefined,
    g_ssao: gpu.BindGroupHandle = undefined,
    g_blur: gpu.BindGroupHandle = undefined,
    g_bloom: gpu.BindGroupHandle = undefined,
    g_post: gpu.BindGroupHandle = undefined,

    // Per-draw uniform storage (dynamic offsets).
    draw_vs: DrawBuffer = .{},
    draw_vs_skinned_group: ?gpu.BindGroupHandle = null,
    joint_palette_buffer: ?gpu.BufferHandle = null,
    joint_palette_capacity: usize = 0,
    joint_palette_scratch: std.ArrayList([16]f32) = .empty,
    joint_palette_offsets: std.ArrayList(u32) = .empty,
    /// Frame storage buffer of morph target weights (`array<f32>`), grown geometrically.
    morph_weight_buffer: ?gpu.BufferHandle = null,
    /// Capacity of `morph_weight_buffer` in weights.
    morph_weight_capacity: usize = 0,
    /// Weights uploaded this frame: `morph_weight_data` followed by the previous-frame weights of moving draws.
    morph_weight_scratch: std.ArrayList(f32) = .empty,
    /// Per queued draw `{ offset, count }` of its previous-frame weights in `morph_weight_scratch` (count 0: none).
    previous_morph_ranges: std.ArrayList([2]u32) = .empty,
    instance_buffer: ?gpu.BufferHandle = null,
    instance_buffer_capacity: u64 = 0,
    instance_scratch: std.ArrayList(layout.PbrInstanceData) = .empty,
    /// Last instance payload written to `instance_buffer`. Reused when the next payload is identical.
    instance_uploaded: std.ArrayList(u8) = .empty,
    pending_culling_mode: u8 = 0,
    pending_culling_fallback: u8 = 1,
    draw_fs: DrawBuffer = .{},
    shadow_vs: DrawBuffer = .{},
    mask_params: DrawBuffer = .{},
    vs_scratch: std.ArrayList(u8) = .empty,
    fs_scratch: std.ArrayList(u8) = .empty,
    shadow_scratch: std.ArrayList(u8) = .empty,
    mask_scratch: std.ArrayList(u8) = .empty,

    // Targets.
    hdr: ?Target = null,
    depth: ?Target = null,
    motion_vectors: ?Target = null,
    taa_color: [2]?Target = @splat(null),
    taa_depth: [2]?Target = @splat(null),
    taa_history_read: u8 = 0,
    taa_history_valid: bool = false,
    taa_history_pre_gain: f32 = 1.0,
    taa_pending_pre_gain: f32 = 1.0,
    taa_pending_write: ?u8 = null,
    taa_idle_frames: u32 = 0,
    /// Number of frames that recorded the real GPU TAA resolve pass; exposed for GPU regression checks.
    taa_resolve_draw_count: u64 = 0,
    /// Number of recorded cinematic effects, used to verify the real GPU path in regression scenarios.
    motion_blur_draw_count: u64 = 0,
    depth_of_field_draw_count: u64 = 0,
    taa_prev_view_proj: [16]f32 = @splat(0),
    taa_jitter_delta_uv: [2]f32 = .{ 0, 0 },
    taa_was_enabled: bool = false,
    ssao: ?Target = null,
    ssao_blur: ?Target = null,
    scene_color_copy: ?Target = null,
    scene_depth_copy: ?Target = null,
    /// Depth for the expanded transmission capture. The presented depth copy stays screen-sized.
    scene_capture_depth: ?Target = null,
    bloom: [layout.BLOOM_MIPS]?Target = @splat(null),
    postfx_scratch: [2]?Target = @splat(null),
    postfx_idle_frames: u32 = 0,

    // Environment lighting.
    sky_sh: ibl.SkyDiffuseSH = .{},
    ibl_initialized: bool = false,
    ibl_job: ?IblJob = null,
    pending_ibl_request: ?IblRequest = null,
    /// The renderer's reference to the latest HDRI snapshot, reused by later requests for the same source.
    /// Dropped when the sky stops referencing HDRI pixels or the source changes.
    hdri_snapshot: ?*HdriSnapshot = null,
    hdri_texture: ?Target = null,
    hdri_tex_ptr: usize = 0,
    hdri_tex_hash: u64 = 0,
    hdri_tex_w: u32 = 0,
    hdri_tex_h: u32 = 0,
    last_sun_dir: [3]f32 = .{ 0, 0, 0 },
    last_sun_col: [3]f32 = .{ 0, 0, 0 },
    last_sun_int: f32 = -1.0,
    last_sky_kind: pbr.SkyboxKind = .procedural,
    last_sky_tint: [3]f32 = .{ 0, 0, 0 },
    last_horizon_tint: [3]f32 = .{ 0, 0, 0 },
    last_ground_albedo: [3]f32 = .{ 0, 0, 0 },
    last_solid_color: [3]f32 = .{ 0, 0, 0 },
    last_atmo_thick: f32 = -1.0,
    last_rayleigh_scale: f32 = -1.0,
    last_mie_scale: f32 = -1.0,
    last_ozone_scale: f32 = -1.0,
    last_observer_altitude: f32 = -1.0,
    last_hdri_ev: f32 = 0.0,
    last_hdri_ptr: usize = 0,
    last_hdri_hash: u64 = 0,
    last_hdri_rot: f32 = 0.0,
    last_sun_size: f32 = 0.0,
    last_sun_disk: pbr.SunDisk = .none,
    last_hdri_sun_radius: f32 = 0,
    last_analytic_sun: bool = false,
    last_hdri_width: u32 = 0,
    last_hdri_height: u32 = 0,

    // GPU pass timing (timestamp queries); absent when the adapter does not support them.
    timing: ?gpu_timing.Timing = null,
    timing_probed: bool = false,
    timing_sink: ?gpu_timing.Sink = null,

    // Screen-space transport: metadata targets, Hi-Z pyramid and the resolved HDR image.
    screen: ?ScreenState = null,
    screen_failed: bool = false,
    screen_idle_frames: u32 = 0,
    screen_failure_size: [2]u32 = .{ 0, 0 },
    screen_failure_half_resolution: bool = false,
    /// Set per frame: the lit pass writes the transport metadata targets.
    screen_on: bool = false,

    // Helios GPU GI: BVH snapshot, probe history and reservoirs.
    gi: gpu_gi.State = .{},

    // Volumetric fog targets and temporal history.
    vol_target: ?Target = null,
    vol_history: [2]?Target = @splat(null),
    vol_history_read: u8 = 0,
    vol_history_valid: bool = false,
    vol_history_camera_key: u64 = 0,
    vol_history_epoch: u64 = 0,
    vol_prev_view_proj: [16]f32 = @splat(0),
    vol_prev_cam: [3]f32 = .{ 0, 0, 0 },
    vol_prev_fwd: [3]f32 = .{ 0, 0, -1 },
    /// Hash of the fog parameters and light slots the temporal history was built with.
    vol_light_key: u64 = 0,
    vol_frame: u32 = 0,
    vol_sp_fader: volumetric_lights.SlotFader = .{},
    vol_pt_fader: volumetric_lights.SlotFader = .{},
    froxel_texture: ?Target = null,
    froxel_failed: bool = false,

    // Automatic exposure history (see `AutoExposureSettings`).
    exposure_history_valid: bool = false,
    exposure_frame: u32 = 0,
    exposure_camera_key: u64 = 0,
    exposure_physical_mode: bool = false,
    exposure_scale_log2: f32 = 0.0,
    exposure_history_epoch: u64 = 0,
    exposure_prev_camera: [3]f32 = .{ 0, 0, 0 },

    // Shadow caches (see `ShadowQuality.static_cache`).
    dir_cascade_cache: [4]shadow_plan.CacheKey = @splat(.{}),
    dir_atlas_valid: bool = false,
    local_tile_cache: [shadow_plan.MAX_TILES]shadow_plan.CacheKey = @splat(.{}),
    local_atlas_valid: bool = false,

    // Per-frame submission.
    queued_draws: std.ArrayList(layout.QueuedPbrDraw) = .empty,
    shadow_casters: std.ArrayList(layout.QueuedShadowCaster) = .empty,
    pending_layers: u32 = pbr.DEFAULT_LAYER,
    pending_joint_matrices: ?[]const [16]f32 = null,
    /// Morph weights set by `setMorphWeights` for the next submission (`pending_morph_count == 0`: none).
    pending_morph_weights: [max_morph_weights]f32 = @splat(0),
    pending_morph_count: u32 = 0,
    /// Morph weights of the frame's submissions; queued draws and casters refer to them by `{ offset, count }`.
    morph_weight_data: std.ArrayList(f32) = .empty,
    pending_material_handle: ?pbr.MaterialHandle = null,
    pending_material_type_id: u64 = 0,
    pending_spec_key_hash: u64 = 0,
    pending_pipeline_state: render_3d.materials.MaterialPipelineState = .{},
    pending_custom_uniforms: ?[]const u8 = null,
    pending_custom_vs_wgsl: ?[]const u8 = null,
    pending_custom_fs_wgsl: ?[]const u8 = null,
    pending_vertex_entry: []const u8 = "main",
    pending_fragment_entry: []const u8 = "main",
    pending_custom_shadow_vs_wgsl: ?[]const u8 = null,
    pending_custom_shadow_fs_wgsl: ?[]const u8 = null,
    pending_shadow_vertex_entry: []const u8 = "main",
    pending_shadow_fragment_entry: []const u8 = "main",
    pending_custom_prepass_vs_wgsl: ?[]const u8 = null,
    pending_custom_prepass_fs_wgsl: ?[]const u8 = null,
    pending_prepass_vertex_entry: []const u8 = "main",
    pending_prepass_fragment_entry: []const u8 = "main",
    pending_custom_bindings: []const materials.BindingDesc = &.{},
    pending_custom_resources: std.ArrayList(materials.CustomResourceBinding) = .empty,
    draw_custom_data: std.ArrayList(DrawCustomData) = .empty,
    shadow_caster_custom_data: std.ArrayList(ShadowCasterCustomData) = .empty,
    draw_custom_bindings_pool: std.ArrayList(materials.BindingDesc) = .empty,
    draw_custom_resources_pool: std.ArrayList(materials.CustomResourceBinding) = .empty,
    material_registry: ?*const pbr.MaterialRegistry = null,
    shader_buffer_registry: ?*shader_buffer.ShaderBufferRegistry = null,
    gpu_shader_buffers: std.AutoHashMapUnmanaged(u32, GpuShaderBuffer) = .empty,
    queued_compute_dispatches: std.ArrayList(QueuedComputeDispatch) = .empty,
    compute_pipelines: std.AutoHashMapUnmanaged(u64, gpu.ComputePipelineHandle) = .empty,
    compute_group_layouts: std.AutoHashMapUnmanaged(u64, gpu.BindGroupLayoutHandle) = .empty,
    compute_pipeline_layouts: std.AutoHashMapUnmanaged(u64, gpu.PipelineLayoutHandle) = .empty,
    custom_pipelines: std.AutoHashMapUnmanaged(u64, gpu.RenderPipelineHandle) = .empty,
    custom_last_valid: std.AutoHashMapUnmanaged(u64, gpu.RenderPipelineHandle) = .empty,
    custom_error_pipelines: std.AutoHashMapUnmanaged(u64, gpu.RenderPipelineHandle) = .empty,
    pending_descriptors: std.AutoHashMapUnmanaged(u64, OwnedCustomPipelineRequest) = .empty,
    pipeline_cache: pipeline_cache.PipelineCache,
    custom_retirement_queue: shaders.SubmissionRetirementQueue(gpu.RenderPipelineHandle),
    submission_serial: u64 = 0,
    completed_submission_serial: u64 = 0,
    fence_src: ?gpu.BufferHandle = null,
    fence_slots: [3]FenceSlot = @splat(.{}),
    fence_cursor: usize = 0,
    pending_fence_slot: ?usize = null,
    custom_compile_budget: usize = 16,
    custom_compiles_this_frame: usize = 0,
    custom_ubo: ?gpu.BufferHandle = null,
    custom_ubo_cap: usize = 0,
    custom_scratch: std.ArrayList(u8) = .empty,
    custom_slots: std.ArrayList(CustomUniformSlot) = .empty,
    frame_active: bool = false,
    frame_data: pbr.ExtractedPbrFrame = .{},
    /// Lit-path feature atlases keyed by the material and light texture ids. Destroyed with the device.
    feature_arrays: std.AutoHashMapUnmanaged(u64, FeatureArray) = .empty,
    feature_blit: ?FeatureBlit = null,
    dir_lights_copy: std.ArrayList(pbr.ExtractedDirectionalLight) = .empty,
    point_lights_copy: std.ArrayList(pbr.ExtractedPointLight) = .empty,
    spot_lights_copy: std.ArrayList(pbr.ExtractedSpotLight) = .empty,
    rect_lights_copy: std.ArrayList(pbr.ExtractedRectLight) = .empty,
    reflection_probes_copy: std.ArrayList(pbr.ExtractedReflectionProbe) = .empty,

    // Reused across frames so cluster construction does not allocate in steady state.
    cluster_scratch: cluster.ClusterScratch = .{},
    cluster_lights: *layout.ClusterLightsBuffer = undefined,
    local_shadow: *layout.LocalShadowBuffer = undefined,
    draw_order: std.ArrayList(layout.DrawOrderEntry) = .empty,
    submission_stats: gpu_timing.SubmissionStats = .{},
    last_cluster_drops: u32 = 0,
    /// `compute` when the last cluster grid came from the compute kernel, otherwise `cpu_fallback`.
    cluster_path: []const u8 = cluster_compute.path_cpu_fallback,

    /// True once this renderer drew the frame; the unlit mesh pass then stays out of the way.
    rendered_this_frame: bool = false,
    model_history: std.AutoHashMapUnmanaged(u64, [16]f32) = .empty,
    model_history_pending: std.AutoHashMapUnmanaged(u64, [16]f32) = .empty,
    joint_history: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty,
    joint_history_pending: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty,
    joint_history_data: std.ArrayList([16]f32) = .empty,
    joint_history_data_pending: std.ArrayList([16]f32) = .empty,
    previous_joint_offsets: std.ArrayList([2]u32) = .empty,
    morph_history: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty,
    morph_history_pending: std.AutoHashMapUnmanaged(u64, [2]u32) = .empty,
    morph_history_data: std.ArrayList(f32) = .empty,
    morph_history_data_pending: std.ArrayList(f32) = .empty,
    motion_history_valid: bool = false,
    previous_probe_texture: u64 = 0,
    warned_directional_limit: bool = false,
    previous_camera_key: u64 = 0,
    previous_view_proj: [16]f32 = @splat(0),

    const FenceSlot = struct {
        staging: ?gpu.BufferHandle = null,
        ticket: ?gpu.ReadbackHandle = null,
        serial: u64 = 0,
        state: enum { idle, recorded, reading } = .idle,
    };

    /// Resource bound to a slot in a queued custom compute dispatch.
    pub const ComputeResourceBinding = struct {
        group: u32 = 0,
        binding: u32,
        resource: union(enum) {
            shader_buffer: shader_buffer.ShaderBufferHandle,
            gpu_buffer: gpu.BufferHandle,
            texture_view: gpu.TextureViewHandle,
            sampler: gpu.SamplerHandle,
            sampled_texture: u64,
            storage_texture: u64,
            sampler_id: u64,
            uniform_bytes: struct {
                bytes: []const u8,
                ubo_offset: u32 = 0,
                ubo_size: u32 = 0,
            },
        },
    };

    /// Queued custom compute dispatch pairing pipeline contract, dispatch dimensions, and bound resources.
    pub const QueuedComputeDispatch = struct {
        pipeline: materials.ComputePipelineDesc,
        dispatch: materials.ComputeDispatchDesc,
        resources: []const ComputeResourceBinding = &.{},
    };

    const GpuShaderBuffer = struct {
        buffer: gpu.BufferHandle,
        capacity_bytes: u64,
        generation: u32,
        usage: shader_buffer.ShaderBufferUsage,
        uploaded_revision: u32 = 0,
    };

    const DrawCustomData = struct {
        bindings_start: u32 = 0,
        bindings_len: u32 = 0,
        resources_start: u32 = 0,
        resources_len: u32 = 0,
        shadow_vs_wgsl: ?[]const u8 = null,
        shadow_fs_wgsl: ?[]const u8 = null,
        shadow_vertex_entry: []const u8 = "main",
        shadow_fragment_entry: []const u8 = "main",
        prepass_vs_wgsl: ?[]const u8 = null,
        prepass_fs_wgsl: ?[]const u8 = null,
        prepass_vertex_entry: []const u8 = "main",
        prepass_fragment_entry: []const u8 = "main",
    };

    fn needsCustomSlot(has_forward_state: bool, data: DrawCustomData) bool {
        return has_forward_state or data.shadow_vs_wgsl != null or
            data.shadow_fs_wgsl != null or data.prepass_vs_wgsl != null or
            data.prepass_fs_wgsl != null or data.bindings_len != 0;
    }

    const ShadowCasterCustomData = struct {
        material_handle: ?pbr.MaterialHandle = null,
        material_type_id: u64 = 0,
        spec_key_hash: u64 = 0,
        pipeline_state: materials.MaterialPipelineState = .{},
        bounds_expansion: f32 = 0.0,
        custom_uniforms: ?[]const u8 = null,
        shadow_vs_wgsl: ?[]const u8 = null,
        shadow_fs_wgsl: ?[]const u8 = null,
        shadow_vertex_entry: []const u8 = "main",
        shadow_fragment_entry: []const u8 = "main",
        bindings_start: u32 = 0,
        bindings_len: u32 = 0,
        resources_start: u32 = 0,
        resources_len: u32 = 0,
        joint_matrices: ?[]const [16]f32 = null,
        /// `{ offset, count }` into `morph_weight_data` (count 0: no morph weights).
        morph_weights: [2]u32 = .{ 0, 0 },
        alpha_mode: pbr.AlphaMode = .opaque_,
    };

    const CustomUniformSlot = struct {
        offset: u32 = 0,
        binding_size: u64 = 64,
    };

    const DrawBuffer = struct {
        buffer: ?gpu.BufferHandle = null,
        group: ?gpu.BindGroupHandle = null,
        capacity: u64 = 0,
    };

    pub fn init(allocator: std.mem.Allocator, r3d: *base.Renderer3D) !PbrRenderer {
        const lights = try allocator.create(layout.ClusterLightsBuffer);
        errdefer allocator.destroy(lights);
        lights.* = .{};
        const local = try allocator.create(layout.LocalShadowBuffer);
        errdefer allocator.destroy(local);
        local.* = .{};
        return .{
            .allocator = allocator,
            .base = r3d,
            .cluster_lights = lights,
            .local_shadow = local,
            .pipeline_cache = pipeline_cache.PipelineCache.init(allocator, null),
            .custom_retirement_queue = shaders.SubmissionRetirementQueue(gpu.RenderPipelineHandle).init(allocator),
        };
    }

    pub fn deinit(self: *PbrRenderer) void {
        for (self.view_renderers.items) |view_renderer| {
            view_renderer.deinit();
            self.allocator.destroy(view_renderer);
        }
        self.view_renderers.deinit(self.allocator);
        if (self.device) |device| self.releaseGpu(device);
        const a = self.allocator;
        self.cancelIblJob();
        if (self.pending_ibl_request) |*request| request.deinit(a);
        self.pending_ibl_request = null;
        self.releaseHdriSnapshot();
        self.queued_draws.deinit(a);
        self.shadow_casters.deinit(a);
        self.pending_custom_resources.deinit(a);
        self.draw_custom_data.deinit(a);
        self.shadow_caster_custom_data.deinit(a);
        self.draw_custom_bindings_pool.deinit(a);
        self.draw_custom_resources_pool.deinit(a);
        self.dir_lights_copy.deinit(a);
        self.point_lights_copy.deinit(a);
        self.spot_lights_copy.deinit(a);
        self.rect_lights_copy.deinit(a);
        self.reflection_probes_copy.deinit(a);
        self.feature_arrays.deinit(a);
        self.model_history.deinit(a);
        self.model_history_pending.deinit(a);
        self.joint_history.deinit(a);
        self.joint_history_pending.deinit(a);
        self.joint_history_data.deinit(a);
        self.joint_history_data_pending.deinit(a);
        self.previous_joint_offsets.deinit(a);
        self.morph_history.deinit(a);
        self.morph_history_pending.deinit(a);
        self.morph_history_data.deinit(a);
        self.morph_history_data_pending.deinit(a);
        self.morph_weight_data.deinit(a);
        self.morph_weight_scratch.deinit(a);
        self.previous_morph_ranges.deinit(a);
        self.gpu_shader_buffers.deinit(a);
        self.clearQueuedComputeDispatches();
        self.queued_compute_dispatches.deinit(a);
        self.compute_pipelines.deinit(a);
        self.compute_group_layouts.deinit(a);
        self.compute_pipeline_layouts.deinit(a);
        self.custom_pipelines.deinit(a);
        self.custom_last_valid.deinit(a);
        self.custom_error_pipelines.deinit(a);
        self.clearPendingDescriptors();
        self.pending_descriptors.deinit(a);
        self.pipeline_cache.deinit(null);
        self.custom_retirement_queue.pending.deinit(a);
        self.custom_scratch.deinit(a);
        self.custom_slots.deinit(a);
        self.cluster_scratch.deinit(a);
        self.draw_order.deinit(a);
        self.vs_scratch.deinit(a);
        self.joint_palette_scratch.deinit(a);
        self.joint_palette_offsets.deinit(a);
        self.instance_scratch.deinit(a);
        self.instance_uploaded.deinit(a);
        self.fs_scratch.deinit(a);
        self.shadow_scratch.deinit(a);
        self.mask_scratch.deinit(a);
        a.destroy(self.cluster_lights);
        a.destroy(self.local_shadow);
    }

    /// Attaches `MaterialRegistry` so custom materials can resolve `bindings`, entry points, and pass shaders.
    pub fn setMaterialRegistry(self: *PbrRenderer, reg: ?*const pbr.MaterialRegistry) void {
        self.material_registry = reg;
        for (self.view_renderers.items) |view_renderer| view_renderer.setMaterialRegistry(reg);
    }

    /// Records that all GPU submissions up to `serial` have completed, advancing safe pipeline retirement.
    pub fn markSubmissionCompleted(self: *PbrRenderer, serial: u64) void {
        if (serial > self.completed_submission_serial) {
            self.completed_submission_serial = serial;
        }
    }

    /// Attaches `ShaderBufferRegistry` so dirty `ShaderBuffer`s are synced to GPU storage buffers each frame.
    pub fn setShaderBufferRegistry(self: *PbrRenderer, reg: ?*shader_buffer.ShaderBufferRegistry) void {
        self.shader_buffer_registry = reg;
        for (self.view_renderers.items) |view_renderer| view_renderer.setShaderBufferRegistry(reg);
    }

    /// Returns the synced GPU `BufferHandle` for a `ShaderBufferHandle`, or `null` if not uploaded or stale.
    pub fn getGpuShaderBuffer(self: *const PbrRenderer, handle: shader_buffer.ShaderBufferHandle) ?gpu.BufferHandle {
        const reg = self.shader_buffer_registry orelse return null;
        if (reg.get(handle) == null) return null;
        const entry = self.gpu_shader_buffers.get(handle.index) orelse return null;
        if (entry.generation != handle.generation) return null;
        return entry.buffer;
    }

    /// Queues a custom compute dispatch to execute during the next `renderView` before shadow and lit passes.
    pub fn queueComputeDispatch(self: *PbrRenderer, item: QueuedComputeDispatch) !void {
        var copy = item;
        copy.pipeline = try item.pipeline.clone(self.allocator);
        errdefer copy.pipeline.deinitOwned(self.allocator);
        copy.resources = &.{};
        errdefer {
            for (copy.resources) |resource| {
                if (resource.resource == .uniform_bytes and resource.resource.uniform_bytes.bytes.len > 0)
                    self.allocator.free(resource.resource.uniform_bytes.bytes);
            }
            if (copy.resources.len > 0) self.allocator.free(copy.resources);
        }
        if (item.resources.len > 0) {
            const owned_resources = try self.allocator.dupe(ComputeResourceBinding, item.resources);
            var cloned_bytes: usize = 0;
            errdefer {
                for (owned_resources[0..cloned_bytes]) |r| {
                    if (r.resource == .uniform_bytes and r.resource.uniform_bytes.bytes.len > 0) {
                        self.allocator.free(r.resource.uniform_bytes.bytes);
                    }
                }
                self.allocator.free(owned_resources);
            }
            for (owned_resources) |*r| {
                if (r.resource == .uniform_bytes and r.resource.uniform_bytes.bytes.len > 0) {
                    r.resource.uniform_bytes.bytes = try self.allocator.dupe(u8, r.resource.uniform_bytes.bytes);
                }
                cloned_bytes += 1;
            }
            copy.resources = owned_resources;
        } else {
            copy.resources = &.{};
        }
        try self.queued_compute_dispatches.append(self.allocator, copy);
    }

    fn clearQueuedComputeDispatches(self: *PbrRenderer) void {
        for (self.queued_compute_dispatches.items) |item| {
            item.pipeline.deinitOwned(self.allocator);
            for (item.resources) |r| {
                if (r.resource == .uniform_bytes and r.resource.uniform_bytes.bytes.len > 0) {
                    self.allocator.free(r.resource.uniform_bytes.bytes);
                }
            }
            if (item.resources.len > 0) self.allocator.free(item.resources);
        }
        self.queued_compute_dispatches.clearRetainingCapacity();
    }

    /// Attaches Prism's owner-aware extension registry to the production PBR recorder.
    pub fn setPrismService(self: *PbrRenderer, service: *prism.PrismService) void {
        self.prism_service = service;
        self.prism_view = null;
        for (self.view_renderers.items) |view_renderer| view_renderer.setPrismService(service);
    }

    /// Begins the backend side of a Prism graph while PBR is recording a frame.
    pub fn beginPrismGraph(self: *PbrRenderer, epoch: u64) !void {
        return (self.rendering_view_renderer orelse self).beginPrismGraphDirect(epoch);
    }

    fn beginPrismGraphDirect(self: *PbrRenderer, epoch: u64) !void {
        if (self.prism_graph_epoch != null) return error.PrismGraphAlreadyActive;
        self.prism_graph_epoch = epoch;
        self.prism_graph_pass_count = 0;
        self.prism_graph_last_pass = null;
    }

    /// Accepts a scheduled pass immediately before its GPU commands are recorded.
    pub fn executePrismGraphPass(self: *PbrRenderer, view_id: prism.RenderViewId, pass: prism.PassDesc) !void {
        return (self.rendering_view_renderer orelse self).executePrismGraphPassDirect(view_id, pass);
    }

    fn executePrismGraphPassDirect(self: *PbrRenderer, view_id: prism.RenderViewId, pass: prism.PassDesc) !void {
        if (self.prism_graph_epoch == null) return error.PrismGraphNotActive;
        if (self.prism_view == null or self.prism_view.? != view_id) return error.InvalidRenderView;
        self.prism_graph_pass_count += 1;
        self.prism_graph_last_pass = pass.kind;
    }

    const ScreenTransportRecordContext = struct {
        renderer: *PbrRenderer,
        input: *frame.FrameInput,
        gpu: *Gpu,
        hdr: Target,
        depth_view: gpu.TextureViewHandle,
        pre_gain: f32,
        projection_key: u64,
        scene: *Target,
    };

    const VolumetricRecordContext = struct {
        renderer: *PbrRenderer,
        input: *frame.FrameInput,
        gpu: *Gpu,
        scene: Target,
        depth_view: gpu.TextureViewHandle,
        vol_ctx: VolCtx,
    };

    const AutoExposureRecordContext = struct {
        renderer: *PbrRenderer,
        input: *frame.FrameInput,
        gpu: *Gpu,
        scene: Target,
        pre_log2: f32,
    };

    /// Records the real screen-space transport GPU passes for a compiled Prism pass.
    fn recordScreenTransportPass(raw: ?*anyopaque, _: prism.RenderViewId, _: prism.PassDesc) anyerror!void {
        const context: *ScreenTransportRecordContext = @ptrCast(@alignCast(raw.?));
        try context.renderer.screenResolve(context.input, context.gpu, context.hdr, context.depth_view, context.pre_gain, context.projection_key);
        context.scene.* = context.renderer.screen.?.composite;
    }

    /// Records the real volumetric GPU passes for a compiled Prism pass.
    fn recordVolumetricPass(raw: ?*anyopaque, _: prism.RenderViewId, _: prism.PassDesc) anyerror!void {
        const context: *VolumetricRecordContext = @ptrCast(@alignCast(raw.?));
        try context.renderer.volumetricPass(context.input, context.gpu, context.scene, context.depth_view, context.vol_ctx);
    }

    /// Records histogram generation and exposure adaptation for a compiled Prism pass.
    fn recordAutoExposurePass(raw: ?*anyopaque, _: prism.RenderViewId, _: prism.PassDesc) anyerror!void {
        const context: *AutoExposureRecordContext = @ptrCast(@alignCast(raw.?));
        try context.renderer.autoExposure(context.input, context.gpu, context.scene, context.pre_log2);
    }

    /// Builds the subset of the PBR frame whose complete GPU bodies are dispatched by Prism handlers. The passes, their
    /// resources (`hdr_color`, `exposure`) and their order come from `graph`, the RenderGraph that the extension lifecycle
    /// owns (A07.2), so the dispatch loop runs them in the order that graph compiled. `arena` owns the access lists.
    fn buildPrismRecordedPassGraph(
        allocator: std.mem.Allocator,
        arena: std.mem.Allocator,
        graph: *const prism.render_graph.RenderGraph,
        screen: bool,
        volumetric: bool,
        auto_exposure: bool,
    ) !prism.PassGraph {
        var kinds: [3]prism.PassKind = undefined;
        var count: usize = 0;
        if (screen) {
            kinds[count] = .screen_transport;
            count += 1;
        }
        if (volumetric) {
            kinds[count] = .volumetric;
            count += 1;
        }
        if (auto_exposure) {
            kinds[count] = .auto_exposure;
            count += 1;
        }
        return prism.pass_kinds.buildPassGraph(allocator, arena, graph, kinds[0..count]);
    }

    /// Ends the backend side of a Prism graph after all scheduled pass commands were recorded.
    pub fn endPrismGraph(self: *PbrRenderer, epoch: u64) !void {
        const target = self.rendering_view_renderer orelse self;
        if (target != self) return target.endPrismGraphDirect(epoch);
        if (self.prism_graph_epoch == null or self.prism_graph_epoch.? != epoch) return error.PrismGraphEpochMismatch;
        self.prism_graph_epoch = null;
    }

    fn endPrismGraphDirect(self: *PbrRenderer, epoch: u64) !void {
        if (self.prism_graph_epoch == null or self.prism_graph_epoch.? != epoch) return error.PrismGraphEpochMismatch;
        self.prism_graph_epoch = null;
    }

    /// Detaches Prism and destroys the renderer-owned view while its service is still alive.
    pub fn clearPrismService(self: *PbrRenderer, service: *prism.PrismService) void {
        if (self.prism_service != service) return;
        // Plugins drop their GPU handles while the device that created them is still reachable.
        if (self.device) |device| service.releaseDevice(device);
        self.detachPrismService(service);
    }

    fn detachPrismService(self: *PbrRenderer, service: *prism.PrismService) void {
        if (self.prism_service != service) return;
        for (self.view_renderers.items) |view_renderer| view_renderer.detachPrismService(service);
        self.releasePrismView();
        self.prism_service = null;
    }

    const PrismFrame = struct { view_id: prism.RenderViewId, epoch: u64 };

    fn beginPrismFrame(self: *PbrRenderer, input: *frame.FrameInput) !?PrismFrame {
        const service = self.prism_service orelse return null;
        const extent = input.render_extent orelse .{ input.target.width, input.target.height };
        const width = extent[0];
        const height = extent[1];
        var view_id = self.prism_view orelse prism.RenderViewId.invalid;
        if (!view_id.isValid() or service.views.getView(view_id) == null) {
            view_id = try service.views.createDefaultView(width, height);
            self.prism_view = view_id;
        }
        return .{
            .view_id = view_id,
            .epoch = try service.beginExtensionFrame(view_id, width, height),
        };
    }

    fn extensionContext(
        self: *PbrRenderer,
        input: *frame.FrameInput,
        active: PrismFrame,
        point: prism.RenderHookPoint,
        scene: ?Target,
        depth: ?gpu.TextureViewHandle,
    ) prism.RenderExtensionContext {
        const service = self.prism_service.?;
        const extent = input.render_extent orelse .{ input.target.width, input.target.height };
        const camera = prism.coordinates.extensionCamera(
            self.prism_resolved_camera,
            self.frame_data.proj_matrix,
            self.frame_data.view_proj,
        );
        return .{
            .point = point,
            .view_id = active.view_id,
            .frame_epoch = active.epoch,
            .frame = input,
            .scene_color = if (scene) |target| target.view else null,
            .scene_color_texture = if (scene) |target| target.texture else null,
            .scene_color_format = if (scene != null) hdr_format else null,
            .depth = depth,
            .depth_format = if (depth != null) gpu_objects.depth_format else null,
            .view = .{
                .view_matrix = self.frame_data.view_matrix,
                .proj_matrix = camera.proj_matrix,
                .view_proj = camera.view_proj,
                .depth_view_proj = camera.depth_view_proj,
                .camera_position = self.frame_data.camera_position,
                .camera_forward = self.frame_data.camera_forward,
                .width = extent[0],
                .height = extent[1],
            },
            .device_generation = service.device_generation,
            .release = &service.release,
            .lanes = service.publishedLanes(),
            .failures = &service.extensions.failures,
        };
    }

    fn executePrismPoint(
        self: *PbrRenderer,
        input: *frame.FrameInput,
        prism_frame: ?PrismFrame,
        point: prism.RenderHookPoint,
        scene: ?Target,
        depth: ?gpu.TextureViewHandle,
    ) !void {
        const service = self.prism_service orelse return;
        const current = prism_frame orelse return;
        var context = self.extensionContext(input, current, point, scene, depth);
        _ = try service.executeExtensions(&context);
    }

    /// Records the external graph passes compiled ahead of the built-in pass `before` (all remaining
    /// ones when null), with the attachments that exist at this position of the frame.
    fn advancePrismGraph(
        self: *PbrRenderer,
        input: *frame.FrameInput,
        prism_frame: ?PrismFrame,
        cursor: *prism.gpu_passes.Cursor,
        before: ?[]const u8,
        point: prism.RenderHookPoint,
        scene: ?Target,
        depth: ?gpu.TextureViewHandle,
    ) !void {
        const service = self.prism_service orelse return;
        const current = prism_frame orelse return;
        if (service.extensions.gpu.count() == 0) return;
        const graph = service.extensions.passes orelse return error.PassGraphNotAttached;
        var context = self.extensionContext(input, current, point, scene, depth);
        _ = try service.extensions.gpu.advance(graph, cursor, before, &context);
    }

    fn recordPrismPhase(
        self: *PbrRenderer,
        input: *frame.FrameInput,
        prism_frame: ?PrismFrame,
        phase: prism.RenderPhase,
        scene: Target,
        depth: gpu.TextureViewHandle,
    ) !void {
        const service = self.prism_service orelse return;
        const current = prism_frame orelse return;
        const point: prism.RenderHookPoint = if (phase == .transparent) .before_bloom else .after_opaque;
        var context = self.extensionContext(input, current, point, scene, depth);
        try service.recordPhase(phase, &context);
    }

    /// Runs `body` between the per-presented-frame extension work: retirement and preparation before the
    /// views, the release fence after them.
    fn renderViews(self: *PbrRenderer, input: *frame.FrameInput) !void {
        const service = self.prism_service orelse return self.renderAllViews(input);
        service.beginDeviceFrame(input.device);
        var any_view = self.frame_active;
        for (self.view_renderers.items) |view_renderer| any_view = any_view or view_renderer.frame_active;
        if (any_view) try service.runPrepare(input.device, input.recorder);
        try self.renderAllViews(input);
        service.endDeviceFrame(input.device, input.recorder);
    }

    pub fn frameRenderer(self: *PbrRenderer) frame.FrameRenderer {
        // Runs before the unlit mesh renderer so a PBR frame replaces the unlit pass.
        return .{ .name = "official.render.3d.gpu.pbr", .ctx = self, .order = frame.Order.world - 10, .render = renderThunk, .release = releaseThunk, .frame_result = frameResultThunk, .forget_texture = forgetTextureThunk };
    }

    fn renderThunk(ctx: *anyopaque, input: *frame.FrameInput) anyerror!void {
        const self: *PbrRenderer = @ptrCast(@alignCast(ctx));
        try self.render(input);
    }

    fn frameResultThunk(ctx: *anyopaque, submitted: bool) void {
        const self: *PbrRenderer = @ptrCast(@alignCast(ctx));
        if (self.prism_service) |service| service.deviceFrameResult(submitted);
        if (self.view_renderers.items.len > 0) {
            frameResultForRenderer(self, submitted);
            for (self.view_renderers.items) |view_renderer| frameResultForRenderer(view_renderer, submitted);
            return;
        }
        frameResultForRenderer(self, submitted);
    }

    fn frameResultForRenderer(self: *PbrRenderer, submitted: bool) void {
        if (submitted) {
            self.commitMotionHistory();
            if (self.screen) |*screen| if (screen.pending_write) |write_idx| {
                screen.history_read = write_idx;
                screen.history_valid = true;
                screen.pending_write = null;
                screen.history_key = screen.pending_history_key orelse 0;
                screen.pending_history_key = null;
                screen.frame_index +%= 1;
            };
            if (self.taa_pending_write) |write_idx| {
                self.taa_history_read = write_idx;
                self.taa_history_valid = true;
                self.taa_history_pre_gain = self.taa_pending_pre_gain;
            }
            self.taa_pending_write = null;
            if (self.timing) |*t| t.last_recorded = null;
            self.submission_serial +%= 1;
            self.pipeline_cache.setSubmissionSerial(self.submission_serial);
            if (self.pending_fence_slot) |slot_idx| {
                self.fence_slots[slot_idx].serial = self.submission_serial;
                self.pending_fence_slot = null;
            }
            return;
        }
        if (self.pending_fence_slot) |slot_idx| {
            self.fence_slots[slot_idx].state = .idle;
            self.fence_slots[slot_idx].serial = 0;
            self.pending_fence_slot = null;
        }
        self.invalidateRecordedFrame();
    }

    fn pollSubmissionCompletions(self: *PbrRenderer, device: gpu.GpuDevice) void {
        device.poll(false);
        for (&self.fence_slots) |*slot| {
            switch (slot.state) {
                .idle => {},
                .recorded => {
                    const staging = slot.staging orelse {
                        slot.state = .idle;
                        continue;
                    };
                    const ticket = device.beginReadback(staging, 0, 4) catch {
                        slot.state = .idle;
                        continue;
                    };
                    slot.ticket = ticket;
                    slot.state = .reading;
                },
                .reading => {
                    const ticket = slot.ticket orelse {
                        slot.state = .idle;
                        continue;
                    };
                    var buf: [4]u8 = undefined;
                    if (device.pollReadback(ticket, &buf)) |done| {
                        if (done) {
                            self.markSubmissionCompleted(slot.serial);
                            slot.ticket = null;
                            slot.state = .idle;
                        }
                    } else |_| {
                        device.cancelReadback(ticket);
                        slot.ticket = null;
                        slot.state = .idle;
                    }
                },
            }
        }
    }

    fn recordSubmissionFence(self: *PbrRenderer, device: gpu.GpuDevice, rec: *gpu.CommandRecorder) void {
        if (self.fence_src == null) {
            self.fence_src = device.createBuffer(.{
                .label = "pbr submission fence src",
                .size = 4,
                .usage = .{ .copy_src = true, .copy_dst = true },
            }) catch return;
        }
        const src = self.fence_src orelse return;
        for (0..self.fence_slots.len) |offset| {
            const idx = (self.fence_cursor + offset) % self.fence_slots.len;
            const slot = &self.fence_slots[idx];
            if (slot.state != .idle) continue;
            if (slot.staging == null) {
                slot.staging = device.createBuffer(.{
                    .label = "pbr submission fence staging",
                    .size = 4,
                    .usage = .{ .map_read = true, .copy_dst = true },
                }) catch return;
            }
            rec.copyBufferToBuffer(src, 0, slot.staging.?, 0, 4) catch return;
            slot.state = .recorded;
            slot.serial = self.submission_serial + 1;
            self.pending_fence_slot = idx;
            self.fence_cursor = (idx + 1) % self.fence_slots.len;
            return;
        }
    }

    fn invalidateRecordedFrame(self: *PbrRenderer) void {
        self.exposure_history_valid = false;
        self.vol_history_valid = false;
        self.motion_history_valid = false;
        self.taa_history_valid = false;
        self.taa_pending_write = null;
        self.model_history_pending.clearRetainingCapacity();
        if (self.screen) |*screen| {
            screen.history_valid = false;
            screen.pending_write = null;
            screen.pending_history_key = null;
        }
        if (self.prism_service) |service| {
            if (self.prism_view) |view_id| {
                if (service.views.getView(view_id)) |view| view.history_valid = false;
                service.history.resetView(view_id);
            }
        }
        self.gi.valid = false;
        self.dir_atlas_valid = false;
        self.local_atlas_valid = false;
        for (&self.dir_cascade_cache) |*key| key.invalidate();
        for (&self.local_tile_cache) |*key| key.invalidate();
        if (self.timing) |*t| t.abortRecorded();
        self.rendered_this_frame = false;
        self.base.pbr_rendered = false;
        self.base.resetPbrDepth();
    }

    fn forgetTextureThunk(ctx: *anyopaque, _: gpu.GpuDevice, _: graphics.TextureId) void {
        const self: *PbrRenderer = @ptrCast(@alignCast(ctx));
        // Shared texture deletion happens outside frame recording.
        if (self.groups) |*groups| groups.clear();
        self.dir_atlas_valid = false;
        self.local_atlas_valid = false;
        for (&self.dir_cascade_cache) |*key| key.invalidate();
        for (&self.local_tile_cache) |*key| key.invalidate();
    }

    fn releaseThunk(ctx: *anyopaque, device: gpu.GpuDevice) void {
        const self: *PbrRenderer = @ptrCast(@alignCast(ctx));
        if (self.prism_service) |service| service.releaseDevice(device);
        for (self.view_renderers.items) |view_renderer| view_renderer.releaseGpu(device);
        self.releaseGpu(device);
    }

    // --------------------------------------------------------------------------------------------
    // Backend vtable (ECS-facing frontend)
    // --------------------------------------------------------------------------------------------

    pub fn vtable(self: *PbrRenderer) pbr.PbrBackendVTable {
        var vt: pbr.PbrBackendVTable = .{
            .ctx = self,
            .beginPbrFrame = beginPbrFrame,
            .submitLitMesh = submitLitMesh,
            .submitShadowCaster = submitShadowCaster,
            .setDrawLayers = setDrawLayers,
            .setJointMatrices = setJointMatrices,
            .setMorphWeights = setMorphWeights,
            .setCustomMaterial = setCustomMaterial,
            .setCustomShaderEntries = setCustomShaderEntries,
            .endPbrFrame = endPbrFrame,
            .noteCullingDiagnostics = noteCullingDiagnostics,
        };
        if (@hasField(pbr.PbrBackendVTable, "setCustomPassShaders")) {
            vt.setCustomPassShaders = setCustomPassShaders;
        }
        if (@hasField(pbr.PbrBackendVTable, "setCustomBindings")) {
            const FnPtr = @typeInfo(@FieldType(pbr.PbrBackendVTable, "setCustomBindings")).optional.child;
            const Args = std.meta.ArgsTuple(@typeInfo(FnPtr).pointer.child);
            const Param2 = @TypeOf(@as(Args, undefined)[2]);
            const Thunk = struct {
                fn call(raw: *anyopaque, bindings: []const materials.BindingDesc, resources: Param2) void {
                    const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
                    const view = owner.active_view_renderer orelse return;
                    view.setCustomBindingsImpl(bindings, resources);
                }
            };
            vt.setCustomBindings = Thunk.call;
        }
        if (@hasField(pbr.PbrBackendVTable, "dispatchCompute")) {
            const FnPtr = @typeInfo(@FieldType(pbr.PbrBackendVTable, "dispatchCompute")).optional.child;
            const Args = std.meta.ArgsTuple(@typeInfo(FnPtr).pointer.child);
            const ReqType = @TypeOf(@as(Args, undefined)[1]);
            const Thunk = struct {
                fn call(raw: *anyopaque, req: ReqType) anyerror!void {
                    const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
                    const view = owner.active_view_renderer orelse owner;
                    try view.dispatchComputeImpl(req);
                }
            };
            vt.dispatchCompute = Thunk.call;
        }
        return vt;
    }

    fn getViewRenderer(self: *PbrRenderer, camera_key: u64) !*PbrRenderer {
        if (self.primary_camera_key == camera_key) return self;
        for (self.view_renderers.items) |view_renderer| {
            if (view_renderer.frame_data.camera_key == camera_key) return view_renderer;
        }
        if (self.primary_camera_key == null) {
            self.primary_camera_key = camera_key;
            return self;
        }
        // The primary camera may still submit later in this frame, so whether this one replaces it is only known
        // when the frame renders (see `reclaimIdlePrimary`).
        const view_renderer = try self.allocator.create(PbrRenderer);
        errdefer self.allocator.destroy(view_renderer);
        view_renderer.* = try PbrRenderer.init(self.allocator, self.base);
        errdefer view_renderer.deinit();
        view_renderer.prism_service = self.prism_service;
        view_renderer.material_registry = self.material_registry;
        view_renderer.shader_buffer_registry = self.shader_buffer_registry;
        try self.view_renderers.append(self.allocator, view_renderer);
        return view_renderer;
    }

    /// Destroys cached child renderers that did not receive a frame from the current camera set.
    fn pruneInactiveViewRenderers(self: *PbrRenderer) void {
        var index: usize = 0;
        while (index < self.view_renderers.items.len) {
            const view_renderer = self.view_renderers.items[index];
            if (view_renderer.frame_active) {
                index += 1;
                continue;
            }
            self.destroyViewRenderer(index);
        }
    }

    fn destroyViewRenderer(self: *PbrRenderer, index: usize) void {
        const view_renderer = self.view_renderers.orderedRemove(index);
        if (self.active_view_renderer == view_renderer) self.active_view_renderer = null;
        if (self.prism_service) |service| view_renderer.detachPrismService(service);
        view_renderer.deinit();
        self.allocator.destroy(view_renderer);
    }

    /// Frames the primary camera may miss while others render before its GPU resources are released.
    const primary_idle_release_frames = 120;

    /// Puts the primary renderer to use when its camera is gone. Runs once every camera of the frame has submitted,
    /// after pruning, so all remaining child views are active.
    ///
    /// A camera that appeared this frame takes the renderer over at once: it has no GPU state yet, and reuses the
    /// primary's pipelines, targets and environment maps. Cameras that already have a renderer keep it; the primary
    /// then waits through short absences and finally releases its GPU memory until a new camera needs it.
    fn reclaimIdlePrimary(self: *PbrRenderer, device: gpu.GpuDevice) !void {
        if (self.frame_active or self.view_renderers.items.len == 0) {
            self.primary_idle_frames = 0;
            return;
        }
        for (self.view_renderers.items, 0..) |view_renderer, index| {
            if (view_renderer.gpu == null) return self.adoptSubmission(index);
        }
        if (self.primary_camera_key == null) return;
        self.primary_idle_frames += 1;
        if (self.primary_idle_frames < primary_idle_release_frames) return;
        self.resetCameraState();
        self.releaseGpu(device);
        self.primary_camera_key = null;
        self.primary_idle_frames = 0;
    }

    /// Per-frame submission state written between `beginPbrFrame` and `endPbrFrame`. Its slices point into its own
    /// lists or at caller memory, so moving all of it together keeps them valid.
    const submission_fields = [_][]const u8{
        "queued_draws",
        "shadow_casters",
        "draw_custom_data",
        "shadow_caster_custom_data",
        "draw_custom_bindings_pool",
        "draw_custom_resources_pool",
        "morph_weight_data",
        "dir_lights_copy",
        "point_lights_copy",
        "spot_lights_copy",
        "rect_lights_copy",
        "reflection_probes_copy",
        "frame_data",
        "frame_active",
        "submission_order",
    };

    /// Moves the submission of child view `index`, which never rendered, into this idle renderer and drops the child.
    fn adoptSubmission(self: *PbrRenderer, index: usize) !void {
        const view_renderer = self.view_renderers.items[index];
        // Both renderers share one allocator, so the dispatches change owner by moving.
        try self.queued_compute_dispatches.appendSlice(self.allocator, view_renderer.queued_compute_dispatches.items);
        view_renderer.queued_compute_dispatches.clearRetainingCapacity();
        self.resetCameraState();
        inline for (submission_fields) |name| {
            std.mem.swap(@FieldType(PbrRenderer, name), &@field(self, name), &@field(view_renderer, name));
        }
        self.primary_camera_key = self.frame_data.camera_key;
        self.primary_idle_frames = 0;
        self.destroyViewRenderer(index);
    }

    /// Forgets everything accumulated for the previous camera: temporal histories, shadow caches, volumetric light
    /// slots and the Prism view. Pipelines, targets and environment maps do not depend on the camera and stay.
    fn resetCameraState(self: *PbrRenderer) void {
        self.invalidateRecordedFrame();
        self.model_history.clearRetainingCapacity();
        self.joint_history.clearRetainingCapacity();
        self.morph_history.clearRetainingCapacity();
        self.vol_sp_fader.reset();
        self.vol_pt_fader.reset();
        self.releasePrismView();
    }

    fn releasePrismView(self: *PbrRenderer) void {
        const service = self.prism_service orelse return;
        if (self.prism_view) |view| _ = service.destroyView(view);
        self.prism_view = null;
    }

    fn noteCullingDiagnostics(raw: *anyopaque, execution_mode: u8, fallback_reason: u8) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        owner.pending_culling_mode = execution_mode;
        owner.pending_culling_fallback = fallback_reason;
    }

    fn beginPbrFrame(raw: *anyopaque, data: *const pbr.ExtractedPbrFrame) anyerror!void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = try owner.getViewRenderer(data.camera_key);
        self.pending_culling_mode = owner.pending_culling_mode;
        self.pending_culling_fallback = owner.pending_culling_fallback;
        owner.active_view_renderer = self;
        owner.submission_count += 1;
        self.submission_order = owner.submission_count;
        try self.beginPbrFrameDirect(data);
    }

    fn beginPbrFrameDirect(self: *PbrRenderer, data: *const pbr.ExtractedPbrFrame) !void {
        const a = self.allocator;
        self.queued_draws.clearRetainingCapacity();
        self.model_history_pending.clearRetainingCapacity();
        self.shadow_casters.clearRetainingCapacity();
        self.draw_custom_data.clearRetainingCapacity();
        self.shadow_caster_custom_data.clearRetainingCapacity();
        self.draw_custom_bindings_pool.clearRetainingCapacity();
        self.draw_custom_resources_pool.clearRetainingCapacity();
        self.morph_weight_data.clearRetainingCapacity();
        self.resetPendingCustomState();
        self.dir_lights_copy.clearRetainingCapacity();
        self.point_lights_copy.clearRetainingCapacity();
        self.spot_lights_copy.clearRetainingCapacity();
        self.rect_lights_copy.clearRetainingCapacity();
        self.reflection_probes_copy.clearRetainingCapacity();
        try self.dir_lights_copy.appendSlice(a, data.directional_lights);
        try self.point_lights_copy.appendSlice(a, data.point_lights);
        try self.spot_lights_copy.appendSlice(a, data.spot_lights);
        try self.rect_lights_copy.appendSlice(a, data.rect_lights);
        try self.reflection_probes_copy.appendSlice(a, data.reflection_probes);
        self.frame_data = data.*;
        self.frame_data.directional_lights = self.dir_lights_copy.items;
        self.frame_data.point_lights = self.point_lights_copy.items;
        self.frame_data.spot_lights = self.spot_lights_copy.items;
        self.frame_data.rect_lights = self.rect_lights_copy.items;
        self.frame_data.reflection_probes = self.reflection_probes_copy.items;
        self.frame_active = true;
    }

    fn resetPendingCustomState(self: *PbrRenderer) void {
        self.pending_layers = pbr.DEFAULT_LAYER;
        self.pending_joint_matrices = null;
        self.pending_morph_count = 0;
        self.pending_material_handle = null;
        self.pending_material_type_id = 0;
        self.pending_spec_key_hash = 0;
        self.pending_pipeline_state = .{};
        self.pending_custom_uniforms = null;
        self.pending_custom_vs_wgsl = null;
        self.pending_custom_fs_wgsl = null;
        self.pending_vertex_entry = "main";
        self.pending_fragment_entry = "main";
        self.pending_custom_shadow_vs_wgsl = null;
        self.pending_custom_shadow_fs_wgsl = null;
        self.pending_shadow_vertex_entry = "main";
        self.pending_shadow_fragment_entry = "main";
        self.pending_custom_prepass_vs_wgsl = null;
        self.pending_custom_prepass_fs_wgsl = null;
        self.pending_prepass_vertex_entry = "main";
        self.pending_prepass_fragment_entry = "main";
        self.pending_custom_bindings = &.{};
        self.pending_custom_resources.clearRetainingCapacity();
    }

    fn submitLitMesh(raw: *anyopaque, entity_key: u64, mesh_asset: u64, model_matrix: [16]f32, mvp_matrix: [16]f32, material: pbr.StandardMaterial, tint: [4]f32) anyerror!void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return error.PbrFrameNotActive;
        const previous = if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key)
            self.model_history.get(entity_key)
        else
            null;
        const prev_model = previous orelse model_matrix;
        const b_start: u32 = @intCast(self.draw_custom_bindings_pool.items.len);
        const b_len: u32 = @intCast(self.pending_custom_bindings.len);
        if (b_len > 0) {
            try self.draw_custom_bindings_pool.appendSlice(self.allocator, self.pending_custom_bindings);
        }
        const r_start: u32 = @intCast(self.draw_custom_resources_pool.items.len);
        const r_len: u32 = @intCast(self.pending_custom_resources.items.len);
        if (r_len > 0) {
            try self.draw_custom_resources_pool.appendSlice(self.allocator, self.pending_custom_resources.items);
        }
        try self.draw_custom_data.append(self.allocator, .{
            .bindings_start = b_start,
            .bindings_len = b_len,
            .resources_start = r_start,
            .resources_len = r_len,
            .shadow_vs_wgsl = self.pending_custom_shadow_vs_wgsl,
            .shadow_fs_wgsl = self.pending_custom_shadow_fs_wgsl,
            .shadow_vertex_entry = self.pending_shadow_vertex_entry,
            .shadow_fragment_entry = self.pending_shadow_fragment_entry,
            .prepass_vs_wgsl = self.pending_custom_prepass_vs_wgsl,
            .prepass_fs_wgsl = self.pending_custom_prepass_fs_wgsl,
            .prepass_vertex_entry = self.pending_prepass_vertex_entry,
            .prepass_fragment_entry = self.pending_prepass_fragment_entry,
        });
        errdefer _ = self.draw_custom_data.pop();
        const morph_range = try self.takePendingMorphWeights();
        var qdraw: layout.QueuedPbrDraw = .{
            .entity_key = entity_key,
            .mesh_asset = mesh_asset,
            .model_matrix = model_matrix,
            .prev_model_matrix = prev_model,
            .motion_history_valid = previous != null and material.alpha_mode != .blend,
            .mvp_matrix = mvp_matrix,
            .material = material,
            .material_handle = self.pending_material_handle,
            .material_type_id = self.pending_material_type_id,
            .spec_key_hash = self.pending_spec_key_hash,
            .pipeline_state = self.pending_pipeline_state,
            .custom_uniforms = self.pending_custom_uniforms,
            .custom_vs_wgsl = self.pending_custom_vs_wgsl,
            .custom_fs_wgsl = self.pending_custom_fs_wgsl,
            .vertex_entry = self.pending_vertex_entry,
            .fragment_entry = self.pending_fragment_entry,
            .tint = tint,
            .layers = self.pending_layers,
            .joint_matrices = self.pending_joint_matrices,
            .morph_weights = morph_range,
        };
        if (@hasField(layout.QueuedPbrDraw, "custom_shadow_vs_wgsl")) qdraw.custom_shadow_vs_wgsl = self.pending_custom_shadow_vs_wgsl;
        if (@hasField(layout.QueuedPbrDraw, "custom_shadow_fs_wgsl")) qdraw.custom_shadow_fs_wgsl = self.pending_custom_shadow_fs_wgsl;
        if (@hasField(layout.QueuedPbrDraw, "shadow_vertex_entry")) qdraw.shadow_vertex_entry = self.pending_shadow_vertex_entry;
        if (@hasField(layout.QueuedPbrDraw, "shadow_fragment_entry")) qdraw.shadow_fragment_entry = self.pending_shadow_fragment_entry;
        try self.queued_draws.append(self.allocator, qdraw);
        self.resetPendingCustomState();
    }

    fn commitMotionHistory(self: *PbrRenderer) void {
        if (!self.rendered_this_frame) return;
        std.mem.swap(@TypeOf(self.model_history), &self.model_history, &self.model_history_pending);
        self.model_history_pending.clearRetainingCapacity();
        std.mem.swap(@TypeOf(self.joint_history), &self.joint_history, &self.joint_history_pending);
        std.mem.swap(@TypeOf(self.joint_history_data), &self.joint_history_data, &self.joint_history_data_pending);
        std.mem.swap(@TypeOf(self.morph_history), &self.morph_history, &self.morph_history_pending);
        std.mem.swap(@TypeOf(self.morph_history_data), &self.morph_history_data, &self.morph_history_data_pending);
        self.previous_camera_key = self.frame_data.camera_key;
        self.previous_view_proj = self.frame_data.view_proj;
        self.motion_history_valid = true;
    }

    fn stageMotionHistory(self: *PbrRenderer) !void {
        self.model_history_pending.clearRetainingCapacity();
        self.joint_history_pending.clearRetainingCapacity();
        self.joint_history_data_pending.clearRetainingCapacity();
        self.morph_history_pending.clearRetainingCapacity();
        self.morph_history_data_pending.clearRetainingCapacity();
        for (self.queued_draws.items) |draw| {
            try self.model_history_pending.put(self.allocator, draw.entity_key, draw.model_matrix);
            if (draw.morph_weights[1] > 0) {
                const weights = self.morph_weight_data.items[draw.morph_weights[0]..][0..draw.morph_weights[1]];
                const range = [2]u32{ @intCast(self.morph_history_data_pending.items.len), draw.morph_weights[1] };
                try self.morph_history_data_pending.appendSlice(self.allocator, weights);
                try self.morph_history_pending.put(self.allocator, draw.entity_key, range);
            }
            if (draw.joint_matrices) |joints| {
                if (joints.len == 0) continue;
                const range = [2]u32{ @intCast(self.joint_history_data_pending.items.len), @intCast(joints.len) };
                try self.joint_history_data_pending.appendSlice(self.allocator, joints);
                try self.joint_history_pending.put(self.allocator, draw.entity_key, range);
            }
        }
    }

    fn setDrawLayers(raw: *anyopaque, layers: u32) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        self.pending_layers = layers;
    }

    fn setJointMatrices(raw: *anyopaque, joint_matrices: []const [16]f32) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        self.pending_joint_matrices = joint_matrices;
    }

    fn setMorphWeights(raw: *anyopaque, weights: []const f32) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        const count = @min(weights.len, max_morph_weights);
        @memcpy(self.pending_morph_weights[0..count], weights[0..count]);
        self.pending_morph_count = @intCast(count);
    }

    /// Moves the pending morph weights into the frame's weight list and returns their `{ offset, count }`.
    fn takePendingMorphWeights(self: *PbrRenderer) ![2]u32 {
        if (self.pending_morph_count == 0) return .{ 0, 0 };
        const offset: u32 = @intCast(self.morph_weight_data.items.len);
        try self.morph_weight_data.appendSlice(self.allocator, self.pending_morph_weights[0..self.pending_morph_count]);
        return .{ offset, self.pending_morph_count };
    }

    fn setCustomMaterial(
        raw: *anyopaque,
        handle: ?pbr.MaterialHandle,
        type_id: u64,
        spec_key_hash: u64,
        pipeline_state: render_3d.materials.MaterialPipelineState,
        uniforms: ?[]const u8,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
    ) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        self.pending_material_handle = handle;
        self.pending_material_type_id = type_id;
        self.pending_spec_key_hash = spec_key_hash;
        self.pending_pipeline_state = pipeline_state;
        self.pending_custom_uniforms = uniforms;
        self.pending_custom_vs_wgsl = vs_wgsl;
        self.pending_custom_fs_wgsl = fs_wgsl;
        self.pending_vertex_entry = "main";
        self.pending_fragment_entry = "main";
    }

    fn setCustomShaderEntries(raw: *anyopaque, vertex_entry: []const u8, fragment_entry: []const u8) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        self.pending_vertex_entry = vertex_entry;
        self.pending_fragment_entry = fragment_entry;
    }

    fn setCustomPassShaders(
        raw: *anyopaque,
        pass: materials.PassKind,
        vertex_entry: []const u8,
        fragment_entry: []const u8,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
    ) void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return;
        switch (pass) {
            .forward, .screen_transport => {
                self.pending_vertex_entry = vertex_entry;
                self.pending_fragment_entry = fragment_entry;
                self.pending_custom_vs_wgsl = vs_wgsl;
                self.pending_custom_fs_wgsl = fs_wgsl;
            },
            .shadow_pass => {
                self.pending_shadow_vertex_entry = vertex_entry;
                self.pending_shadow_fragment_entry = fragment_entry;
                self.pending_custom_shadow_vs_wgsl = vs_wgsl;
                self.pending_custom_shadow_fs_wgsl = fs_wgsl;
            },
            .depth_prepass => {
                self.pending_prepass_vertex_entry = vertex_entry;
                self.pending_prepass_fragment_entry = fragment_entry;
                self.pending_custom_prepass_vs_wgsl = vs_wgsl;
                self.pending_custom_prepass_fs_wgsl = fs_wgsl;
            },
            .motion_vectors => {},
        }
    }

    fn setCustomBindingsImpl(self: *PbrRenderer, bindings: []const materials.BindingDesc, resources: anytype) void {
        self.pending_custom_bindings = bindings;
        self.pending_custom_resources.clearRetainingCapacity();
        for (resources) |r| {
            if (@TypeOf(r) == materials.CustomResourceBinding) {
                self.pending_custom_resources.append(self.allocator, r) catch {};
            } else {
                // Adapt ShaderBufferBinding-style structs if provided by frontend.
                const crb = materials.CustomResourceBinding{
                    .group = if (@hasField(@TypeOf(r), "group")) r.group else 0,
                    .binding = r.binding,
                    .kind = .storage_buffer,
                    .buffer_index = if (@hasField(@TypeOf(r), "buffer")) r.buffer.index else if (@hasField(@TypeOf(r), "buffer_index")) r.buffer_index else 0,
                    .buffer_generation = if (@hasField(@TypeOf(r), "buffer")) r.buffer.generation else if (@hasField(@TypeOf(r), "buffer_generation")) r.buffer_generation else 0,
                    .allow_fallback = if (@hasField(@TypeOf(r), "allow_fallback")) r.allow_fallback else false,
                };
                self.pending_custom_resources.append(self.allocator, crb) catch {};
            }
        }
    }

    fn convertCustomResourceBinding(r: materials.CustomResourceBinding) ComputeResourceBinding {
        return .{
            .group = r.group,
            .binding = r.binding,
            .resource = switch (r.kind) {
                .storage_buffer => .{ .shader_buffer = .{ .index = r.buffer_index, .generation = r.buffer_generation } },
                .storage_texture => .{ .storage_texture = r.texture_id },
                .sampled_texture => .{ .sampled_texture = r.texture_id },
                .sampler => .{ .sampler_id = r.sampler_id },
                .uniform_bytes => .{ .uniform_bytes = .{ .bytes = r.uniform_bytes } },
            },
        };
    }

    fn dispatchComputeImpl(self: *PbrRenderer, req: anytype) !void {
        const T = @TypeOf(req);
        if (T == QueuedComputeDispatch) {
            try self.queueComputeDispatch(req);
            return;
        }
        if (T == materials.ComputeDispatchDesc) {
            if (@hasField(materials.ComputeDispatchDesc, "pipeline")) {
                const pipeline = req.pipeline orelse return error.MissingComputePipeline;
                if (pipeline.shader.compiled_cs_wgsl == null) return error.MissingComputeShader;
                var scratch: std.ArrayList(ComputeResourceBinding) = .empty;
                defer scratch.deinit(self.allocator);
                if (@hasField(materials.ComputeDispatchDesc, "resources")) {
                    for (req.resources) |r| {
                        try scratch.append(self.allocator, convertCustomResourceBinding(r));
                    }
                }
                try self.queueComputeDispatch(.{
                    .pipeline = pipeline,
                    .dispatch = req,
                    .resources = scratch.items,
                });
            } else {
                return error.MissingComputePipeline;
            }
            return;
        }
        if (@hasField(T, "pipeline") and @hasField(T, "dispatch")) {
            var q = QueuedComputeDispatch{
                .pipeline = req.pipeline,
                .dispatch = req.dispatch,
            };
            if (@hasField(T, "resources")) {
                var scratch: std.ArrayList(ComputeResourceBinding) = .empty;
                defer scratch.deinit(self.allocator);
                for (req.resources) |r| {
                    if (@TypeOf(r) == ComputeResourceBinding) {
                        try scratch.append(self.allocator, r);
                    } else if (@TypeOf(r) == materials.CustomResourceBinding) {
                        try scratch.append(self.allocator, convertCustomResourceBinding(r));
                    }
                }
                q.resources = scratch.items;
                try self.queueComputeDispatch(q);
            } else {
                try self.queueComputeDispatch(q);
            }
        }
    }

    fn resolveMaterialAlphaMode(self: *const PbrRenderer, handle: ?pbr.MaterialHandle) pbr.AlphaMode {
        const mh = handle orelse return .opaque_;
        const reg = self.material_registry orelse return .opaque_;
        const mat = reg.getConst(mh) orelse return .opaque_;
        return mat.alpha_mode;
    }

    fn submitShadowCaster(raw: *anyopaque, mesh_asset: u64, model_matrix: [16]f32) anyerror!void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return error.PbrFrameNotActive;
        const b_start: u32 = @intCast(self.draw_custom_bindings_pool.items.len);
        const b_len: u32 = @intCast(self.pending_custom_bindings.len);
        if (b_len > 0) {
            try self.draw_custom_bindings_pool.appendSlice(self.allocator, self.pending_custom_bindings);
        }
        const r_start: u32 = @intCast(self.draw_custom_resources_pool.items.len);
        const r_len: u32 = @intCast(self.pending_custom_resources.items.len);
        if (r_len > 0) {
            try self.draw_custom_resources_pool.appendSlice(self.allocator, self.pending_custom_resources.items);
        }
        const morph_range = try self.takePendingMorphWeights();
        try self.shadow_caster_custom_data.append(self.allocator, .{
            .material_handle = self.pending_material_handle,
            .material_type_id = self.pending_material_type_id,
            .spec_key_hash = self.pending_spec_key_hash,
            .pipeline_state = self.pending_pipeline_state,
            .bounds_expansion = self.pending_pipeline_state.bounds_expansion,
            .custom_uniforms = self.pending_custom_uniforms,
            .shadow_vs_wgsl = self.pending_custom_shadow_vs_wgsl orelse self.pending_custom_vs_wgsl,
            .shadow_fs_wgsl = self.pending_custom_shadow_fs_wgsl,
            .shadow_vertex_entry = self.pending_shadow_vertex_entry,
            .shadow_fragment_entry = self.pending_shadow_fragment_entry,
            .bindings_start = b_start,
            .bindings_len = b_len,
            .resources_start = r_start,
            .resources_len = r_len,
            .joint_matrices = self.pending_joint_matrices,
            .morph_weights = morph_range,
            .alpha_mode = self.resolveMaterialAlphaMode(self.pending_material_handle),
        });
        errdefer _ = self.shadow_caster_custom_data.pop();
        var caster: layout.QueuedShadowCaster = .{ .mesh_asset = mesh_asset, .model_matrix = model_matrix, .layers = self.pending_layers };
        if (@hasField(layout.QueuedShadowCaster, "material_handle")) caster.material_handle = self.pending_material_handle;
        if (@hasField(layout.QueuedShadowCaster, "material_type_id")) caster.material_type_id = self.pending_material_type_id;
        if (@hasField(layout.QueuedShadowCaster, "spec_key_hash")) caster.spec_key_hash = self.pending_spec_key_hash;
        if (@hasField(layout.QueuedShadowCaster, "bounds_expansion")) caster.bounds_expansion = self.pending_pipeline_state.bounds_expansion;
        if (@hasField(layout.QueuedShadowCaster, "custom_vs_wgsl")) caster.custom_vs_wgsl = self.pending_custom_shadow_vs_wgsl orelse self.pending_custom_vs_wgsl;
        try self.shadow_casters.append(self.allocator, caster);
        self.resetPendingCustomState();
    }

    fn endPbrFrame(raw: *anyopaque) anyerror!void {
        const owner: *PbrRenderer = @ptrCast(@alignCast(raw));
        const self = owner.active_view_renderer orelse return error.PbrFrameNotActive;
        try self.endPbrFrameDirect();
        owner.active_view_renderer = null;
    }

    fn endPbrFrameDirect(self: *PbrRenderer) !void {
        _ = self;
    }

    // --------------------------------------------------------------------------------------------
    // GPU lifetime
    // --------------------------------------------------------------------------------------------

    fn ensureGpu(self: *PbrRenderer, device: gpu.GpuDevice) !*Gpu {
        if (self.gpu) |g| return g;
        self.device = device;
        const g = try Gpu.init(self.allocator, device);
        errdefer g.deinit();
        var ring = try frame_res.Ring.init(self.allocator, device, 1024 * 1024);
        errdefer ring.deinit();
        const ring_entry = struct {
            fn group(gp: *Gpu, lay: gpu.BindGroupLayoutHandle, buf: gpu.BufferHandle, size: u64) !gpu.BindGroupHandle {
                return gp.newBindGroup(.{ .layout = lay, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buf, .size = size } } }} });
            }
        };
        self.g_sky = try ring_entry.group(g, g.l_u_sky, ring.buffer, @sizeOf(layout.SkyUniforms));
        self.g_ssao = try ring_entry.group(g, g.l_u_ssao, ring.buffer, @sizeOf(layout.SsaoParams));
        self.g_blur = try ring_entry.group(g, g.l_u_blur, ring.buffer, @sizeOf(layout.SsaoBlurParams));
        self.g_bloom = try ring_entry.group(g, g.l_u_bloom, ring.buffer, @sizeOf(layout.BloomParams));
        self.g_post = try ring_entry.group(g, g.l_u_post, ring.buffer, @sizeOf(layout.PostFxParams));
        self.ring = ring;
        self.groups = frame_res.GroupCache.init(self.allocator, device);
        self.gpu = g;
        return g;
    }

    const FeatureBlit = struct {
        shader: gpu.ShaderModuleHandle,
        layout: gpu.BindGroupLayoutHandle,
        pipeline_layout: gpu.PipelineLayoutHandle,
        pipeline: gpu.RenderPipelineHandle,
        sampler: gpu.SamplerHandle,

        fn init(device: gpu.GpuDevice) !FeatureBlit {
            const shader = try device.createShaderModule(.{ .label = "feature blit", .wgsl = @embedFile("../shaders/feature_blit.wgsl") });
            errdefer device.destroyShaderModule(shader);
            const bind_layout = try device.createBindGroupLayout(.{ .entries = &.{
                .{ .binding = 0, .visibility = .{ .fragment = true }, .kind = .{ .texture = .{} } },
                .{ .binding = 1, .visibility = .{ .fragment = true }, .kind = .{ .sampler = .{} } },
            } });
            errdefer device.destroyBindGroupLayout(bind_layout);
            const pipeline_layout = try device.createPipelineLayout(.{ .bind_group_layouts = &.{bind_layout} });
            errdefer device.destroyPipelineLayout(pipeline_layout);
            const pipeline = try device.createRenderPipeline(.{
                .label = "feature blit",
                .layout = pipeline_layout,
                .shader = shader,
                .color_targets = &.{.{ .format = .rgba8_unorm }},
            });
            errdefer device.destroyRenderPipeline(pipeline);
            const sampler = try device.createSampler(.{ .mag_filter = .linear, .min_filter = .linear });
            return .{ .shader = shader, .layout = bind_layout, .pipeline_layout = pipeline_layout, .pipeline = pipeline, .sampler = sampler };
        }

        fn deinit(self: FeatureBlit, device: gpu.GpuDevice) void {
            device.destroySampler(self.sampler);
            device.destroyRenderPipeline(self.pipeline);
            device.destroyPipelineLayout(self.pipeline_layout);
            device.destroyBindGroupLayout(self.layout);
            device.destroyShaderModule(self.shader);
        }
    };

    const FeatureArray = struct {
        texture: gpu.TextureHandle,
        view: gpu.TextureViewHandle,
        buffer: gpu.BufferHandle,
        groups: []gpu.BindGroupHandle,
        /// Bit 0 specular, 1 height, 2 any spot, 3 any point, 4 decal, 5 any rect, 6 specular color,
        /// 8 transmission, 9 anisotropy.
        copied: u16 = 0,
    };

    fn featureKey(ids: []const u64) u64 {
        var hash: u64 = 0x9e3779b97f4a7c15;
        for (ids) |id| hash = hash *% 0x100000001b3 ^ id;
        return hash;
    }

    fn destroyFeatureArrays(self: *PbrRenderer, device: gpu.GpuDevice) void {
        var it = self.feature_arrays.valueIterator();
        while (it.next()) |entry| {
            for (entry.groups) |group| device.destroyBindGroup(group);
            self.allocator.free(entry.groups);
            device.destroyBuffer(entry.buffer);
            device.destroyTextureView(entry.view);
            device.destroyTexture(entry.texture);
        }
        self.feature_arrays.clearRetainingCapacity();
        if (self.feature_blit) |blit| {
            blit.deinit(device);
            self.feature_blit = null;
        }
    }

    fn featureSampleable(format: gpu.TextureFormat) bool {
        return pbr.featureMapSampleable(format.isDepth(), format == .r32_uint);
    }

    /// Builds one atlas per distinct map set before the lit pass. Each valid map is resampled into
    /// its own tile, including maps whose size or format differs from the first map.
    fn prepareFeatureArrays(self: *PbrRenderer, input: *frame.FrameInput, rec: *gpu.CommandRecorder) !void {
        const device = input.device;
        const max_dim = blk: {
            const reported = device.capabilities().limits.max_texture_dimension_2d;
            break :blk if (reported == 0) 8192 else reported;
        };
        for (self.queued_draws.items) |draw| {
            var ids: [pbr.feature_slot_count]u64 = undefined;
            featureSlots(self, draw.material, &ids);
            var any = false;
            for (ids) |id| if (id != 0) {
                any = true;
                break;
            };
            if (!any) continue;
            const key = featureKey(&ids);
            if (self.feature_arrays.contains(key)) continue;

            var sources: [pbr.feature_slot_count]?graphics.textures.Entry = @splat(null);
            var tile_count: u32 = 0;
            var max_source: u32 = 1;
            for (ids, 0..) |id, slot| {
                const entry = input.textures.get2d(id) orelse continue;
                if (!featureSampleable(entry.format)) continue;
                sources[slot] = entry;
                tile_count += 1;
                max_source = @max(max_source, @max(entry.width, entry.height));
            }
            if (tile_count == 0) continue;
            const grid = pbr.featureAtlasGrid(tile_count, max_source, max_dim);
            if (self.feature_blit == null) self.feature_blit = try FeatureBlit.init(device);
            const blit = self.feature_blit.?;

            const texture = try device.createTexture(.{
                .label = "lit feature atlas",
                .width = grid.width,
                .height = grid.height,
                .format = .rgba8_unorm,
                .usage = .{ .texture_binding = true, .copy_dst = true, .render_attachment = true },
            });
            errdefer device.destroyTexture(texture);
            const white = try self.allocator.alloc(u8, @as(usize, grid.width) * grid.height * 4);
            defer self.allocator.free(white);
            @memset(white, 255);
            try device.writeTexture(.{ .texture = texture }, white, .{ .bytes_per_row = grid.width * 4, .rows_per_image = grid.height }, .{ .width = grid.width, .height = grid.height });
            const view = try device.createTextureView(.{ .texture = texture });
            errdefer device.destroyTextureView(view);

            var rects: [pbr.feature_slot_count][4]f32 = @splat(.{ 0, 0, 0, 0 });
            var groups: std.ArrayList(gpu.BindGroupHandle) = .empty;
            errdefer {
                for (groups.items) |group| device.destroyBindGroup(group);
                groups.deinit(self.allocator);
            }
            var copied: u16 = 0;
            var tile_i: u32 = 0;
            const cell = grid.tile + 1;
            for (sources, 0..) |maybe, slot| {
                const entry = maybe orelse continue;
                const col = tile_i % grid.cols;
                const row = tile_i / grid.cols;
                const x = col * cell;
                const y = row * cell;
                const group = try device.createBindGroup(.{ .layout = blit.layout, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = entry.view } },
                    .{ .binding = 1, .resource = .{ .sampler = blit.sampler } },
                } });
                try groups.append(self.allocator, group);
                const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = view }, .load = .load }};
                try rec.beginRenderPass(.{ .label = "feature blit", .color_attachments = &attachments });
                try rec.setRenderPipeline(blit.pipeline);
                try rec.setBindGroup(0, group, &.{});
                try rec.setViewport(@floatFromInt(x), @floatFromInt(y), @floatFromInt(grid.tile), @floatFromInt(grid.tile));
                try rec.setScissor(x, y, grid.tile, grid.tile);
                try rec.draw(3, 1, 0, 0);
                try rec.endRenderPass();
                rects[slot] = .{
                    @as(f32, @floatFromInt(x)) / @as(f32, @floatFromInt(grid.width)),
                    @as(f32, @floatFromInt(y)) / @as(f32, @floatFromInt(grid.height)),
                    @as(f32, @floatFromInt(grid.tile)) / @as(f32, @floatFromInt(grid.width)),
                    @as(f32, @floatFromInt(grid.tile)) / @as(f32, @floatFromInt(grid.height)),
                };
                if (slot == 0) copied |= 1;
                if (slot == 1) copied |= 2;
                if (slot == 2) copied |= 16;
                if (slot >= pbr.featurePointSlot(0) and slot < pbr.featureSpotSlot(0)) copied |= 8;
                if (slot >= pbr.featureSpotSlot(0) and slot < pbr.featureRectSlot(0)) copied |= 4;
                if (slot >= pbr.featureRectSlot(0) and slot < pbr.feature_specular_color_slot) copied |= 32;
                if (slot == pbr.feature_specular_color_slot) copied |= 64;
                if (slot == pbr.feature_transmission_slot) copied |= 256;
                if (slot == pbr.feature_anisotropy_slot) copied |= 512;
                tile_i += 1;
            }

            const buffer = try device.createBuffer(.{
                .label = "feature rects",
                .size = @sizeOf(@TypeOf(rects)),
                .usage = .{ .storage = true, .copy_dst = true },
            });
            errdefer device.destroyBuffer(buffer);
            try device.writeBuffer(buffer, 0, std.mem.asBytes(&rects));
            const owned = try groups.toOwnedSlice(self.allocator);
            try self.feature_arrays.put(self.allocator, key, .{ .texture = texture, .view = view, .buffer = buffer, .groups = owned, .copied = copied });
        }
    }

    fn featureLookup(self: *const PbrRenderer, material: pbr.StandardMaterial) ?FeatureArray {
        var ids: [pbr.feature_slot_count]u64 = undefined;
        featureSlots(self, material, &ids);
        return self.feature_arrays.get(featureKey(&ids));
    }

    fn featureView(self: *const PbrRenderer, g: *Gpu, material: pbr.StandardMaterial) gpu.TextureViewHandle {
        if (self.featureLookup(material)) |entry| return entry.view;
        return g.white.view;
    }

    fn featureBuffer(self: *const PbrRenderer, g: *Gpu, material: pbr.StandardMaterial) gpu.BufferHandle {
        if (self.featureLookup(material)) |entry| return entry.buffer;
        return g.feature_rects;
    }

    fn featureCopied(self: *const PbrRenderer, material: pbr.StandardMaterial) u16 {
        if (self.featureLookup(material)) |entry| return entry.copied;
        return 0;
    }

    fn releaseGpu(self: *PbrRenderer, device: gpu.GpuDevice) void {
        if (self.gpu == null) return;
        self.destroyFeatureArrays(device);
        if (self.groups) |*g| g.deinit();
        self.groups = null;
        for ([_]*DrawBuffer{ &self.draw_vs, &self.draw_fs, &self.shadow_vs, &self.mask_params }) |db| {
            if (db.group) |g| device.destroyBindGroup(g);
            if (db.buffer) |b| device.destroyBuffer(b);
            db.* = .{};
        }
        if (self.joint_palette_buffer) |jbuf| {
            device.destroyBuffer(jbuf);
            self.joint_palette_buffer = null;
            self.joint_palette_capacity = 0;
        }
        if (self.morph_weight_buffer) |mbuf| {
            device.destroyBuffer(mbuf);
            self.morph_weight_buffer = null;
            self.morph_weight_capacity = 0;
        }
        if (self.instance_buffer) |ibuf| {
            device.destroyBuffer(ibuf);
            self.instance_buffer = null;
            self.instance_buffer_capacity = 0;
        }
        if (self.custom_ubo) |cbuf| {
            device.destroyBuffer(cbuf);
            self.custom_ubo = null;
            self.custom_ubo_cap = 0;
        }
        var sb_it = self.gpu_shader_buffers.valueIterator();
        while (sb_it.next()) |sb| device.destroyBuffer(sb.buffer);
        self.gpu_shader_buffers.clearRetainingCapacity();
        self.compute_pipelines.clearRetainingCapacity();
        self.compute_group_layouts.clearRetainingCapacity();
        self.compute_pipeline_layouts.clearRetainingCapacity();
        self.custom_pipelines.clearRetainingCapacity();
        self.custom_last_valid.clearRetainingCapacity();
        self.custom_error_pipelines.clearRetainingCapacity();
        self.clearPendingDescriptors();
        const ReleaseDestroyer = struct {
            threadlocal var gpu_ptr: ?*Gpu = null;
            fn destroy(raw_handle: u64) void {
                if (gpu_ptr) |gp| {
                    const handle: gpu.RenderPipelineHandle = @bitCast(raw_handle);
                    gp.destroyCustomPipeline(handle);
                }
            }
        };
        ReleaseDestroyer.gpu_ptr = self.gpu;
        defer ReleaseDestroyer.gpu_ptr = null;
        self.pipeline_cache.deinit(ReleaseDestroyer.destroy);
        self.pipeline_cache = pipeline_cache.PipelineCache.init(self.allocator, null);
        if (self.gpu) |gp| {
            for (self.custom_retirement_queue.pending.items) |item| {
                gp.destroyCustomPipeline(item.item);
            }
        }
        self.custom_retirement_queue.pending.clearRetainingCapacity();
        for (&self.fence_slots) |*slot| {
            if (slot.ticket) |ticket| device.cancelReadback(ticket);
            if (slot.staging) |buf| device.destroyBuffer(buf);
            slot.* = .{};
        }
        if (self.fence_src) |buf| {
            device.destroyBuffer(buf);
            self.fence_src = null;
        }
        self.pending_fence_slot = null;
        if (self.timing) |*t| t.deinit();
        self.timing = null;
        self.timing_probed = false;
        self.destroyTargets(device);
        self.destroyScreen(device);
        self.gi.deinit(device);
        if (self.hdri_texture) |t| self.destroyTarget(device, t);
        self.hdri_texture = null;
        if (self.ring) |*r| r.deinit();
        self.ring = null;
        self.gpu.?.deinit();
        self.gpu = null;
        self.device = null;
        self.ibl_initialized = false;
    }

    fn destroyTarget(_: *PbrRenderer, device: gpu.GpuDevice, t: Target) void {
        device.destroyTextureView(t.view);
        device.destroyTexture(t.texture);
    }

    fn destroyTargets(self: *PbrRenderer, device: gpu.GpuDevice) void {
        if (self.depth) |t| self.destroyTarget(device, t);
        self.depth = null;
        if (self.hdr) |t| self.destroyTarget(device, t);
        if (self.motion_vectors) |t| self.destroyTarget(device, t);
        if (self.ssao) |t| self.destroyTarget(device, t);
        if (self.ssao_blur) |t| self.destroyTarget(device, t);
        if (self.scene_color_copy) |t| self.destroyTarget(device, t);
        if (self.scene_depth_copy) |t| self.destroyTarget(device, t);
        if (self.scene_capture_depth) |t| self.destroyTarget(device, t);
        self.scene_color_copy = null;
        self.scene_depth_copy = null;
        self.scene_capture_depth = null;
        for (self.bloom) |b| if (b) |t| self.destroyTarget(device, t);
        self.hdr = null;
        self.motion_vectors = null;
        for (self.taa_color) |target| if (target) |t| self.destroyTarget(device, t);
        for (self.taa_depth) |target| if (target) |t| self.destroyTarget(device, t);
        self.taa_color = @splat(null);
        self.taa_depth = @splat(null);
        self.taa_history_valid = false;
        self.taa_pending_write = null;
        self.model_history_pending.clearRetainingCapacity();
        self.ssao = null;
        self.ssao_blur = null;
        self.bloom = @splat(null);
        for (self.postfx_scratch) |target| if (target) |t| self.destroyTarget(device, t);
        self.postfx_scratch = @splat(null);
        if (self.vol_target) |t| self.destroyTarget(device, t);
        self.vol_target = null;
        for (self.vol_history) |h| if (h) |t| self.destroyTarget(device, t);
        self.vol_history = @splat(null);
        self.vol_history_valid = false;
        if (self.froxel_texture) |t| self.destroyTarget(device, t);
        self.froxel_texture = null;
    }

    fn newTarget(device: gpu.GpuDevice, width: u32, height: u32, format: gpu.TextureFormat, label: []const u8) !Target {
        const t = try device.createTexture(.{ .label = label, .width = width, .height = height, .format = format, .usage = .{ .render_attachment = true, .texture_binding = true, .copy_src = true } });
        errdefer device.destroyTexture(t);
        const v = try device.createTextureView(.{ .texture = t });
        return .{ .texture = t, .view = v, .width = width, .height = height };
    }

    fn ensureDepth(self: *PbrRenderer, device: gpu.GpuDevice, width: u32, height: u32) !gpu.TextureViewHandle {
        if (self.depth) |target| {
            if (target.width == width and target.height == height) return target.view;
            if (self.groups) |*groups| groups.clear();
            self.destroyTarget(device, target);
            self.depth = null;
        }
        const texture = try device.createTexture(.{
            .label = "pbr view depth",
            .width = width,
            .height = height,
            .format = gpu_objects.depth_format,
            .usage = .{ .render_attachment = true, .texture_binding = true, .copy_src = true },
        });
        errdefer device.destroyTexture(texture);
        const view = try device.createTextureView(.{ .texture = texture });
        self.depth = .{ .texture = texture, .view = view, .width = width, .height = height };
        return view;
    }

    fn ensurePrepassCopies(self: *PbrRenderer, device: gpu.GpuDevice, width: u32, height: u32) !struct { color: Target, depth: Target } {
        const expand = pbr.transmission_capture_expand;
        const capture_w = width * expand;
        const capture_h = height * expand;
        if (self.scene_color_copy) |c| {
            if (c.width != capture_w or c.height != capture_h) {
                if (self.groups) |*groups| groups.clear();
                self.destroyTarget(device, c);
                self.scene_color_copy = null;
            }
        }
        if (self.scene_capture_depth) |d| {
            if (d.width != capture_w or d.height != capture_h) {
                if (self.groups) |*groups| groups.clear();
                self.destroyTarget(device, d);
                self.scene_capture_depth = null;
            }
        }
        if (self.scene_depth_copy) |d| {
            if (d.width != width or d.height != height) {
                if (self.groups) |*groups| groups.clear();
                self.destroyTarget(device, d);
                self.scene_depth_copy = null;
            }
        }
        if (self.scene_color_copy == null) {
            // Expanded so transmission can sample opaque geometry that sits outside the presented view.
            self.scene_color_copy = try newTarget(device, capture_w, capture_h, gpu_objects.hdr_format, "pbr transmission capture");
        }
        if (self.scene_capture_depth == null) {
            const dt = try device.createTexture(.{
                .label = "pbr transmission capture depth",
                .width = capture_w,
                .height = capture_h,
                .format = gpu_objects.depth_format,
                .usage = .{ .render_attachment = true, .texture_binding = true },
            });
            errdefer device.destroyTexture(dt);
            const dv = try device.createTextureView(.{ .texture = dt });
            self.scene_capture_depth = .{ .texture = dt, .view = dv, .width = capture_w, .height = capture_h };
        }
        if (self.scene_depth_copy == null) {
            const dt = try device.createTexture(.{
                .label = "pbr scene depth copy",
                .width = width,
                .height = height,
                .format = gpu_objects.depth_format,
                .usage = .{ .texture_binding = true, .copy_dst = true },
            });
            errdefer device.destroyTexture(dt);
            const dv = try device.createTextureView(.{ .texture = dt });
            self.scene_depth_copy = .{ .texture = dt, .view = dv, .width = width, .height = height };
        }
        return .{ .color = self.scene_color_copy.?, .depth = self.scene_depth_copy.? };
    }

    /// Recreates the HDR, SSAO and bloom targets when the frame size changes.
    fn ensureTargets(self: *PbrRenderer, device: gpu.GpuDevice, w: u32, h: u32) !void {
        if (self.hdr) |t| if (t.width == w and t.height == h) return;
        // Release references to resized resources before destroying them.
        if (self.groups) |*groups| groups.clear();
        const hdr = try newTarget(device, w, h, hdr_format, "pbr hdr");
        errdefer self.destroyTarget(device, hdr);
        const ssao = try newTarget(device, @max(w / 2, 1), @max(h / 2, 1), ao_format, "pbr ssao");
        errdefer self.destroyTarget(device, ssao);
        const blur = try newTarget(device, w, h, ao_format, "pbr ssao blur");
        errdefer self.destroyTarget(device, blur);
        var bloom: [layout.BLOOM_MIPS]?Target = @splat(null);
        errdefer {
            for (bloom) |b| if (b) |t| self.destroyTarget(device, t);
        }
        var mw = @max(w / 2, 1);
        var mh = @max(h / 2, 1);
        for (0..layout.BLOOM_MIPS) |i| {
            bloom[i] = try newTarget(device, mw, mh, hdr_format, "pbr bloom");
            mw = @max(mw / 2, 1);
            mh = @max(mh / 2, 1);
        }
        self.destroyTargets(device);
        self.hdr = hdr;
        self.motion_history_valid = false;
        self.model_history.clearRetainingCapacity();
        self.ssao = ssao;
        self.ssao_blur = blur;
        self.bloom = bloom;
    }

    fn ensureMotionVectorTarget(self: *PbrRenderer, device: gpu.GpuDevice, w: u32, h: u32, needed: bool) !void {
        if (!needed) {
            if (self.motion_vectors) |target| {
                if (self.groups) |*groups| groups.clear();
                self.destroyTarget(device, target);
                self.motion_vectors = null;
            }
            self.motion_history_valid = false;
            self.model_history.clearRetainingCapacity();
            self.model_history_pending.clearRetainingCapacity();
            return;
        }
        if (self.motion_vectors) |target| if (target.width == w and target.height == h) return;
        if (self.motion_vectors) |target| self.destroyTarget(device, target);
        self.motion_vectors = try newTarget(device, w, h, .rgba16_float, "pbr motion vectors");
        self.motion_history_valid = false;
        self.model_history.clearRetainingCapacity();
        self.model_history_pending.clearRetainingCapacity();
    }

    fn ensureTaaTargets(self: *PbrRenderer, device: gpu.GpuDevice, w: u32, h: u32) !void {
        if (self.taa_color[0]) |first| {
            if (first.width == w and first.height == h) return;
        }
        var colors: [2]?Target = @splat(null);
        var depths: [2]?Target = @splat(null);
        errdefer {
            for (colors) |target| if (target) |t| self.destroyTarget(device, t);
            for (depths) |target| if (target) |t| self.destroyTarget(device, t);
        }
        for (0..2) |i| {
            colors[i] = try newTarget(device, w, h, hdr_format, "taa color history");
            depths[i] = try newTarget(device, w, h, .r32_float, "taa depth history");
        }
        for (self.taa_color) |target| if (target) |t| self.destroyTarget(device, t);
        for (self.taa_depth) |target| if (target) |t| self.destroyTarget(device, t);
        self.taa_color = colors;
        self.taa_depth = depths;
        self.taa_history_read = 0;
        self.taa_history_valid = false;
    }

    fn releaseTaaTargets(self: *PbrRenderer, device: gpu.GpuDevice) void {
        if (self.groups) |*groups| groups.clear();
        for (self.taa_color) |target| if (target) |t| self.destroyTarget(device, t);
        for (self.taa_depth) |target| if (target) |t| self.destroyTarget(device, t);
        self.taa_color = @splat(null);
        self.taa_depth = @splat(null);
        self.taa_history_valid = false;
        self.taa_pending_write = null;
        self.taa_idle_frames = 0;
    }

    fn ensurePostTargets(self: *PbrRenderer, device: gpu.GpuDevice, w: u32, h: u32) !void {
        if (self.postfx_scratch[0]) |first| if (first.width == w and first.height == h) return;
        var targets: [2]?Target = @splat(null);
        errdefer for (targets) |target| if (target) |t| self.destroyTarget(device, t);
        for (0..2) |i| targets[i] = try newTarget(device, w, h, hdr_format, "postfx scratch");
        for (self.postfx_scratch) |target| if (target) |t| self.destroyTarget(device, t);
        self.postfx_scratch = targets;
    }

    fn releasePostTargets(self: *PbrRenderer, device: gpu.GpuDevice) void {
        if (self.groups) |*groups| groups.clear();
        for (self.postfx_scratch) |target| if (target) |t| self.destroyTarget(device, t);
        self.postfx_scratch = @splat(null);
        self.postfx_idle_frames = 0;
    }

    // --------------------------------------------------------------------------------------------
    // Environment lighting (IBL)
    // --------------------------------------------------------------------------------------------

    fn cancelIblJob(self: *PbrRenderer) void {
        const job = &(self.ibl_job orelse return);
        job.request.deinit(self.allocator);
        if (job.hdri_cpu) |p| self.allocator.free(p);
        if (job.sky) |s| self.allocator.free(s);
        if (job.sky_no_sun) |s| self.allocator.free(s);
        for (job.mips) |m| if (m) |mm| self.allocator.free(mm);
        self.ibl_job = null;
    }

    fn makeIblRequest(self: *PbrRenderer, sun_dir: [3]f32, sun_col: [3]f32, sun_int: f32, hdri_ptr: usize, hdri_hash: u64, analytic_sun: bool) !IblRequest {
        var request = IblRequest{
            .sky = self.frame_data.sky,
            .sun_dir = sun_dir,
            .sun_col = sun_col,
            .sun_int = sun_int,
            .analytic_sun = analytic_sun,
            .hdri_ptr = hdri_ptr,
            .hdri_hash = hdri_hash,
        };
        if (request.sky.hdri_pixels) |pixels| {
            const snapshot = try self.acquireHdriSnapshot(pixels, hdri_hash);
            request.hdri_snapshot = snapshot;
            request.sky.hdri_pixels = snapshot.pixels;
        } else {
            self.releaseHdriSnapshot();
        }
        return request;
    }

    /// Returns a new reference to a snapshot of `pixels`, copying them only when the source changed.
    /// Like the HDRI texture residency check, a change is detected by pointer, length and sampled hash.
    fn acquireHdriSnapshot(self: *PbrRenderer, pixels: []const [4]f32, hash: u64) !*HdriSnapshot {
        if (self.hdri_snapshot) |snapshot| {
            if (snapshot.source_ptr == @intFromPtr(pixels.ptr) and snapshot.source_len == pixels.len and snapshot.source_hash == hash) {
                return snapshot.retain();
            }
        }
        const copy = try self.allocator.dupe([4]f32, pixels);
        errdefer self.allocator.free(copy);
        const snapshot = try self.allocator.create(HdriSnapshot);
        snapshot.* = .{
            .pixels = copy,
            .source_ptr = @intFromPtr(pixels.ptr),
            .source_len = pixels.len,
            .source_hash = hash,
            .refs = 1, // The renderer's own reference.
        };
        self.releaseHdriSnapshot();
        self.hdri_snapshot = snapshot;
        return snapshot.retain();
    }

    fn releaseHdriSnapshot(self: *PbrRenderer) void {
        if (self.hdri_snapshot) |snapshot| snapshot.release(self.allocator);
        self.hdri_snapshot = null;
    }

    fn startIblJob(self: *PbrRenderer, request: IblRequest) !void {
        const owned_request = request;
        const sky = owned_request.sky;
        var job = IblJob{
            .request = owned_request,
            .stage = .sky,
        };
        const has_hdri = sky.kind == .hdri and sky.hdri_pixels != null and sky.hdri_width > 0 and sky.hdri_height > 0;
        if (has_hdri) {
            const resident = self.hdri_texture != null and self.hdri_tex_ptr == owned_request.hdri_ptr and self.hdri_tex_hash == owned_request.hdri_hash and
                self.hdri_tex_w == sky.hdri_width and self.hdri_tex_h == sky.hdri_height;
            if (!resident) {
                const px_count: usize = @as(usize, sky.hdri_width) * @as(usize, sky.hdri_height);
                job.hdri_cpu = try self.allocator.alloc(f16, px_count * 4);
                job.stage = .hdri_convert;
            }
        }
        self.ibl_job = job;
    }

    fn advanceIblJob(self: *PbrRenderer, device: gpu.GpuDevice, g: *Gpu, budget: pbr.IblRebuildBudget) !void {
        while (self.ibl_job != null) {
            self.stepIblJob(device, g, budget) catch |err| {
                self.cancelIblJob();
                self.ibl_initialized = false; // Retry instead of accepting an incomplete environment.
                return err;
            };
            if (budget == .sliced and self.ibl_job != null) return;
        }
        if (self.pending_ibl_request) |request| {
            self.pending_ibl_request = null;
            self.startIblJob(request) catch |err| {
                var failed_request = request;
                failed_request.deinit(self.allocator);
                self.ibl_initialized = false;
                return err;
            };
            if (budget == .unlimited) return self.advanceIblJob(device, g, budget);
        }
    }

    fn uploadHalfLevel(g: *Gpu, image: Gpu.Image, level: u32, w: u32, h: u32, pixels: []const [4]f32) !void {
        const allocator = g.allocator;
        const halves = try allocator.alloc(f16, pixels.len * 4);
        defer allocator.free(halves);
        for (pixels, 0..) |px, k| {
            halves[k * 4 + 0] = util.clampToF16(px[0]);
            halves[k * 4 + 1] = util.clampToF16(px[1]);
            halves[k * 4 + 2] = util.clampToF16(px[2]);
            halves[k * 4 + 3] = util.clampToF16(px[3]);
        }
        try g.upload(image, level, w, h, std.mem.sliceAsBytes(halves), 8);
    }

    fn stepIblJob(self: *PbrRenderer, device: gpu.GpuDevice, g: *Gpu, budget: pbr.IblRebuildBudget) !void {
        const job = &self.ibl_job.?;
        const sky_cfg = job.request.sky;
        switch (job.stage) {
            .hdri_convert => {
                const hp = sky_cfg.hdri_pixels.?;
                const total: usize = @as(usize, sky_cfg.hdri_width) * @as(usize, sky_cfg.hdri_height);
                const end = if (budget == .sliced) @min(job.next_pixel + layout.HDRI_PIXELS_PER_SLICE, total) else total;
                const dst = job.hdri_cpu.?;
                for (job.next_pixel..end) |k| {
                    dst[k * 4 + 0] = util.clampToF16(hp[k][0]);
                    dst[k * 4 + 1] = util.clampToF16(hp[k][1]);
                    dst[k * 4 + 2] = util.clampToF16(hp[k][2]);
                    dst[k * 4 + 3] = util.clampToF16(hp[k][3]);
                }
                job.next_pixel = end;
                if (end < total) return;
                job.stage = .sky;
            },
            .sky => {
                const has_hdri = sky_cfg.kind == .hdri and sky_cfg.hdri_pixels != null and sky_cfg.hdri_width > 0 and sky_cfg.hdri_height > 0;
                if (!has_hdri and sky_cfg.kind == .physical and budget == .sliced) {
                    if (job.sky == null) {
                        job.sky = try self.allocator.alloc([4]f32, @as(usize, layout.ENV_W) * layout.ENV_H);
                        @memset(job.sky.?, .{ 0, 0, 0, 0 });
                        if (job.request.analytic_sun and sky_cfg.sun_disk != .none) {
                            job.sky_no_sun = try self.allocator.alloc([4]f32, @as(usize, layout.ENV_W) * layout.ENV_H);
                            @memset(job.sky_no_sun.?, .{ 0, 0, 0, 0 });
                        }
                    }
                    const row_end = @min(job.sky_next_row + 8, layout.ENV_H);
                    ibl.fillPhysicalAtmosphereEquirectSky(job.sky.?, sky_cfg, job.request.sun_dir, job.request.sun_col, job.request.sun_int, layout.ENV_W, layout.ENV_H, job.sky_next_row, row_end, true);
                    if (job.sky_no_sun) |no_sun| {
                        ibl.fillPhysicalAtmosphereEquirectSky(no_sun, sky_cfg, job.request.sun_dir, job.request.sun_col, job.request.sun_int, layout.ENV_W, layout.ENV_H, job.sky_next_row, row_end, false);
                    }
                    job.sky_next_row = row_end;
                    if (row_end < layout.ENV_H) return;
                    job.mips[0] = try self.allocator.dupe([4]f32, job.sky.?);
                    job.next_level = 1;
                    job.stage = .mips;
                } else {
                    const sky_f32: [][4]f32 = if (has_hdri) blk: {
                        const ds = try ibl.downsampleEquirectRgba32f(self.allocator, sky_cfg.hdri_pixels.?, sky_cfg.hdri_width, sky_cfg.hdri_height, layout.ENV_W, layout.ENV_H);
                        errdefer self.allocator.free(ds);
                        // Same rotation as the sky shader, so reflections and the visible sky agree.
                        try ibl.rotateEquirectColumns(self.allocator, ds, layout.ENV_W, layout.ENV_H, sky_cfg.hdri_rotation_rad / (2.0 * std.math.pi));
                        const ev_scale = std.math.pow(f32, 2.0, sky_cfg.hdri_exposure_ev);
                        if (@abs(ev_scale - 1.0) > 1e-4) {
                            for (ds) |*px_val| {
                                px_val[0] *= ev_scale;
                                px_val[1] *= ev_scale;
                                px_val[2] *= ev_scale;
                            }
                        }
                        break :blk ds;
                    } else if (sky_cfg.kind == .physical) blk: {
                        break :blk try ibl.generatePhysicalAtmosphereEquirectSky(self.allocator, sky_cfg, job.request.sun_dir, job.request.sun_col, job.request.sun_int, layout.ENV_W, layout.ENV_H, true);
                    } else try ibl.generateProceduralEquirectSky(self.allocator, sky_cfg, job.request.sun_dir, job.request.sun_col, job.request.sun_int, layout.ENV_W, layout.ENV_H);
                    job.sky = sky_f32;
                    if (job.request.analytic_sun and has_hdri and sky_cfg.hdri_sun_radius_rad > 0) {
                        job.sky_no_sun = try ibl.suppressSunDiskCopy(self.allocator, sky_f32, layout.ENV_W, layout.ENV_H, job.request.sun_dir, sky_cfg.hdri_sun_radius_rad);
                    } else if (job.request.analytic_sun and !has_hdri and sky_cfg.sun_disk != .none) {
                        job.sky_no_sun = if (sky_cfg.kind == .physical)
                            try ibl.generatePhysicalAtmosphereEquirectSky(self.allocator, sky_cfg, job.request.sun_dir, job.request.sun_col, job.request.sun_int, layout.ENV_W, layout.ENV_H, false)
                        else
                            try ibl.generateProceduralEquirectSky(self.allocator, sky_cfg, job.request.sun_dir, job.request.sun_col, 0.0, layout.ENV_W, layout.ENV_H);
                    }
                    job.mips[0] = try self.allocator.dupe([4]f32, if (has_hdri) job.sky_no_sun orelse sky_f32 else sky_f32);
                    job.next_level = 1;
                    job.stage = .mips;
                }
            },
            .mips => {
                // Same source as level 0 (see `.sky`): an HDRI kind without loaded pixels falls back to the procedural sky.
                const has_hdri = sky_cfg.kind == .hdri and sky_cfg.hdri_pixels != null and sky_cfg.hdri_width > 0 and sky_cfg.hdri_height > 0;
                const sky_f32 = if (has_hdri) job.sky_no_sun orelse job.sky.? else job.sky.?;
                // One level per step; for `.unlimited` the caller loops until the job finishes.
                job.mips[job.next_level] = try ibl.buildPrefilteredEnvMipLevel(self.allocator, sky_f32, layout.ENV_W, layout.ENV_H, layout.ENV_MIPS, job.next_level);
                job.next_level += 1;
                if (job.next_level >= layout.ENV_MIPS) job.stage = .finish;
            },
            .finish => {
                var mw: u32 = layout.ENV_W;
                var mh: u32 = layout.ENV_H;
                for (0..layout.ENV_MIPS) |lvl| {
                    try uploadHalfLevel(g, g.env_prefilter, @intCast(lvl), mw, mh, job.mips[lvl].?);
                    mw = @max(mw / 2, 1);
                    mh = @max(mh / 2, 1);
                }
                // Swap: diffuse SH, prefiltered mips and (if converted) the sky texture change in the same frame.
                self.sky_sh = ibl.projectSkyDiffuse(job.sky_no_sun orelse job.sky.?, layout.ENV_W, layout.ENV_H);
                if (job.hdri_cpu) |pixels| {
                    const image = try device.createTexture(.{ .label = "hdri sky", .width = sky_cfg.hdri_width, .height = sky_cfg.hdri_height, .format = .rgba16_float, .usage = .{ .texture_binding = true, .copy_dst = true } });
                    errdefer device.destroyTexture(image);
                    const view = try device.createTextureView(.{ .texture = image });
                    try device.writeTexture(.{ .texture = image }, std.mem.sliceAsBytes(pixels), .{ .bytes_per_row = sky_cfg.hdri_width * 8, .rows_per_image = sky_cfg.hdri_height }, .{ .width = sky_cfg.hdri_width, .height = sky_cfg.hdri_height });
                    if (self.hdri_texture) |old| self.destroyTarget(device, old);
                    self.hdri_texture = .{ .texture = image, .view = view, .width = sky_cfg.hdri_width, .height = sky_cfg.hdri_height };
                    self.hdri_tex_ptr = job.request.hdri_ptr;
                    self.hdri_tex_hash = job.request.hdri_hash;
                    self.hdri_tex_w = sky_cfg.hdri_width;
                    self.hdri_tex_h = sky_cfg.hdri_height;
                }
                self.cancelIblJob();
            },
        }
    }

    // --------------------------------------------------------------------------------------------
    // Per-draw uniform storage
    // --------------------------------------------------------------------------------------------

    /// Grows a dynamic-offset uniform buffer (and its bind group) to hold `bytes`.
    fn ensureDrawBuffer(self: *PbrRenderer, g: *Gpu, db: *DrawBuffer, lay: gpu.BindGroupLayoutHandle, bind_size: u64, bytes: usize, label: []const u8) !void {
        const needed: u64 = @max(bytes, 256);
        if (db.buffer != null and db.capacity >= needed) return;
        var capacity: u64 = @max(db.capacity, 16 * 1024);
        const device = self.device.?;
        const limit = device.capabilities().limits.max_buffer_size;
        if (needed > limit) return error.DrawBufferTooLarge;
        while (capacity < needed) capacity = @min(capacity *| 2, limit);
        capacity = @min(capacity, limit);
        const buffer = try device.createBuffer(.{ .label = label, .size = capacity, .usage = .{ .uniform = true, .copy_dst = true } });
        errdefer device.destroyBuffer(buffer);
        const group = try device.createBindGroup(.{ .layout = lay, .entries = &.{.{ .binding = 0, .resource = .{ .buffer = .{ .buffer = buffer, .size = bind_size } } }} });
        _ = g;
        if (db.group) |old| device.destroyBindGroup(old);
        if (db.buffer) |old| device.destroyBuffer(old);
        db.buffer = buffer;
        db.group = group;
        db.capacity = capacity;
    }

    fn ensureInstanceBuffer(self: *PbrRenderer, bytes: usize) !void {
        const needed: u64 = @max(@as(u64, @intCast(bytes)), 16);
        if (self.instance_buffer != null and self.instance_buffer_capacity >= needed) return;
        const device = self.device.?;
        const limits = device.capabilities().limits;
        const limit = @min(limits.max_buffer_size, limits.max_storage_buffer_binding_size);
        if (needed > limit) return error.InstanceBufferTooLarge;
        var capacity: u64 = @min(@max(self.instance_buffer_capacity, 16 * 1024), limit);
        while (capacity < needed) capacity = @min(capacity *| 2, limit);
        const buffer = try device.createBuffer(.{
            .label = "pbr instance transforms",
            .size = capacity,
            .usage = .{ .storage = true, .copy_dst = true },
        });
        if (self.instance_buffer) |old| device.destroyBuffer(old);
        self.instance_buffer = buffer;
        self.instance_buffer_capacity = capacity;
    }

    /// Uploads this frame's morph weights, followed by the previous-frame weights of draws that have a matching
    /// history entry, and records those previous ranges in `previous_morph_ranges`.
    fn uploadMorphWeights(self: *PbrRenderer, device: gpu.GpuDevice) !void {
        self.morph_weight_scratch.clearRetainingCapacity();
        try self.morph_weight_scratch.appendSlice(self.allocator, self.morph_weight_data.items);
        try self.previous_morph_ranges.resize(self.allocator, self.queued_draws.items.len);
        @memset(self.previous_morph_ranges.items, .{ 0, 0 });
        if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key) {
            for (self.queued_draws.items, 0..) |draw, index| {
                if (!draw.motion_history_valid or draw.morph_weights[1] == 0) continue;
                const range = self.morph_history.get(draw.entity_key) orelse continue;
                if (range[1] != draw.morph_weights[1]) continue;
                const start: usize = range[0];
                const end = start + range[1];
                if (end > self.morph_history_data.items.len) continue;
                self.previous_morph_ranges.items[index] = .{ @intCast(self.morph_weight_scratch.items.len), range[1] };
                try self.morph_weight_scratch.appendSlice(self.allocator, self.morph_history_data.items[start..end]);
            }
        }
        const need = self.morph_weight_scratch.items.len;
        if (need == 0) return;
        if (self.morph_weight_buffer == null or self.morph_weight_capacity < need) {
            const new_cap = @max(need * 2, 256);
            const new_buf = try device.createBuffer(.{
                .label = "pbr morph weights",
                .size = new_cap * @sizeOf(f32),
                .usage = .{ .storage = true, .copy_dst = true },
            });
            if (self.morph_weight_buffer) |old_buf| device.destroyBuffer(old_buf);
            self.morph_weight_buffer = new_buf;
            self.morph_weight_capacity = new_cap;
        }
        try device.writeBuffer(self.morph_weight_buffer.?, 0, std.mem.sliceAsBytes(self.morph_weight_scratch.items));
    }

    /// Group 1 of the morph pipelines: the pass's vertex uniform ring, the joint palette (or a dummy buffer for a
    /// mesh without a skin), the mesh's displacement buffer and the frame's weight buffer.
    fn morphVertexGroup(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        comptime pass: enum { forward, depth },
        morph_buffer: gpu.BufferHandle,
        morph_buffer_size: u64,
    ) !gpu.BindGroupHandle {
        const m = try g.ensureMorph();
        const ubo_buffer = switch (pass) {
            .forward => self.draw_vs.buffer.?,
            .depth => self.shadow_vs.buffer.?,
        };
        const ubo_size: u64 = switch (pass) {
            .forward => @sizeOf(layout.PbrVertUniforms),
            .depth => 80,
        };
        const jbuf = self.joint_palette_buffer orelse g.dummy_sbo;
        const jsize: u64 = if (self.joint_palette_buffer != null) self.joint_palette_capacity * @sizeOf([16]f32) else 256;
        const wbuf = self.morph_weight_buffer.?;
        return groups.get(frame_res.key(&.{
            if (pass == .forward) 0x6d0d else 0x6d6d,
            frame_res.bits(ubo_buffer),
            frame_res.bits(jbuf),
            frame_res.bits(morph_buffer),
            frame_res.bits(wbuf),
        }), .{
            .layout = if (pass == .forward) m.l_vs_pbr else m.l_vs_shadow,
            .entries = &.{
                .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = ubo_buffer, .offset = 0, .size = ubo_size } } },
                .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = jbuf, .offset = 0, .size = jsize } } },
                .{ .binding = 2, .resource = .{ .buffer = .{ .buffer = morph_buffer, .offset = 0, .size = morph_buffer_size } } },
                .{ .binding = 3, .resource = .{ .buffer = .{ .buffer = wbuf, .offset = 0, .size = self.morph_weight_capacity * @sizeOf(f32) } } },
            },
        });
    }

    /// True when a draw of `mesh` with `morph_weights` can use the morph pipelines this frame.
    fn canMorph(self: *const PbrRenderer, mesh: anytype, morph_weights: [2]u32) bool {
        return morph_weights[1] > 0 and mesh.morph_buffer != null and mesh.skin_buffer != null and
            self.morph_weight_buffer != null;
    }

    fn isBatchCandidate(qm: layout.QueuedPbrDraw, mesh_has_skin_buffer: bool, transport: bool) bool {
        const compatible_vertex = if (qm.custom_vs_wgsl) |src|
            @import("shader_source.zig").isHookOnlyVertexShader(src)
        else
            true;
        return !transport and !mesh_has_skin_buffer and
            qm.material.alpha_mode != .blend and qm.pipeline_state.phase != .transparent and
            qm.pipeline_state.blend == .none and compatible_vertex and
            qm.joint_matrices == null and qm.morph_weights[1] == 0 and
            (qm.material_type_id != 0 or std.meta.eql(qm.pipeline_state, .{}));
    }

    fn batchOrderKey(qm: layout.QueuedPbrDraw) u64 {
        var hasher = std.hash.Wyhash.init(0xBA7C4D01);
        hasher.update(std.mem.asBytes(&qm.mesh_asset));
        hasher.update(std.mem.asBytes(&qm.layers));
        hasher.update(std.mem.asBytes(&qm.tint));
        hasher.update(std.mem.asBytes(&qm.motion_history_valid));
        hasher.update(std.mem.asBytes(&qm.material_type_id));
        hasher.update(std.mem.asBytes(&qm.spec_key_hash));
        inline for (@typeInfo(pbr.StandardMaterial).@"struct".field_names) |field_name| {
            const value = @field(qm.material, field_name);
            hasher.update(std.mem.asBytes(&value));
        }
        return hasher.final();
    }

    fn canBatchDraws(a: layout.QueuedPbrDraw, b: layout.QueuedPbrDraw) bool {
        return a.mesh_asset == b.mesh_asset and a.layers == b.layers and
            a.motion_history_valid == b.motion_history_valid and
            a.material_type_id == b.material_type_id and a.spec_key_hash == b.spec_key_hash and
            a.material_handle == b.material_handle and
            optionalBytesEqual(a.custom_vs_wgsl, b.custom_vs_wgsl) and
            optionalBytesEqual(a.custom_fs_wgsl, b.custom_fs_wgsl) and
            optionalBytesEqual(a.custom_uniforms, b.custom_uniforms) and
            std.mem.eql(u8, a.vertex_entry, b.vertex_entry) and
            std.mem.eql(u8, a.fragment_entry, b.fragment_entry) and
            std.meta.eql(a.tint, b.tint) and std.meta.eql(a.material, b.material) and
            std.meta.eql(a.pipeline_state, b.pipeline_state);
    }

    fn optionalBytesEqual(a: ?[]const u8, b: ?[]const u8) bool {
        if (a) |left| return if (b) |right| std.mem.eql(u8, left, right) else false;
        return b == null;
    }

    fn pushSlot(list: *std.ArrayList(u8), allocator: std.mem.Allocator, stride: u32, bytes: []const u8) !u32 {
        const offset: u32 = @intCast(list.items.len);
        try list.resize(allocator, offset + stride);
        @memset(list.items[offset..][0..stride], 0);
        @memcpy(list.items[offset..][0..bytes.len], bytes);
        return offset;
    }

    /// Casters (queued draws plus shadow-only casters) that share a layer with `layers`. With `mask_only`, only
    /// alpha-masked draws count, because only those write per-draw mask parameters.
    fn countCasters(self: *const PbrRenderer, layers: u32, mask_only: bool) usize {
        var n: usize = 0;
        for (self.queued_draws.items) |qm| {
            if (!pbr.layersOverlap(layers, qm.layers)) continue;
            if (mask_only and qm.material.alpha_mode != .mask) continue;
            n += 1;
        }
        for (self.shadow_casters.items, 0..) |sc, index| {
            if (!pbr.layersOverlap(layers, sc.layers)) continue;
            if (mask_only and (index >= self.shadow_caster_custom_data.items.len or self.shadow_caster_custom_data.items[index].alpha_mode != .mask)) continue;
            n += 1;
        }
        return n;
    }

    const DrawBudget = struct { shadow: usize = 0, mask: usize = 0 };

    /// Upper bound of the depth-only draws this frame will record, from what will really be rendered: the active
    /// cascades, the shadowed local-light tiles and the optional depth prepass, each limited to the casters that
    /// share a layer with the light. Frustum culling only lowers the real count, so this stays a safe reservation
    /// without sizing for every caster in every possible pass.
    fn shadowDrawBudget(self: *const PbrRenderer, cascades: usize, sun_layers: u32, splan: *const shadow_plan.Plan, pt_count: usize, sp_count: usize, prepass: bool) DrawBudget {
        var budget: DrawBudget = .{};
        // Layer masks repeat across lights, so remember the most recent counts instead of rescanning every draw.
        var memo_layers: [8]u32 = undefined;
        var memo_all: [8]usize = undefined;
        var memo_mask: [8]usize = undefined;
        var memo_len: usize = 0;
        const Counter = struct {
            fn get(me: *const PbrRenderer, layers: u32, ml: *[8]u32, ma: *[8]usize, mm: *[8]usize, len: *usize) struct { all: usize, mask: usize } {
                const key = layers & pbr.ALL_LAYERS;
                for (0..len.*) |i| if (ml[i] == key) return .{ .all = ma[i], .mask = mm[i] };
                const all = me.countCasters(key, false);
                const mask = me.countCasters(key, true);
                if (len.* < 8) {
                    ml[len.*] = key;
                    ma[len.*] = all;
                    mm[len.*] = mask;
                    len.* += 1;
                }
                return .{ .all = all, .mask = mask };
            }
        };
        if (prepass) {
            for (self.queued_draws.items) |qm| {
                if (qm.material.alpha_mode == .blend) continue;
                budget.shadow += 1;
                if (qm.material.alpha_mode == .mask) budget.mask += 1;
            }
        }
        if (cascades > 0) {
            const c = Counter.get(self, sun_layers, &memo_layers, &memo_all, &memo_mask, &memo_len);
            budget.shadow += cascades * c.all;
            budget.mask += cascades * c.mask;
        }
        for (0..pt_count) |i| {
            if (splan.point[i].first_tile < 0) continue;
            const c = Counter.get(self, self.frame_data.point_lights[i].layers, &memo_layers, &memo_all, &memo_mask, &memo_len);
            budget.shadow += 6 * c.all;
            budget.mask += 6 * c.mask;
        }
        for (0..sp_count) |i| {
            if (splan.spot[i].first_tile < 0) continue;
            const c = Counter.get(self, self.frame_data.spot_lights[i].layers, &memo_layers, &memo_all, &memo_mask, &memo_len);
            budget.shadow += c.all;
            budget.mask += c.mask;
        }
        return budget;
    }

    fn flushScratch(self: *PbrRenderer, g: *Gpu, db: *DrawBuffer, list: *std.ArrayList(u8), lay: gpu.BindGroupLayoutHandle, bind_size: u64, label: []const u8) !void {
        if (list.items.len == 0) return;
        try self.ensureDrawBuffer(g, db, lay, bind_size, list.items.len, label);
        try self.device.?.writeBuffer(db.buffer.?, 0, list.items);
    }

    // --------------------------------------------------------------------------------------------
    // Frame
    // --------------------------------------------------------------------------------------------

    const ShadowKind = layout.ShadowDrawKind;

    /// Depth-only draws: shadow cascades/tiles (`.light`) or the camera depth prepass (`.depth_prepass`).
    fn drawShadowQueue(
        self: *PbrRenderer,
        g: *Gpu,
        rec: *gpu.CommandRecorder,
        store: *const graphics.textures.TextureStore,
        kind: ShadowKind,
        light_vp: math3d.Mat4,
        light_layers: u32,
        sl: u32,
        sm: u32,
    ) !void {
        var active: ?gpu.RenderPipelineHandle = null;
        const groups = &self.groups.?;
        const pass_kind: materials.PassKind = if (kind == .light) .shadow_pass else .depth_prepass;
        for (self.queued_draws.items, 0..) |qm, qi| {
            // Transparent surfaces must not write depth in the prepass, or SSAO and contact shadows treat them as solid.
            if (kind == .depth_prepass and (qm.material.alpha_mode == .blend or qm.pipeline_state.phase == .transparent or !qm.pipeline_state.depth_write)) continue;
            // Respect MaterialPipelineState.casts_shadows in light shadow maps.
            if (kind == .light and !qm.pipeline_state.casts_shadows) continue;
            // Only meshes that share a layer with the light cast into its map (the prepass draws everything).
            if (kind == .light and !pbr.layersOverlap(light_layers, qm.layers)) continue;
            const mesh = self.base.meshes.get(@bitCast(qm.mesh_asset)) orelse continue;
            var cull_sphere = shadow_cull.transformSphere(qm.model_matrix, mesh.bounds);
            cull_sphere.radius += @max(qm.pipeline_state.bounds_expansion, 0.0);
            // Casters fully outside this light's frustum cannot put a shadow inside it.
            if (kind == .light and shadow_cull.sphereOutsideLightFrustum(light_vp.m, cull_sphere)) continue;

            const mat = qm.material;
            const is_skinned = qm.joint_matrices != null and qm.joint_matrices.?.len > 0 and mesh.skin_buffer != null and self.joint_palette_buffer != null;
            const dcd = if (qi < self.draw_custom_data.items.len) self.draw_custom_data.items[qi] else DrawCustomData{};
            const desc_opt: ?materials.MaterialDescriptor = if (self.material_registry) |reg|
                (if (qm.material_handle) |mh| reg.getSlotDescriptor(mh) else null)
            else
                null;
            const qm_shadow_vs: ?[]const u8 = if (@hasField(layout.QueuedPbrDraw, "custom_shadow_vs_wgsl")) qm.custom_shadow_vs_wgsl else null;
            const qm_shadow_fs: ?[]const u8 = if (@hasField(layout.QueuedPbrDraw, "custom_shadow_fs_wgsl")) qm.custom_shadow_fs_wgsl else null;
            const custom_shadow_vs: ?[]const u8 = if (kind == .light)
                (dcd.shadow_vs_wgsl orelse qm_shadow_vs orelse if (desc_opt) |d| (d.compiled_shadow_vs_wgsl orelse d.compiled_vs_wgsl) else qm.custom_vs_wgsl)
            else
                (dcd.prepass_vs_wgsl orelse if (desc_opt) |d| (d.compiled_prepass_vs_wgsl orelse d.compiled_vs_wgsl) else qm.custom_vs_wgsl);
            const custom_shadow_fs: ?[]const u8 = if (kind == .light)
                (dcd.shadow_fs_wgsl orelse qm_shadow_fs orelse if (desc_opt) |d| d.compiled_shadow_fs_wgsl else null)
            else
                (dcd.prepass_fs_wgsl orelse if (desc_opt) |d| d.compiled_prepass_fs_wgsl else null);
            const custom_bindings: []const materials.BindingDesc = if (dcd.bindings_len > 0)
                self.draw_custom_bindings_pool.items[dcd.bindings_start..][0..dcd.bindings_len]
            else if (desc_opt) |d|
                d.bindings
            else
                &.{};
            const custom_bindings_hash = Gpu.hashBindings(custom_bindings);
            const custom_resources: []const materials.CustomResourceBinding = if (dcd.resources_len > 0)
                self.draw_custom_resources_pool.items[dcd.resources_start..][0..dcd.resources_len]
            else
                &.{};

            const default_pipe = if (mat.alpha_mode == .mask)
                (if (is_skinned)
                    (if (mat.double_sided) g.shadow_mask_skinned_double_sided else g.shadow_mask_skinned)
                else
                    (if (mat.double_sided) g.shadow_mask_double_sided else g.shadow_mask))
            else if (is_skinned)
                (if (mat.double_sided) g.shadow_skinned_double_sided else g.shadow_skinned_opaque)
            else
                (if (mat.double_sided) g.shadow_double_sided else g.shadow_opaque);

            const is_custom_shadow = custom_shadow_vs != null or custom_shadow_fs != null or custom_bindings.len > 0;
            // Custom depth shaders keep their own pipelines and draw the mesh undeformed.
            const use_morph = !is_custom_shadow and self.canMorph(mesh, qm.morph_weights);
            const custom_pipe: ?gpu.RenderPipelineHandle = if (is_custom_shadow) blk: {
                const qm_shadow_vs_entry: []const u8 = if (@hasField(layout.QueuedPbrDraw, "shadow_vertex_entry")) qm.shadow_vertex_entry else "main";
                const qm_shadow_fs_entry: []const u8 = if (@hasField(layout.QueuedPbrDraw, "shadow_fragment_entry")) qm.shadow_fragment_entry else "main";
                const vs_entry = if (kind == .light)
                    (if (dcd.shadow_vs_wgsl != null) dcd.shadow_vertex_entry else if (qm_shadow_vs != null) qm_shadow_vs_entry else if (desc_opt) |d| (if (d.shaders.shadow_vertex != null or d.compiled_shadow_vs_wgsl != null) d.shaders.shadow_vertex_entry else d.shaders.vertex_entry) else qm.vertex_entry)
                else
                    (if (dcd.prepass_vs_wgsl != null) dcd.prepass_vertex_entry else if (desc_opt) |d| (if (d.shaders.prepass_vertex != null or d.compiled_prepass_vs_wgsl != null) d.shaders.prepass_vertex_entry else d.shaders.vertex_entry) else qm.vertex_entry);
                const effective_shadow_fs: ?[]const u8 = custom_shadow_fs orelse (if (mat.alpha_mode == .mask) shadow_mask_fs_wgsl else null);
                const fs_entry = if (custom_shadow_fs != null)
                    (if (kind == .light)
                        (if (dcd.shadow_fs_wgsl != null) dcd.shadow_fragment_entry else if (qm_shadow_fs != null) qm_shadow_fs_entry else if (desc_opt) |d| d.shaders.shadow_fragment_entry else "main")
                    else
                        (if (dcd.prepass_fs_wgsl != null) dcd.prepass_fragment_entry else if (desc_opt) |d| d.shaders.prepass_fragment_entry else "main"))
                else
                    "main";
                break :blk try self.resolveCustomPipeline(g, .{
                    .material_type_id = qm.material_type_id,
                    .spec_key_hash = qm.spec_key_hash,
                    .pass_kind = pass_kind,
                    .vs_wgsl = custom_shadow_vs,
                    .fs_wgsl = effective_shadow_fs,
                    .vertex_entry = vs_entry,
                    .fragment_entry = fs_entry,
                    .bindings = custom_bindings,
                    .bindings_hash = custom_bindings_hash,
                    .pipeline_state = qm.pipeline_state,
                    .double_sided_fallback = mat.double_sided,
                    .blend_fallback = false,
                    .reuse_depth = false,
                    .is_skinned = is_skinned,
                    .transport = false,
                    .motion_vectors = false,
                });
            } else null;
            const pipe = custom_pipe orelse if (use_morph)
                try g.morphDepthPipeline(mat.alpha_mode == .mask, mat.double_sided)
            else
                default_pipe;
            if (active == null or !active.?.eql(pipe)) {
                try rec.setRenderPipeline(pipe);
                active = pipe;
            }

            const using_custom_layout = custom_pipe != null;
            const custom_slot = if (qi < self.custom_slots.items.len) self.custom_slots.items[qi] else CustomUniformSlot{};
            if (using_custom_layout) {
                if (custom_bindings.len > 0) {
                    const g0 = try self.resolveCustomGroup0(
                        g,
                        groups,
                        store,
                        custom_bindings_hash,
                        custom_bindings,
                        custom_resources,
                        dcd.resources_start,
                        g.white.view,
                        g.flat_normal.view,
                        g.white.view,
                        g.white.view,
                        g.white.view,
                        g.white.view,
                        g.feature_rects,
                        custom_slot.binding_size,
                    );
                    var has_g0_b3 = false;
                    for (custom_bindings) |b| {
                        if (b.group == 0 and b.binding == 3) {
                            has_g0_b3 = true;
                            break;
                        }
                    }
                    if (!has_g0_b3 or self.custom_ubo != null) {
                        try rec.setBindGroup(0, g0, &.{custom_slot.offset});
                    } else {
                        try rec.setBindGroup(0, g0, &.{});
                    }
                } else {
                    try rec.setBindGroup(0, g.empty_group, &.{});
                }
            }

            const base_entry = store.get2d(mat.base_color_tex);
            const base_view = if (base_entry) |e| e.view else g.white.view;
            if (using_custom_layout) {
                const g2 = try self.resolveCustomGroup2Shadow(g, groups, store, custom_bindings_hash, custom_bindings, custom_resources, dcd.resources_start, base_view);
                try rec.setBindGroup(2, g2, &.{});
                const params = layout.ShadowMaskParams{
                    .base_color = .{ mat.base_color[0] * qm.tint[0], mat.base_color[1] * qm.tint[1], mat.base_color[2] * qm.tint[2], mat.base_color[3] * qm.tint[3] },
                    .params = .{ mat.alpha_cutoff, 0, 0, 0 },
                };
                const mask_offset = try pushSlot(&self.mask_scratch, self.allocator, sm, std.mem.asBytes(&params));
                const g3 = try self.resolveCustomGroup3Shadow(g, groups, store, custom_bindings_hash, custom_bindings, custom_resources, dcd.resources_start);
                try rec.setBindGroup(3, g3, &.{mask_offset});
            } else if (mat.alpha_mode == .mask) {
                const group = try groups.get(frame_res.key(&.{ 0x6d61, frame_res.bits(base_view) }), .{ .layout = g.l_mask_tex, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = base_view } },
                    .{ .binding = 32, .resource = .{ .sampler = g.material } },
                } });
                try rec.setBindGroup(2, group, &.{});
                // Same alpha inputs as pbr.frag (base color * tint, texture alpha) so casters match what is shaded.
                const params = layout.ShadowMaskParams{
                    .base_color = .{ mat.base_color[0] * qm.tint[0], mat.base_color[1] * qm.tint[1], mat.base_color[2] * qm.tint[2], mat.base_color[3] * qm.tint[3] },
                    .params = .{ mat.alpha_cutoff, 0, 0, 0 },
                };
                const mask_offset = try pushSlot(&self.mask_scratch, self.allocator, sm, std.mem.asBytes(&params));
                try rec.setBindGroup(3, self.mask_group(), &.{mask_offset});
            }

            const mvp: [16]f32 = switch (kind) {
                .light => math3d.Mat4.mul(light_vp, .{ .m = qm.model_matrix }).m,
                .depth_prepass => math3d.Mat4.mul(.{ .m = self.frame_data.view_proj }, .{ .m = qm.model_matrix }).m,
            };
            if (is_skinned or use_morph) {
                const skin_off: u32 = if (is_skinned) self.joint_palette_offsets.items[qi] else 0;
                const skin_cnt: u32 = if (is_skinned) @intCast(qm.joint_matrices.?.len) else 0;
                const ShadowSkinnedUniforms = extern struct {
                    light_mvp: [16]f32,
                    skin_info: [4]u32,
                };
                // skin_info.zw: morph weight offset/count, read only by the morph depth shader.
                const su = ShadowSkinnedUniforms{
                    .light_mvp = mvp,
                    .skin_info = if (use_morph) .{ skin_off, skin_cnt, qm.morph_weights[0], qm.morph_weights[1] } else .{ skin_off, skin_cnt, 0, 0 },
                };
                const offset = try pushSlot(&self.shadow_scratch, self.allocator, sl, std.mem.asBytes(&su));
                const shadow_skinned_group = if (use_morph)
                    try self.morphVertexGroup(g, groups, .depth, mesh.morph_buffer.?, mesh.morph_buffer_size)
                else if (using_custom_layout)
                    try self.resolveCustomGroup1Shadow(g, groups, store, custom_bindings_hash, custom_bindings, custom_resources, dcd.resources_start, true, self.joint_palette_buffer.?)
                else if (self.joint_palette_buffer) |jbuf|
                    try groups.get(frame_res.key(&.{ 0x6d62, frame_res.bits(self.shadow_vs.buffer.?), frame_res.bits(jbuf) }), .{
                        .layout = g.l_vs_shadow_skinned,
                        .entries = &.{
                            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.shadow_vs.buffer.?, .offset = 0, .size = 80 } } },
                            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = jbuf, .offset = 0, .size = self.joint_palette_capacity * @sizeOf([16]f32) } } },
                        },
                    })
                else
                    unreachable; // is_skinned requires the joint palette.
                try rec.setBindGroup(1, shadow_skinned_group, &.{offset});
                try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
                try rec.setVertexBuffer(1, mesh.skin_buffer.?, 0, 0);
            } else {
                const offset = try pushSlot(&self.shadow_scratch, self.allocator, sl, std.mem.asBytes(&mvp));
                const g1 = if (using_custom_layout)
                    try self.resolveCustomGroup1Shadow(g, groups, store, custom_bindings_hash, custom_bindings, custom_resources, dcd.resources_start, false, null)
                else
                    self.shadow_group();
                try rec.setBindGroup(1, g1, &.{offset});
                try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
            }
            try rec.setIndexBuffer(mesh.index_buffer, .uint32, 0, 0);
            try rec.drawIndexed(mesh.index_count, 1, 0, 0, 0);
        }
        if (kind != .light) return;

        for (self.shadow_casters.items, 0..) |sc, sci| {
            if (!pbr.layersOverlap(light_layers, sc.layers)) continue;
            const mesh = self.base.meshes.get(@bitCast(sc.mesh_asset)) orelse continue;
            const scd = if (sci < self.shadow_caster_custom_data.items.len) self.shadow_caster_custom_data.items[sci] else ShadowCasterCustomData{};
            var sc_sphere = shadow_cull.transformSphere(sc.model_matrix, mesh.bounds);
            const sc_expansion = if (@hasField(layout.QueuedShadowCaster, "bounds_expansion")) @max(sc.bounds_expansion, scd.bounds_expansion) else scd.bounds_expansion;
            sc_sphere.radius += @max(sc_expansion, 0.0);
            if (shadow_cull.sphereOutsideLightFrustum(light_vp.m, sc_sphere)) continue;

            const sc_mh = if (@hasField(layout.QueuedShadowCaster, "material_handle")) sc.material_handle else scd.material_handle;
            const sc_desc_opt: ?materials.MaterialDescriptor = if (self.material_registry) |reg|
                (if (sc_mh) |mh| reg.getSlotDescriptor(mh) else null)
            else
                null;
            const sc_vs: ?[]const u8 = if (scd.shadow_vs_wgsl) |s|
                s
            else if (sc_desc_opt) |d|
                (d.compiled_shadow_vs_wgsl orelse d.compiled_vs_wgsl)
            else if (@hasField(layout.QueuedShadowCaster, "custom_vs_wgsl"))
                sc.custom_vs_wgsl
            else
                null;
            const sc_fs: ?[]const u8 = if (scd.shadow_fs_wgsl) |s|
                s
            else if (sc_desc_opt) |d|
                d.compiled_shadow_fs_wgsl
            else
                null;
            const sc_bindings: []const materials.BindingDesc = if (scd.bindings_len > 0)
                self.draw_custom_bindings_pool.items[scd.bindings_start..][0..scd.bindings_len]
            else if (sc_desc_opt) |d|
                d.bindings
            else
                &.{};
            const sc_bindings_hash = Gpu.hashBindings(sc_bindings);
            const sc_resources: []const materials.CustomResourceBinding = if (scd.resources_len > 0)
                self.draw_custom_resources_pool.items[scd.resources_start..][0..scd.resources_len]
            else
                &.{};
            const sc_is_skinned = (scd.joint_matrices != null or (if (@hasField(layout.QueuedShadowCaster, "is_skinned")) sc.is_skinned else false));
            const sc_can_skin = sc_is_skinned and scd.joint_matrices != null and mesh.skin_buffer != null and self.joint_palette_buffer != null;
            const is_custom_caster = sc_vs != null or sc_fs != null or sc_bindings.len > 0;
            const sc_morph = !is_custom_caster and self.canMorph(mesh, scd.morph_weights);
            const sc_custom_pipe: ?gpu.RenderPipelineHandle = if (is_custom_caster) blk: {
                const sc_tid: u64 = if (@hasField(layout.QueuedShadowCaster, "material_type_id")) sc.material_type_id else scd.material_type_id;
                const sc_spec: u64 = if (@hasField(layout.QueuedShadowCaster, "spec_key_hash")) sc.spec_key_hash else scd.spec_key_hash;
                const sc_pstate: materials.MaterialPipelineState = if (sc_desc_opt) |d| d.pipeline else scd.pipeline_state;
                const sc_vs_entry = if (scd.shadow_vs_wgsl != null) scd.shadow_vertex_entry else if (sc_desc_opt) |d| (if (d.shaders.shadow_vertex != null or d.compiled_shadow_vs_wgsl != null) d.shaders.shadow_vertex_entry else d.shaders.vertex_entry) else "main";
                const effective_sc_fs: ?[]const u8 = sc_fs orelse (if (scd.alpha_mode == .mask) shadow_mask_fs_wgsl else null);
                const sc_fs_entry = if (sc_fs != null)
                    (if (scd.shadow_fs_wgsl != null) scd.shadow_fragment_entry else if (sc_desc_opt) |d| d.shaders.shadow_fragment_entry else "main")
                else
                    "main";
                break :blk try self.resolveCustomPipeline(g, .{
                    .material_type_id = sc_tid,
                    .spec_key_hash = sc_spec,
                    .pass_kind = .shadow_pass,
                    .vs_wgsl = sc_vs,
                    .fs_wgsl = effective_sc_fs,
                    .vertex_entry = sc_vs_entry,
                    .fragment_entry = sc_fs_entry,
                    .bindings = sc_bindings,
                    .bindings_hash = sc_bindings_hash,
                    .pipeline_state = sc_pstate,
                    .double_sided_fallback = sc_pstate.cull == .none,
                    .blend_fallback = false,
                    .reuse_depth = false,
                    .is_skinned = sc_is_skinned,
                    .transport = false,
                    .motion_vectors = false,
                });
            } else null;
            const sc_default_pipe = if (sc_morph)
                try g.morphDepthPipeline(scd.alpha_mode == .mask, false)
            else if (sc_can_skin)
                (if (scd.alpha_mode == .mask) g.shadow_mask_skinned else g.shadow_skinned_opaque)
            else if (scd.alpha_mode == .mask)
                g.shadow_mask
            else
                g.shadow_opaque;
            const sc_pipe = sc_custom_pipe orelse sc_default_pipe;
            if (active == null or !active.?.eql(sc_pipe)) {
                try rec.setRenderPipeline(sc_pipe);
                active = sc_pipe;
            }
            const sc_mat_opt: ?*const pbr.StandardMaterial = if (self.material_registry) |reg|
                (if (sc_mh) |mh| reg.getConst(mh) else null)
            else
                null;
            const sc_base_view = if (sc_mat_opt) |m|
                (if (store.get2d(m.base_color_tex)) |e| e.view else g.white.view)
            else
                g.white.view;
            if (sc_custom_pipe != null) {
                if (sc_bindings.len > 0) {
                    const sc_slot_idx = self.queued_draws.items.len + sci;
                    const sc_slot = if (sc_slot_idx < self.custom_slots.items.len) self.custom_slots.items[sc_slot_idx] else CustomUniformSlot{};
                    const g0 = try self.resolveCustomGroup0(
                        g,
                        groups,
                        store,
                        sc_bindings_hash,
                        sc_bindings,
                        sc_resources,
                        scd.resources_start,
                        g.white.view,
                        g.flat_normal.view,
                        g.white.view,
                        g.white.view,
                        g.white.view,
                        g.white.view,
                        g.feature_rects,
                        sc_slot.binding_size,
                    );
                    try rec.setBindGroup(0, g0, &.{sc_slot.offset});
                } else {
                    try rec.setBindGroup(0, g.empty_group, &.{});
                }
                const g2 = try self.resolveCustomGroup2Shadow(g, groups, store, sc_bindings_hash, sc_bindings, sc_resources, scd.resources_start, sc_base_view);
                try rec.setBindGroup(2, g2, &.{});
                const sc_mask_offset: u32 = if (scd.alpha_mode == .mask) blk: {
                    const params = if (sc_mat_opt) |m| layout.ShadowMaskParams{
                        .base_color = m.base_color,
                        .params = .{ m.alpha_cutoff, 0, 0, 0 },
                    } else layout.ShadowMaskParams{
                        .base_color = .{ 1, 1, 1, 1 },
                        .params = .{ 0.5, 0, 0, 0 },
                    };
                    break :blk try pushSlot(&self.mask_scratch, self.allocator, sm, std.mem.asBytes(&params));
                } else 0;
                const g3 = try self.resolveCustomGroup3Shadow(g, groups, store, sc_bindings_hash, sc_bindings, sc_resources, scd.resources_start);
                try rec.setBindGroup(3, g3, &.{sc_mask_offset});
            } else if (scd.alpha_mode == .mask) {
                const group = try groups.get(frame_res.key(&.{ 0x6d61, frame_res.bits(sc_base_view) }), .{ .layout = g.l_mask_tex, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = sc_base_view } },
                    .{ .binding = 32, .resource = .{ .sampler = g.material } },
                } });
                try rec.setBindGroup(2, group, &.{});
                const params = if (sc_mat_opt) |m| layout.ShadowMaskParams{
                    .base_color = m.base_color,
                    .params = .{ m.alpha_cutoff, 0, 0, 0 },
                } else layout.ShadowMaskParams{
                    .base_color = .{ 1, 1, 1, 1 },
                    .params = .{ 0.5, 0, 0, 0 },
                };
                const mask_offset = try pushSlot(&self.mask_scratch, self.allocator, sm, std.mem.asBytes(&params));
                try rec.setBindGroup(3, self.mask_group(), &.{mask_offset});
            }
            const lmvp = math3d.Mat4.mul(light_vp, .{ .m = sc.model_matrix });
            if (sc_can_skin or sc_morph) {
                const sc_joint_idx = self.queued_draws.items.len + sci;
                const skin_off: u32 = if (sc_can_skin and sc_joint_idx < self.joint_palette_offsets.items.len) self.joint_palette_offsets.items[sc_joint_idx] else 0;
                const skin_cnt: u32 = if (sc_can_skin) @intCast(scd.joint_matrices.?.len) else 0;
                const ShadowSkinnedUniforms = extern struct {
                    light_mvp: [16]f32,
                    skin_info: [4]u32,
                };
                // skin_info.zw: morph weight offset/count, read only by the morph depth shader.
                const su = ShadowSkinnedUniforms{
                    .light_mvp = lmvp.m,
                    .skin_info = if (sc_morph) .{ skin_off, skin_cnt, scd.morph_weights[0], scd.morph_weights[1] } else .{ skin_off, skin_cnt, 0, 0 },
                };
                const offset = try pushSlot(&self.shadow_scratch, self.allocator, sl, std.mem.asBytes(&su));
                const shadow_skinned_group = if (sc_morph)
                    try self.morphVertexGroup(g, groups, .depth, mesh.morph_buffer.?, mesh.morph_buffer_size)
                else if (sc_custom_pipe != null)
                    try self.resolveCustomGroup1Shadow(g, groups, store, sc_bindings_hash, sc_bindings, sc_resources, scd.resources_start, true, self.joint_palette_buffer.?)
                else if (self.joint_palette_buffer) |jbuf|
                    try groups.get(frame_res.key(&.{ 0x6d62, frame_res.bits(self.shadow_vs.buffer.?), frame_res.bits(jbuf) }), .{
                        .layout = g.l_vs_shadow_skinned,
                        .entries = &.{
                            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.shadow_vs.buffer.?, .offset = 0, .size = 80 } } },
                            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = jbuf, .offset = 0, .size = self.joint_palette_capacity * @sizeOf([16]f32) } } },
                        },
                    })
                else
                    unreachable; // sc_can_skin requires the joint palette.
                try rec.setBindGroup(1, shadow_skinned_group, &.{offset});
                try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
                try rec.setVertexBuffer(1, mesh.skin_buffer.?, 0, 0);
            } else {
                const offset = try pushSlot(&self.shadow_scratch, self.allocator, sl, std.mem.asBytes(&lmvp.m));
                const g1 = if (sc_custom_pipe != null)
                    try self.resolveCustomGroup1Shadow(g, groups, store, sc_bindings_hash, sc_bindings, sc_resources, scd.resources_start, false, null)
                else
                    self.shadow_group();
                try rec.setBindGroup(1, g1, &.{offset});
                try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
            }
            try rec.setIndexBuffer(mesh.index_buffer, .uint32, 0, 0);
            try rec.drawIndexed(mesh.index_count, 1, 0, 0, 0);
        }
    }

    const CustomPipelineRequest = struct {
        material_type_id: u64,
        spec_key_hash: u64,
        pass_kind: materials.PassKind,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
        vertex_entry: []const u8,
        fragment_entry: []const u8,
        bindings: []const materials.BindingDesc,
        bindings_hash: u64,
        pipeline_state: materials.MaterialPipelineState,
        double_sided_fallback: bool,
        blend_fallback: bool,
        reuse_depth: bool,
        is_skinned: bool,
        transport: bool,
        motion_vectors: bool,
        instanced: bool = false,
    };

    const OwnedCustomPipelineRequest = struct {
        req: CustomPipelineRequest,
        slot_key: u64,

        fn clone(allocator: std.mem.Allocator, req: CustomPipelineRequest, slot_key: u64) !OwnedCustomPipelineRequest {
            var cloned = req;
            cloned.vs_wgsl = if (req.vs_wgsl) |s| try allocator.dupe(u8, s) else null;
            errdefer if (cloned.vs_wgsl) |s| allocator.free(s);
            cloned.fs_wgsl = if (req.fs_wgsl) |s| try allocator.dupe(u8, s) else null;
            errdefer if (cloned.fs_wgsl) |s| allocator.free(s);
            cloned.vertex_entry = try allocator.dupe(u8, req.vertex_entry);
            errdefer allocator.free(cloned.vertex_entry);
            cloned.fragment_entry = try allocator.dupe(u8, req.fragment_entry);
            errdefer allocator.free(cloned.fragment_entry);
            cloned.bindings = if (req.bindings.len > 0) try allocator.dupe(materials.BindingDesc, req.bindings) else &.{};
            return .{
                .req = cloned,
                .slot_key = slot_key,
            };
        }

        fn deinit(self: *OwnedCustomPipelineRequest, allocator: std.mem.Allocator) void {
            if (self.req.vs_wgsl) |s| allocator.free(s);
            if (self.req.fs_wgsl) |s| allocator.free(s);
            allocator.free(self.req.vertex_entry);
            allocator.free(self.req.fragment_entry);
            if (self.req.bindings.len > 0) allocator.free(self.req.bindings);
            self.* = undefined;
        }
    };

    fn prepareCustomUniformBuffer(self: *PbrRenderer, device: gpu.GpuDevice) !void {
        self.custom_scratch.clearRetainingCapacity();
        self.custom_slots.clearRetainingCapacity();
        const total_draws = self.queued_draws.items.len + self.shadow_casters.items.len;
        if (total_draws > 0) {
            try self.custom_slots.resize(self.allocator, total_draws);
            @memset(self.custom_slots.items, .{});
            for (self.queued_draws.items, 0..) |qm, idx| {
                const dcd = if (idx < self.draw_custom_data.items.len) self.draw_custom_data.items[idx] else DrawCustomData{};
                const has_forward_state = qm.custom_vs_wgsl != null or
                    qm.custom_fs_wgsl != null or qm.custom_uniforms != null;
                if (!needsCustomSlot(has_forward_state, dcd)) continue;
                const u_len = if (qm.custom_uniforms) |u_bytes| u_bytes.len else 0;
                const bind_size = std.mem.alignForward(usize, @max(u_len, 16), 16);
                const slot_stride = std.mem.alignForward(usize, @max(bind_size, 64), 256);
                const off: u32 = @intCast(self.custom_scratch.items.len);
                self.custom_slots.items[idx] = .{ .offset = off, .binding_size = @intCast(slot_stride) };
                try self.custom_scratch.appendNTimes(self.allocator, 0, slot_stride);
                if (u_len > 0) {
                    @memcpy(self.custom_scratch.items[off .. off + u_len], qm.custom_uniforms.?);
                }
            }
            for (self.shadow_caster_custom_data.items, 0..) |scd, sci| {
                if (scd.custom_uniforms == null and scd.bindings_len == 0) continue;
                const u_len = if (scd.custom_uniforms) |u_bytes| u_bytes.len else 0;
                const bind_size = std.mem.alignForward(usize, @max(u_len, 16), 16);
                const slot_stride = std.mem.alignForward(usize, @max(bind_size, 64), 256);
                const off: u32 = @intCast(self.custom_scratch.items.len);
                self.custom_slots.items[self.queued_draws.items.len + sci] = .{ .offset = off, .binding_size = @intCast(slot_stride) };
                try self.custom_scratch.appendNTimes(self.allocator, 0, slot_stride);
                if (u_len > 0) {
                    @memcpy(self.custom_scratch.items[off .. off + u_len], scd.custom_uniforms.?);
                }
            }
        }
        // Upload any per-binding uniform_bytes stored in draw_custom_resources_pool.
        for (self.draw_custom_resources_pool.items) |*crb| {
            if (crb.kind == .uniform_bytes and crb.uniform_bytes.len > 0) {
                const u_len = crb.uniform_bytes.len;
                const bind_size = std.mem.alignForward(usize, @max(u_len, 16), 16);
                const slot_stride = std.mem.alignForward(usize, @max(bind_size, 64), 256);
                const off: u32 = @intCast(self.custom_scratch.items.len);
                try self.custom_scratch.appendNTimes(self.allocator, 0, slot_stride);
                @memcpy(self.custom_scratch.items[off .. off + u_len], crb.uniform_bytes);
                crb.buffer_index = off;
                crb.buffer_generation = @intCast(bind_size);
            }
        }
        // Upload any per-binding uniform_bytes stored in queued_compute_dispatches.
        for (self.queued_compute_dispatches.items) |item| {
            for (@constCast(item.resources)) |*r| {
                if (r.resource == .uniform_bytes and r.resource.uniform_bytes.bytes.len > 0) {
                    const u_len = r.resource.uniform_bytes.bytes.len;
                    const bind_size = std.mem.alignForward(usize, @max(u_len, 16), 16);
                    const slot_stride = std.mem.alignForward(usize, @max(bind_size, 64), 256);
                    const off: u32 = @intCast(self.custom_scratch.items.len);
                    try self.custom_scratch.appendNTimes(self.allocator, 0, slot_stride);
                    @memcpy(self.custom_scratch.items[off .. off + u_len], r.resource.uniform_bytes.bytes);
                    r.resource.uniform_bytes.ubo_offset = off;
                    r.resource.uniform_bytes.ubo_size = @intCast(bind_size);
                }
            }
        }
        if (self.custom_scratch.items.len > 0) {
            const needed = self.custom_scratch.items.len;
            if (self.custom_ubo == null or self.custom_ubo_cap < needed) {
                const new_buf = try device.createBuffer(.{
                    .label = "custom material uniforms",
                    .size = needed,
                    .usage = .{ .uniform = true, .copy_dst = true },
                });
                if (self.custom_ubo) |old| device.destroyBuffer(old);
                self.custom_ubo = new_buf;
                self.custom_ubo_cap = needed;
            }
            try device.writeBuffer(self.custom_ubo.?, 0, self.custom_scratch.items);
        }
    }

    fn findCustomResource(resources: []const materials.CustomResourceBinding, group: u32, binding: u32) ?materials.CustomResourceBinding {
        for (resources) |r| {
            if (r.group == group and r.binding == binding) return r;
        }
        return null;
    }

    fn resolveCustomSampler(g: *Gpu, crb: ?materials.CustomResourceBinding) !gpu.SamplerHandle {
        const c = crb orelse return g.material;
        if (c.sampler_id == 0) return g.material;
        const h: gpu.SamplerHandle = @bitCast(c.sampler_id);
        if (!h.isNone()) return h;
        return switch (c.sampler_id) {
            1 => g.linear,
            2 => g.nearest,
            3 => g.ibl,
            4 => g.shadow_cmp,
            else => if (c.allow_fallback) g.material else error.MissingCustomSampler,
        };
    }

    fn appendCustomBindingEntry(
        self: *PbrRenderer,
        g: *Gpu,
        store: *const graphics.textures.TextureStore,
        b: materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        default_ubo_size: u64,
        entries: *std.ArrayList(gpu.BindGroupEntry),
        key_parts: *std.ArrayList(u64),
    ) !void {
        const crb = findCustomResource(resources, b.group, b.binding);
        try key_parts.append(self.allocator, b.binding);
        try key_parts.append(self.allocator, @backingInt(b.kind));
        switch (b.kind) {
            .uniform_buffer => {
                if (b.group == 0 and b.binding == 3 and self.custom_ubo != null and (crb == null or crb.?.uniform_bytes.len == 0)) {
                    try entries.append(self.allocator, .{
                        .binding = 3,
                        .resource = .{ .buffer = .{ .buffer = self.custom_ubo.?, .offset = 0, .size = default_ubo_size } },
                    });
                    try key_parts.append(self.allocator, frame_res.bits(self.custom_ubo.?));
                    try key_parts.append(self.allocator, default_ubo_size);
                } else if (crb != null and crb.?.kind == .uniform_bytes and crb.?.uniform_bytes.len > 0 and self.custom_ubo != null) {
                    const off: u64 = crb.?.buffer_index;
                    const sz: u64 = crb.?.buffer_generation;
                    try entries.append(self.allocator, .{
                        .binding = b.binding,
                        .resource = .{ .buffer = .{ .buffer = self.custom_ubo.?, .offset = off, .size = sz } },
                    });
                    try key_parts.append(self.allocator, frame_res.bits(self.custom_ubo.?));
                    try key_parts.append(self.allocator, off);
                    try key_parts.append(self.allocator, sz);
                } else if (crb == null or crb.?.allow_fallback) {
                    const sz = @max(b.min_size, 16);
                    try entries.append(self.allocator, .{
                        .binding = b.binding,
                        .resource = .{ .buffer = .{ .buffer = g.dummy_ubo, .offset = 0, .size = sz } },
                    });
                    try key_parts.append(self.allocator, frame_res.bits(g.dummy_ubo));
                    try key_parts.append(self.allocator, sz);
                } else {
                    return error.MissingCustomUniformBuffer;
                }
            },
            .sampled_texture => {
                const white = g.whiteView(b.texture_dimension);
                const view = if (crb) |c| blk: {
                    if (c.texture_id == 0) break :blk white;
                    if (customTexture(store, c.texture_id, b)) |view| break :blk view;
                    if (c.allow_fallback) break :blk white;
                    return error.MissingCustomTexture;
                } else white;
                try entries.append(self.allocator, .{ .binding = b.binding, .resource = .{ .texture_view = view } });
                try key_parts.append(self.allocator, frame_res.bits(view));
            },
            .sampler => {
                const samp = try resolveCustomSampler(g, crb);
                try entries.append(self.allocator, .{ .binding = b.binding, .resource = .{ .sampler = samp } });
                try key_parts.append(self.allocator, frame_res.bits(samp));
            },
            .read_only_storage_buffer, .storage_buffer => {
                const buf = if (crb) |c| blk: {
                    if (self.getGpuShaderBuffer(.{ .index = c.buffer_index, .generation = c.buffer_generation })) |real| break :blk real;
                    if (c.allow_fallback) break :blk g.dummy_sbo;
                    return error.MissingCustomShaderBuffer;
                } else g.dummy_sbo;
                try entries.append(self.allocator, .{ .binding = b.binding, .resource = .{ .buffer = .{ .buffer = buf } } });
                try key_parts.append(self.allocator, frame_res.bits(buf));
            },
            .storage_texture => {
                const view = if (crb) |c| blk: {
                    if (c.texture_id != 0) {
                        if (store.get2d(c.texture_id)) |e| break :blk e.view;
                    }
                    if (c.allow_fallback) break :blk g.exposure.view;
                    return error.MissingCustomStorageTexture;
                } else g.exposure.view;
                try entries.append(self.allocator, .{ .binding = b.binding, .resource = .{ .texture_view = view } });
                try key_parts.append(self.allocator, frame_res.bits(view));
            },
        }
    }

    /// View of a texture for a custom binding, or null when it is missing or has another shape.
    fn customTexture(store: *const graphics.textures.TextureStore, id: u64, binding: materials.BindingDesc) ?gpu.TextureViewHandle {
        const entry = store.get(id) orelse return null;
        const shape: graphics.texture_data.Shape = switch (binding.texture_dimension) {
            .d2 => .d2,
            .d2_array => .d2_array,
            .cube => .cube,
            .cube_array => .cube_array,
            .d3 => .d3,
        };
        return if (entry.shape == shape) entry.view else null;
    }

    fn resolveCustomGroup0(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        _: u32,
        base_v: gpu.TextureViewHandle,
        norm_v: gpu.TextureViewHandle,
        mr_v: gpu.TextureViewHandle,
        ao_v: gpu.TextureViewHandle,
        em_v: gpu.TextureViewHandle,
        feature_v: gpu.TextureViewHandle,
        feature_b: gpu.BufferHandle,
        binding_size: u64,
    ) !gpu.BindGroupHandle {
        const custom_bgl = try g.getOrCreateCustomBindGroupLayout(bindings_hash, bindings);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{
            0x6d05,
            bindings_hash,
            frame_res.bits(base_v),
            frame_res.bits(norm_v),
            frame_res.bits(mr_v),
            frame_res.bits(ao_v),
            frame_res.bits(em_v),
            frame_res.bits(feature_v),
            frame_res.bits(feature_b),
        });
        try entries.appendSlice(self.allocator, &.{
            .{ .binding = 0, .resource = .{ .texture_view = base_v } },
            .{ .binding = 32, .resource = .{ .sampler = g.material } },
            .{ .binding = 1, .resource = .{ .texture_view = norm_v } },
            .{ .binding = 33, .resource = .{ .sampler = g.material } },
            .{ .binding = 2, .resource = .{ .texture_view = mr_v } },
            .{ .binding = 34, .resource = .{ .sampler = g.material } },
            .{ .binding = 8, .resource = .{ .texture_view = ao_v } },
            .{ .binding = 40, .resource = .{ .sampler = g.material } },
            .{ .binding = 9, .resource = .{ .texture_view = em_v } },
            .{ .binding = 41, .resource = .{ .sampler = g.material } },
            .{ .binding = 20, .resource = .{ .texture_view = feature_v } },
            .{ .binding = 47, .resource = .{ .sampler = g.material } },
            .{ .binding = 21, .resource = .{ .buffer = .{ .buffer = feature_b, .size = pbr.feature_slot_count * 16 } } },
        });
        var has_g0_b3 = false;
        for (bindings) |b| {
            if (b.group == 0 and b.binding == 3) {
                has_g0_b3 = true;
                break;
            }
        }
        if (!has_g0_b3) {
            const ubo_handle = self.custom_ubo orelse g.dummy_ubo;
            const ubo_size = if (self.custom_ubo != null) binding_size else @as(u64, 64);
            try entries.append(self.allocator, .{
                .binding = 3,
                .resource = .{ .buffer = .{ .buffer = ubo_handle, .offset = 0, .size = ubo_size } },
            });
            try key_parts.append(self.allocator, frame_res.bits(ubo_handle));
            try key_parts.append(self.allocator, ubo_size);
        }
        for (bindings) |b| {
            if (b.group != 0) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, binding_size, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = custom_bgl, .entries = entries.items });
    }

    fn resolveCustomGroup1Lit(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        is_skinned: bool,
        jbuf: ?gpu.BufferHandle,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 1, is_skinned, .forward);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{ 0x6d11, bindings_hash, @intFromBool(is_skinned), frame_res.bits(self.draw_vs.buffer.?) });
        try entries.append(self.allocator, .{
            .binding = 0,
            .resource = .{ .buffer = .{ .buffer = self.draw_vs.buffer.?, .offset = 0, .size = @sizeOf(layout.PbrVertUniforms) } },
        });
        if (is_skinned) {
            const jb = jbuf.?;
            const jsz = self.joint_palette_capacity * @sizeOf([16]f32);
            try entries.append(self.allocator, .{
                .binding = 1,
                .resource = .{ .buffer = .{ .buffer = jb, .offset = 0, .size = jsz } },
            });
            try key_parts.append(self.allocator, frame_res.bits(jb));
            try key_parts.append(self.allocator, jsz);
        }
        for (bindings) |b| {
            if (b.group != 1) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn resolveCustomGroup2Lit(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        base_frame_entries: []const gpu.BindGroupEntry,
        base_frame_key: u64,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 2, false, .forward);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{ 0x6d12, bindings_hash, base_frame_key });
        try entries.appendSlice(self.allocator, base_frame_entries);
        for (bindings) |b| {
            if (b.group != 2) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn resolveCustomGroup3Lit(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 3, false, .forward);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{ 0x6d13, bindings_hash, frame_res.bits(self.draw_fs.buffer.?) });
        try entries.append(self.allocator, .{
            .binding = 0,
            .resource = .{ .buffer = .{ .buffer = self.draw_fs.buffer.?, .offset = 0, .size = @sizeOf(layout.PbrFragUniforms) } },
        });
        for (bindings) |b| {
            if (b.group != 3) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn resolveCustomGroup1Shadow(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        _: u32,
        is_skinned: bool,
        jbuf: ?gpu.BufferHandle,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 1, is_skinned, .shadow_pass);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        const u_size: u64 = if (is_skinned) 80 else 64;
        try key_parts.appendSlice(self.allocator, &.{ 0x6d21, bindings_hash, @intFromBool(is_skinned), frame_res.bits(self.shadow_vs.buffer.?) });
        try entries.append(self.allocator, .{
            .binding = 0,
            .resource = .{ .buffer = .{ .buffer = self.shadow_vs.buffer.?, .offset = 0, .size = u_size } },
        });
        if (is_skinned) {
            const jb = jbuf.?;
            const jsz = self.joint_palette_capacity * @sizeOf([16]f32);
            try entries.append(self.allocator, .{
                .binding = 1,
                .resource = .{ .buffer = .{ .buffer = jb, .offset = 0, .size = jsz } },
            });
            try key_parts.append(self.allocator, frame_res.bits(jb));
            try key_parts.append(self.allocator, jsz);
        }
        for (bindings) |b| {
            if (b.group != 1) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn resolveCustomGroup2Shadow(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        _: u32,
        base_view: gpu.TextureViewHandle,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 2, false, .shadow_pass);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{ 0x6d22, bindings_hash, frame_res.bits(base_view) });
        try entries.appendSlice(self.allocator, &.{
            .{ .binding = 0, .resource = .{ .texture_view = base_view } },
            .{ .binding = 32, .resource = .{ .sampler = g.material } },
        });
        for (bindings) |b| {
            if (b.group != 2) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn resolveCustomGroup3Shadow(
        self: *PbrRenderer,
        g: *Gpu,
        groups: *frame_res.GroupCache,
        store: *const graphics.textures.TextureStore,
        bindings_hash: u64,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
        _: u32,
    ) !gpu.BindGroupHandle {
        const bgl = try g.getOrCreateCustomGroupLayout(bindings_hash, bindings, 3, false, .shadow_pass);
        var entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
        defer entries.deinit(self.allocator);
        var key_parts: std.ArrayList(u64) = .empty;
        defer key_parts.deinit(self.allocator);
        try key_parts.appendSlice(self.allocator, &.{ 0x6d23, bindings_hash, frame_res.bits(self.mask_params.buffer.?) });
        try entries.append(self.allocator, .{
            .binding = 0,
            .resource = .{ .buffer = .{ .buffer = self.mask_params.buffer.?, .offset = 0, .size = @sizeOf(layout.ShadowMaskParams) } },
        });
        for (bindings) |b| {
            if (b.group != 3) continue;
            try self.appendCustomBindingEntry(g, store, b, resources, 64, &entries, &key_parts);
        }
        return groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = entries.items });
    }

    fn collectRetiredCustomPipelines(self: *PbrRenderer, g: *Gpu, completed_serial: u64) void {
        var i: usize = 0;
        while (i < self.custom_retirement_queue.pending.items.len) {
            const item = self.custom_retirement_queue.pending.items[i];
            if (item.last_used_serial <= completed_serial) {
                _ = self.custom_retirement_queue.pending.swapRemove(i);
                g.destroyCustomPipeline(item.item);
            } else {
                i += 1;
            }
        }
        // Also advance PipelineCache retirement queue (handles tracked as u64 in cache).
        const Collector = struct {
            threadlocal var gpu_ptr: ?*Gpu = null;
            fn destroy(raw_handle: u64) void {
                if (gpu_ptr) |gp| {
                    const handle: gpu.RenderPipelineHandle = @bitCast(raw_handle);
                    gp.destroyCustomPipeline(handle);
                }
            }
        };
        Collector.gpu_ptr = g;
        defer Collector.gpu_ptr = null;
        self.pipeline_cache.collectRetired(completed_serial, Collector.destroy);
    }

    fn getOrCompileCachedErrorPipeline(self: *PbrRenderer, g: *Gpu, req: CustomPipelineRequest, flags_byte: u8) !gpu.RenderPipelineHandle {
        var eh = std.hash.Wyhash.init(0xE4404C0DE);
        eh.update(&.{flags_byte});
        eh.update(std.mem.asBytes(&req.bindings_hash));
        const err_key = eh.final();
        if (self.custom_error_pipelines.get(err_key)) |cached| return cached;
        const compiled = try g.compileCustomErrorPipeline(
            req.reuse_depth,
            req.is_skinned,
            req.transport,
            req.motion_vectors,
            req.bindings_hash,
            req.bindings,
        );
        try self.custom_error_pipelines.put(self.allocator, err_key, compiled);
        return compiled;
    }

    fn clearPendingDescriptors(self: *PbrRenderer) void {
        var it = self.pending_descriptors.valueIterator();
        while (it.next()) |owned| {
            owned.deinit(self.allocator);
        }
        self.pending_descriptors.clearRetainingCapacity();
    }

    fn publishCompiledCustomPipeline(self: *PbrRenderer, pipe_key: u64, slot_key: u64, compiled: gpu.RenderPipelineHandle) !void {
        if (self.custom_last_valid.get(slot_key)) |old_valid| {
            try self.custom_retirement_queue.retire(old_valid, self.submission_serial + 1);
            self.pipeline_cache.forgetHandle(@bitCast(old_valid));
            // Preserve PR #33's fresh-iterator removal loop for custom_pipelines invalidation.
            while (true) {
                var iterator = self.custom_pipelines.iterator();
                var victim: ?u64 = null;
                while (iterator.next()) |cache_entry| {
                    if (cache_entry.value_ptr.*.eql(old_valid)) {
                        victim = cache_entry.key_ptr.*;
                        break;
                    }
                }
                const key = victim orelse break;
                _ = self.custom_pipelines.remove(key);
            }
        }
        try self.custom_last_valid.put(self.allocator, slot_key, compiled);
        try self.custom_pipelines.put(self.allocator, pipe_key, compiled);
    }

    fn resolveCustomPipeline(self: *PbrRenderer, g: *Gpu, req: CustomPipelineRequest) !?gpu.RenderPipelineHandle {
        const flags_byte: u8 =
            (@as(u8, @intFromBool(req.double_sided_fallback)) << 0) |
            (@as(u8, @intFromBool(req.blend_fallback)) << 1) |
            (@as(u8, @intFromBool(req.reuse_depth)) << 2) |
            (@as(u8, @intFromBool(req.motion_vectors)) << 3) |
            (@as(u8, @intFromBool(req.is_skinned)) << 4) |
            (@as(u8, @intFromBool(req.transport)) << 5) |
            (@as(u8, @intFromBool(req.fs_wgsl != null)) << 6) |
            (@as(u8, @intFromBool(req.instanced)) << 7);
        var slot_hasher = std.hash.Wyhash.init(0x5107CAFE);
        slot_hasher.update(std.mem.asBytes(&req.material_type_id));
        slot_hasher.update(&.{flags_byte});
        slot_hasher.update(std.mem.asBytes(&@backingInt(req.pass_kind)));
        slot_hasher.update(std.mem.asBytes(&req.bindings_hash));
        const slot_key = slot_hasher.final();

        var hasher = std.hash.Wyhash.init(0xC0570110);
        hasher.update(std.mem.asBytes(&req.material_type_id));
        hasher.update(std.mem.asBytes(&req.spec_key_hash));
        hasher.update(&.{flags_byte});
        hasher.update(std.mem.asBytes(&@backingInt(req.pass_kind)));
        hasher.update(std.mem.asBytes(&req.bindings_hash));
        const pipe_key = hasher.final();

        if (self.custom_pipelines.get(pipe_key)) |cached| return cached;

        if (self.pending_descriptors.getPtr(pipe_key)) |existing| {
            const replacement = try OwnedCustomPipelineRequest.clone(self.allocator, req, slot_key);
            existing.deinit(self.allocator);
            existing.* = replacement;
        } else {
            var owned_req = try OwnedCustomPipelineRequest.clone(self.allocator, req, slot_key);
            errdefer owned_req.deinit(self.allocator);
            try self.pending_descriptors.put(self.allocator, pipe_key, owned_req);
        }

        // Track specialization request in PipelineCache.
        const cache_key = pipeline_cache.PipelineCacheKey{
            .kind = .render_3d,
            .spec_hash = pipe_key,
            .shader_id = req.material_type_id,
            .pass_kind = req.pass_kind,
        };
        _ = try self.pipeline_cache.request(cache_key, pipeline_cache.HIGH_PRIORITY);

        if (self.custom_compiles_this_frame >= self.custom_compile_budget) {
            if (self.custom_last_valid.get(slot_key)) |last_valid| return last_valid;
            if (req.pass_kind == .shadow_pass or req.pass_kind == .depth_prepass) return null;
            return try self.getOrCompileCachedErrorPipeline(g, req, flags_byte);
        }
        self.custom_compiles_this_frame += 1;

        const CompileCtx = struct {
            renderer: *PbrRenderer,
            g: *Gpu,
            pipe_key: u64,
            slot_key: u64,
            req: CustomPipelineRequest,
            result: ?gpu.RenderPipelineHandle = null,
            err: ?anyerror = null,

            fn compile(raw: *anyopaque, selected_key: pipeline_cache.PipelineCacheKey) anyerror!u64 {
                const ctx: *@This() = @ptrCast(@alignCast(raw));
                const pending_opt = ctx.renderer.pending_descriptors.get(selected_key.spec_hash);
                const target_req = if (pending_opt) |owned|
                    owned.req
                else if (selected_key.spec_hash == ctx.pipe_key)
                    ctx.req
                else
                    return error.MissingPipelineDescriptor;
                const target_slot_key = if (pending_opt) |owned|
                    owned.slot_key
                else if (selected_key.spec_hash == ctx.pipe_key)
                    ctx.slot_key
                else
                    return error.MissingPipelineDescriptor;
                const compiled = ctx.g.tryCompileCustomPipeline(.{
                    .vs_wgsl = target_req.vs_wgsl,
                    .fs_wgsl = target_req.fs_wgsl,
                    .vertex_entry = target_req.vertex_entry,
                    .fragment_entry = target_req.fragment_entry,
                    .bindings = target_req.bindings,
                    .bindings_hash = target_req.bindings_hash,
                    .pass_kind = target_req.pass_kind,
                    .pipeline_state = target_req.pipeline_state,
                    .double_sided_fallback = target_req.double_sided_fallback,
                    .blend_fallback = target_req.blend_fallback,
                    .reuse_depth = target_req.reuse_depth,
                    .is_skinned = target_req.is_skinned,
                    .transport = target_req.transport,
                    .motion_vectors = target_req.motion_vectors,
                    .instanced = target_req.instanced,
                }) catch |e| {
                    if (selected_key.spec_hash == ctx.pipe_key) {
                        ctx.err = e;
                    }
                    if (ctx.renderer.pending_descriptors.fetchRemove(selected_key.spec_hash)) |removed| {
                        var owned = removed.value;
                        owned.deinit(ctx.renderer.allocator);
                    }
                    return e;
                };
                if (ctx.renderer.pending_descriptors.fetchRemove(selected_key.spec_hash)) |removed| {
                    var owned = removed.value;
                    owned.deinit(ctx.renderer.allocator);
                }
                try ctx.renderer.publishCompiledCustomPipeline(selected_key.spec_hash, target_slot_key, compiled);
                if (selected_key.spec_hash == ctx.pipe_key) {
                    ctx.result = compiled;
                }
                return @bitCast(compiled);
            }
        };
        var compile_ctx = CompileCtx{ .renderer = self, .g = g, .pipe_key = pipe_key, .slot_key = slot_key, .req = req };
        try self.pipeline_cache.processQueue(1, &compile_ctx, CompileCtx.compile);

        if (compile_ctx.result) |compiled| {
            return compiled;
        } else {
            if (compile_ctx.err) |err| {
                std.log.warn("[pbr] custom pipeline compile failed: {s}", .{@errorName(err)});
                if (self.custom_last_valid.get(slot_key)) |last_valid| {
                    try self.custom_pipelines.put(self.allocator, pipe_key, last_valid);
                    return last_valid;
                }
                if (req.pass_kind == .shadow_pass or req.pass_kind == .depth_prepass) return null;
                const fallback = try self.getOrCompileCachedErrorPipeline(g, req, flags_byte);
                try self.custom_pipelines.put(self.allocator, pipe_key, fallback);
                return fallback;
            }
            if (self.custom_last_valid.get(slot_key)) |last_valid| return last_valid;
            if (req.pass_kind == .shadow_pass or req.pass_kind == .depth_prepass) return null;
            return try self.getOrCompileCachedErrorPipeline(g, req, flags_byte);
        }
    }

    fn syncShaderBuffers(self: *PbrRenderer, device: gpu.GpuDevice) !void {
        const reg = self.shader_buffer_registry orelse return;
        for (reg.slots.items, 0..) |*slot, idx| {
            const key: u32 = @intCast(idx);
            if (!slot.alive) {
                if (self.gpu_shader_buffers.fetchRemove(key)) |removed| {
                    device.destroyBuffer(removed.value.buffer);
                }
                continue;
            }
            const sb = &(slot.buffer orelse continue);
            const raw_bytes = sb.bytes();
            const needed_cap: u64 = std.mem.alignForward(u64, @max(@as(u64, raw_bytes.len), @max(@as(u64, sb.capacity_bytes), 16)), 4);

            var recreated = false;
            if (self.gpu_shader_buffers.getPtr(key)) |existing| {
                if (existing.generation != slot.generation or existing.usage != sb.usage or needed_cap > existing.capacity_bytes) {
                    device.destroyBuffer(existing.buffer);
                    _ = self.gpu_shader_buffers.remove(key);
                    recreated = true;
                }
            } else {
                recreated = true;
            }

            if (recreated) {
                const new_buf = try device.createBuffer(.{
                    .label = "shader buffer",
                    .size = needed_cap,
                    .usage = .{
                        .storage = true,
                        .copy_dst = true,
                        .copy_src = (sb.usage == .readback),
                    },
                });
                errdefer device.destroyBuffer(new_buf);
                try self.gpu_shader_buffers.put(self.allocator, key, .{
                    .buffer = new_buf,
                    .capacity_bytes = needed_cap,
                    .generation = slot.generation,
                    .usage = sb.usage,
                    .uploaded_revision = sb.revision,
                });
                if (raw_bytes.len > 0) {
                    try device.writeBuffer(new_buf, 0, raw_bytes);
                }
                _ = reg.markGpuUploaded(.{ .index = key, .generation = slot.generation }, sb.revision);
            } else {
                const existing = self.gpu_shader_buffers.getPtr(key).?;
                if (existing.uploaded_revision != sb.revision) {
                    if (raw_bytes.len > 0) {
                        if (sb.dirty_size > 0 and sb.dirty_offset + sb.dirty_size <= raw_bytes.len) {
                            const off = sb.dirty_offset & ~@as(usize, 3);
                            const end = std.mem.alignForward(usize, sb.dirty_offset + sb.dirty_size, 4);
                            if (end <= raw_bytes.len) {
                                try device.writeBuffer(existing.buffer, off, raw_bytes[off..end]);
                            } else {
                                try device.writeBuffer(existing.buffer, 0, raw_bytes);
                            }
                        } else {
                            try device.writeBuffer(existing.buffer, 0, raw_bytes);
                        }
                    }
                    existing.uploaded_revision = sb.revision;
                    _ = reg.markGpuUploaded(.{ .index = key, .generation = slot.generation }, sb.revision);
                }
            }
        }
    }

    fn executeQueuedComputeDispatches(self: *PbrRenderer, g: *Gpu, rec: *gpu.CommandRecorder, store: *const graphics.textures.TextureStore) !void {
        if (self.queued_compute_dispatches.items.len == 0) return;
        const groups = &self.groups.?;
        for (self.queued_compute_dispatches.items) |item| {
            if (item.dispatch.workgroups[0] == 0 or item.dispatch.workgroups[1] == 0 or item.dispatch.workgroups[2] == 0) continue;
            const cs_wgsl = item.pipeline.shader.compiled_cs_wgsl orelse continue;

            const bindings_hash = Gpu.hashBindings(item.pipeline.bindings);
            var kh = std.hash.Wyhash.init(0xC0097E01);
            kh.update(std.mem.asBytes(&item.pipeline.shader.shader.id));
            kh.update(std.mem.asBytes(&item.pipeline.shader.shader.revision));
            kh.update(item.pipeline.shader.entry_point);
            kh.update(std.mem.asBytes(&bindings_hash));
            for (item.pipeline.feature_flags) |flag| {
                kh.update(flag);
                kh.update(&.{0});
            }
            const pipe_key = kh.final();

            var max_group: u32 = 0;
            for (item.pipeline.bindings) |b| max_group = @max(max_group, b.group);
            for (item.resources) |r| max_group = @max(max_group, r.group);
            const group_count: usize = @min(@as(usize, max_group) + 1, 4);

            const cp: gpu.ComputePipelineHandle = if (self.compute_pipelines.get(pipe_key)) |cached| cached else blk: {
                var group_layouts: [4]gpu.BindGroupLayoutHandle = @splat(g.l_empty);
                for (0..group_count) |gi| {
                    const g_idx: u32 = @intCast(gi);
                    var bgl_entries: std.ArrayList(gpu.BindGroupLayoutEntry) = .empty;
                    defer bgl_entries.deinit(self.allocator);
                    for (item.pipeline.bindings) |b| {
                        if (b.group == g_idx) try bgl_entries.append(self.allocator, try Gpu.toComputeLayoutEntry(b));
                    }
                    if (bgl_entries.items.len > 0) {
                        var lh = std.hash.Wyhash.init(0xC009B610);
                        lh.update(std.mem.asBytes(&bindings_hash));
                        lh.update(std.mem.asBytes(&g_idx));
                        const lkey = lh.final();
                        group_layouts[gi] = if (self.compute_group_layouts.get(lkey)) |cached_bgl|
                            cached_bgl
                        else bgl_blk: {
                            const created = try g.newLayout(bgl_entries.items);
                            try self.compute_group_layouts.put(self.allocator, lkey, created);
                            break :bgl_blk created;
                        };
                    }
                }
                const pl_key = bindings_hash ^ (@as(u64, group_count) << 56);
                const pl = if (self.compute_pipeline_layouts.get(pl_key)) |cached_pl|
                    cached_pl
                else pl_blk: {
                    const created = try g.newPipelineLayout(group_layouts[0..group_count]);
                    try self.compute_pipeline_layouts.put(self.allocator, pl_key, created);
                    break :pl_blk created;
                };
                const cs_mod = try g.newShader(item.pipeline.name, cs_wgsl);
                defer g.destroyTemporaryShader(cs_mod);
                const entry = Gpu.resolveEntryPoint(cs_wgsl, item.pipeline.shader.entry_point);
                const created_cp = try g.newCompute(.{
                    .label = item.pipeline.name,
                    .layout = pl,
                    .shader = cs_mod,
                    .entry = entry,
                });
                try self.compute_pipelines.put(self.allocator, pipe_key, created_cp);
                break :blk created_cp;
            };

            try rec.beginComputePass(.{ .label = item.pipeline.name });
            try rec.setComputePipeline(cp);
            for (0..group_count) |gi| {
                const g_idx: u32 = @intCast(gi);
                var bg_entries: std.ArrayList(gpu.BindGroupEntry) = .empty;
                defer bg_entries.deinit(self.allocator);
                var bgl_entries: std.ArrayList(gpu.BindGroupLayoutEntry) = .empty;
                defer bgl_entries.deinit(self.allocator);
                var key_parts: std.ArrayList(u64) = .empty;
                defer key_parts.deinit(self.allocator);
                try key_parts.appendSlice(self.allocator, &.{ 0xC009B601, bindings_hash, g_idx });

                for (item.pipeline.bindings) |b| {
                    if (b.group != g_idx) continue;
                    try bgl_entries.append(self.allocator, try Gpu.toComputeLayoutEntry(b));
                    var matched: ?ComputeResourceBinding = null;
                    for (item.resources) |r| {
                        if (r.group == g_idx and r.binding == b.binding) {
                            matched = r;
                            break;
                        }
                    }
                    const res: gpu.BindResource = if (matched) |m| switch (m.resource) {
                        .shader_buffer => |sh| .{ .buffer = .{ .buffer = self.getGpuShaderBuffer(sh) orelse g.dummy_sbo } },
                        .gpu_buffer => |bh| .{ .buffer = .{ .buffer = bh } },
                        .texture_view => |vh| .{ .texture_view = vh },
                        .sampler => |sh| .{ .sampler = sh },
                        .sampled_texture => |tid| .{ .texture_view = customTexture(store, tid, b) orelse g.whiteView(b.texture_dimension) },
                        .storage_texture => |tid| .{ .texture_view = if (tid != 0) (if (store.get2d(tid)) |e| e.view else g.exposure.view) else g.exposure.view },
                        .sampler_id => |sid| .{ .sampler = try resolveCustomSampler(g, .{ .group = g_idx, .binding = b.binding, .kind = .sampler, .sampler_id = sid, .allow_fallback = true }) },
                        .uniform_bytes => |ub| if (ub.ubo_size > 0 and self.custom_ubo != null)
                            .{ .buffer = .{ .buffer = self.custom_ubo.?, .offset = ub.ubo_offset, .size = ub.ubo_size } }
                        else
                            .{ .buffer = .{ .buffer = g.dummy_ubo, .offset = 0, .size = @max(b.min_size, 16) } },
                    } else switch (b.kind) {
                        .uniform_buffer => .{ .buffer = .{ .buffer = g.dummy_ubo, .offset = 0, .size = @max(b.min_size, 16) } },
                        .sampled_texture => .{ .texture_view = g.whiteView(b.texture_dimension) },
                        .sampler => .{ .sampler = g.material },
                        .read_only_storage_buffer, .storage_buffer => .{ .buffer = .{ .buffer = g.dummy_sbo } },
                        .storage_texture => .{ .texture_view = g.exposure.view },
                    };
                    try key_parts.append(self.allocator, b.binding);
                    switch (res) {
                        .buffer => |buf| {
                            try key_parts.append(self.allocator, frame_res.bits(buf.buffer));
                            try key_parts.append(self.allocator, buf.offset);
                            try key_parts.append(self.allocator, buf.size);
                        },
                        .texture_view => |vh| try key_parts.append(self.allocator, frame_res.bits(vh)),
                        .sampler => |sh| try key_parts.append(self.allocator, frame_res.bits(sh)),
                    }
                    try bg_entries.append(self.allocator, .{ .binding = b.binding, .resource = res });
                }

                if (bg_entries.items.len == 0) {
                    try rec.setBindGroup(g_idx, g.empty_group, &.{});
                } else {
                    var lh = std.hash.Wyhash.init(0xC009B610);
                    lh.update(std.mem.asBytes(&bindings_hash));
                    lh.update(std.mem.asBytes(&g_idx));
                    const bgl = self.compute_group_layouts.get(lh.final()) orelse g.l_empty;
                    const bg = try groups.get(frame_res.key(key_parts.items), .{ .layout = bgl, .entries = bg_entries.items });
                    try rec.setBindGroup(g_idx, bg, &.{});
                }
            }
            try rec.dispatch(item.dispatch.workgroups[0], item.dispatch.workgroups[1], item.dispatch.workgroups[2]);
            try rec.endComputePass();
        }
    }

    /// The shadow/mask uniform buffers are written once per frame after recording, but the bind groups they live
    /// in must exist while recording: reserve generous capacity up front so the handles stay stable.
    fn shadow_group(self: *PbrRenderer) gpu.BindGroupHandle {
        return self.shadow_vs.group.?;
    }

    fn mask_group(self: *PbrRenderer) gpu.BindGroupHandle {
        return self.mask_params.group.?;
    }

    /// Bind group cache counters (entries, hit/creation rates, evictions, frames over budget).
    pub fn bindGroupStats(self: *const PbrRenderer) frame_res.CacheStats {
        return if (self.groups) |g| g.stats() else .{};
    }

    /// Routes GPU pass timings (available two to three frames after recording) to `sink`; null disables reporting.
    pub fn setTimingSink(self: *PbrRenderer, sink: ?gpu_timing.Sink) void {
        self.timing_sink = sink;
    }

    pub fn render(self: *PbrRenderer, input: *frame.FrameInput) !void {
        self.pruneInactiveViewRenderers();
        try self.reclaimIdlePrimary(input.device);
        // Release needs the device even when no view is active.
        self.device = input.device;
        return self.renderViews(input);
    }

    /// Returns the active view submitted first after `last_order`, so later cameras draw over earlier ones.
    fn nextSubmittedView(self: *PbrRenderer, last_order: u64) ?*PbrRenderer {
        var next: ?*PbrRenderer = if (self.frame_active and self.submission_order > last_order) self else null;
        for (self.view_renderers.items) |view_renderer| {
            if (!view_renderer.frame_active or view_renderer.submission_order <= last_order) continue;
            if (next == null or view_renderer.submission_order < next.?.submission_order) next = view_renderer;
        }
        return next;
    }

    fn renderAllViews(self: *PbrRenderer, input: *frame.FrameInput) !void {
        const origin = self.frame_data.viewport_origin;
        // A lone camera fills the target, unless its viewport is offset inside it.
        if (self.view_renderers.items.len == 0 and (input.output_viewport != null or (origin[0] == 0 and origin[1] == 0))) {
            self.rendering_view_renderer = self;
            defer self.rendering_view_renderer = null;
            return self.renderView(input);
        }
        defer self.rendering_view_renderer = null;
        var last_order: u64 = 0;
        while (self.nextSubmittedView(last_order)) |view_renderer| {
            last_order = view_renderer.submission_order;
            const viewport = if (input.output_viewport == null and
                view_renderer.frame_data.viewport_origin[0] == 0 and
                view_renderer.frame_data.viewport_origin[1] == 0)
                [2]u32{ input.target.width, input.target.height }
            else
                view_renderer.frame_data.viewport_size;
            if (viewport[0] == 0 or viewport[1] == 0) continue;
            self.rendering_view_renderer = view_renderer;
            var view_input = input.*;
            view_input.render_extent = viewport;
            view_input.output_viewport = .{
                .x = view_renderer.frame_data.viewport_origin[0],
                .y = view_renderer.frame_data.viewport_origin[1],
                .width = viewport[0],
                .height = viewport[1],
            };
            try view_renderer.renderView(&view_input);
            input.color_target_used = view_input.color_target_used;
            if (view_input.captured) |captured| input.captured = captured;
        }
    }

    fn renderView(self: *PbrRenderer, input: *frame.FrameInput) !void {
        defer {
            self.queued_draws.clearRetainingCapacity();
            self.shadow_casters.clearRetainingCapacity();
            self.clearQueuedComputeDispatches();
            self.frame_active = false;
        }
        self.rendered_this_frame = false;
        if (!self.frame_active) return;
        self.custom_compiles_this_frame = 0;
        const device = input.device;
        const g = try self.ensureGpu(device);
        self.pollSubmissionCompletions(device);
        self.collectRetiredCustomPipelines(g, self.completed_submission_serial);
        const rec = input.recorder;
        try self.prepareCustomUniformBuffer(device);
        try self.syncShaderBuffers(device);
        try self.executeQueuedComputeDispatches(g, rec, input.textures);
        const prism_frame = try self.beginPrismFrame(input);
        self.prism_resolved_camera = null;
        var graph_cursor: prism.gpu_passes.Cursor = if (self.prism_service) |service| service.extensions.gpu.begin() else .{ .execution = 0 };
        // Owns the access lists of `prism_graph`, so it is declared before the graph and outlives it.
        var prism_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer prism_arena.deinit();
        var prism_graph: ?prism.PassGraph = null;
        defer if (prism_graph) |*graph| graph.deinit();
        var graph_execution: ?prism.GraphExecution = null;
        defer if (graph_execution) |*execution| execution.deinit();

        // Timestamp spans are injected into the passes recorded below, then resolved for async readback.
        if (!self.timing_probed and self.timing_sink != null) {
            self.timing_probed = true;
            self.timing = gpu_timing.Timing.init(device);
        }
        const first_command = rec.commands.items.len;
        const frame_ns: u64 = if (std.math.isFinite(self.frame_data.dt) and self.frame_data.dt > 0) @intFromFloat(@as(f64, self.frame_data.dt) * 1e9) else 0;
        if (self.timing) |*t| t.beginFrame(self.timing_sink, frame_ns);
        errdefer self.invalidateRecordedFrame();
        // Stamp only after successful recording and uploads. See frame_result for submit failures.
        const render_extent = input.render_extent orelse .{ input.target.width, input.target.height };
        const tex_w = render_extent[0];
        const tex_h = render_extent[1];
        try self.ensureTargets(device, tex_w, tex_h);
        const pp = self.frame_data.post_process;
        const physical_cfg = pp.auto_exposure.physical;
        const pre_log2: f32 = if (physical_cfg.enabled and std.math.isFinite(physical_cfg.pre_exposure_stops))
            std.math.clamp(physical_cfg.pre_exposure_stops, -12.0, 12.0)
        else
            0.0;
        const pre_gain = @exp2(pre_log2);
        const unjittered_projection = self.frame_data.proj_matrix;
        const camera_view_proj = self.frame_data.view_proj;
        const projection_key = std.hash.Wyhash.hash(0, std.mem.asBytes(&unjittered_projection));
        var aa_mode = pp.anti_aliasing;
        var taa_enabled = false;
        if (prism_frame) |active| {
            const effective = try self.prism_service.?.resolveView(active.view_id);
            aa_mode = if (effective.anti_aliasing == .fxaa) .fxaa else .none;
            taa_enabled = effective.anti_aliasing == .taa;
        }
        if (taa_enabled) {
            try self.ensureTaaTargets(device, tex_w, tex_h);
            self.taa_idle_frames = 0;
            const active = prism_frame.?;
            const jitter = prism.coordinates.haltonJitter(active.epoch, tex_w, tex_h);
            self.frame_data.proj_matrix = prism.coordinates.applyProjectionJitter(self.frame_data.proj_matrix, jitter.ndc);
            self.frame_data.view_proj = math3d.Mat4.mul(.{ .m = self.frame_data.proj_matrix }, .{ .m = self.frame_data.view_matrix }).m;
            const view = self.prism_service.?.views.getView(active.view_id).?;
            const exposure_ratio = if (std.math.isFinite(self.taa_history_pre_gain) and self.taa_history_pre_gain > 0)
                pre_gain / self.taa_history_pre_gain
            else
                0.0;
            const exposure_changed = !std.math.isFinite(exposure_ratio) or exposure_ratio < 0.0625 or exposure_ratio > 16.0;
            const force_reset = !view.history_valid or self.previous_camera_key != self.frame_data.camera_key or exposure_changed;
            const temporal_state = try self.prism_service.?.history.updateView(
                active.view_id,
                tex_w,
                tex_h,
                self.frame_data.view_proj,
                self.frame_data.camera_position,
                self.frame_data.camera_forward,
                jitter.ndc,
                pre_gain,
                force_reset,
            );
            self.taa_prev_view_proj = temporal_state.prev_clip_from_world;
            self.taa_jitter_delta_uv = .{
                (jitter.ndc[0] - temporal_state.prev_jitter_ndc[0]) * 0.5,
                -(jitter.ndc[1] - temporal_state.prev_jitter_ndc[1]) * 0.5,
            };
            if (temporal_state.cut_detected) {
                self.taa_history_valid = false;
                self.motion_history_valid = false;
                self.taa_jitter_delta_uv = .{ 0, 0 };
            }
        } else {
            if (self.taa_color[0] != null) {
                self.taa_idle_frames +|= 1;
                if (self.taa_idle_frames >= 120) self.releaseTaaTargets(device);
            }
            self.taa_jitter_delta_uv = .{ 0, 0 };
            if (self.taa_was_enabled) self.taa_history_valid = false;
            self.taa_prev_view_proj = if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key)
                self.previous_view_proj
            else
                self.frame_data.view_proj;
        }
        self.taa_was_enabled = taa_enabled;
        self.groups.?.trim();
        self.ring.?.reset();
        self.vs_scratch.clearRetainingCapacity();
        self.fs_scratch.clearRetainingCapacity();
        self.shadow_scratch.clearRetainingCapacity();
        self.mask_scratch.clearRetainingCapacity();
        const ring = &self.ring.?;
        const groups = &self.groups.?;
        const depth_view = try self.ensureDepth(device, tex_w, tex_h);

        const hdr = self.hdr.?;
        const motion_blur_enabled = pp.motion_blur.enabled and self.motion_history_valid;
        const dof_enabled = pp.depth_of_field.enabled;
        if (motion_blur_enabled or dof_enabled) {
            try self.ensurePostTargets(device, tex_w, tex_h);
            self.postfx_idle_frames = 0;
        } else if (self.postfx_scratch[0] != null) {
            self.postfx_idle_frames +|= 1;
            if (self.postfx_idle_frames >= 120) self.releasePostTargets(device);
        }
        const prepass_ran = pp.ssao.enabled or pp.contact_shadows.enabled;
        // Screen-space transport needs the four-target lit pass and an adapter that can hold it.
        const st_cfg = pp.quality.screen_transport;
        const screen_requested = (st_cfg.ssr_strength > 0 or st_cfg.ssgi_strength > 0) and
            (!self.frame_data.fog.enabled or self.frame_data.fog.volumetric.enabled);
        if (!screen_requested) {
            self.screen_failed = false;
            if (self.screen) |*screen| {
                screen.history_valid = false;
                screen.pending_write = null;
                screen.pending_history_key = null;
            }
            self.screen_idle_frames +|= 1;
            if (self.screen_idle_frames >= 120 and self.screen != null) {
                self.groups.?.clear();
                self.destroyScreen(device);
            }
        } else self.screen_idle_frames = 0;
        if (self.screen_failure_size[0] != tex_w or self.screen_failure_size[1] != tex_h or self.screen_failure_half_resolution != st_cfg.half_resolution) self.screen_failed = false;
        self.screen_on = screen_requested and !self.screen_failed;
        if (self.screen_on) {
            if (!g.supportsScreenTransport()) {
                self.screen_failed = true;
                self.screen_on = false;
                std.debug.print("[pbr] screen transport needs {d} colour bytes per sample; using the legacy indirect lighting\n", .{Gpu.screen_color_bytes});
            } else if (self.ensureScreen(device, tex_w, tex_h, st_cfg.half_resolution, st_cfg.ssr_strength > 0.0)) |_| {
                _ = g.ensureScreen(ring.buffer) catch |err| {
                    self.screen_failed = true;
                    self.screen_on = false;
                    std.debug.print("[pbr] screen transport unavailable ({s}); using the legacy indirect lighting\n", .{@errorName(err)});
                };
            } else |err| {
                self.screen_failed = true;
                self.screen_on = false;
                std.debug.print("[pbr] screen transport unavailable ({s}); using the legacy indirect lighting\n", .{@errorName(err)});
            }
        }
        if (self.screen_failed) {
            self.screen_failure_size = .{ tex_w, tex_h };
            self.screen_failure_half_resolution = st_cfg.half_resolution;
            if (self.screen != null) {
                self.groups.?.clear();
                self.destroyScreen(device);
            }
        }
        const motion_needed = taa_enabled or pp.motion_blur.enabled or self.screen_on;
        try self.ensureMotionVectorTarget(device, tex_w, tex_h, motion_needed);
        const fog = self.frame_data.fog;
        const volumetric_active = fog.enabled and fog.volumetric.enabled and
            (fog.density > 0.0 or (!fog.volumetric.physical_scattering and fog.volumetric.scattering > 0.0));

        const dirs = self.frame_data.directional_lights;
        if (dirs.len > 1 and !self.warned_directional_limit) {
            std.log.warn("PBR supports one shadowed directional light; using the first of {d}", .{dirs.len});
            self.warned_directional_limit = true;
        } else if (dirs.len <= 1) {
            self.warned_directional_limit = false;
        }
        const sun_dir: [3]f32 = if (dirs.len > 0) .{ -dirs[0].direction[0], -dirs[0].direction[1], -dirs[0].direction[2] } else .{ 0.4, 0.8, 0.45 };
        const sun_col: [3]f32 = if (dirs.len > 0) dirs[0].color else .{ 1.0, 0.96, 0.90 };
        const sun_int: f32 = if (dirs.len > 0) dirs[0].illuminance_lux / 10_000.0 else 1.0;

        // 0. Rebuild the equirectangular IBL + SH9 when sun, sky or HDRI change.
        const sky_cfg = self.frame_data.sky;
        const hdri_ptr: usize = if (sky_cfg.hdri_pixels) |px| @intFromPtr(px.ptr) else 0;
        const hdri_hash = util.hdriSampleHash(sky_cfg.hdri_pixels);
        const dsun = @abs(sun_dir[0] - self.last_sun_dir[0]) + @abs(sun_dir[1] - self.last_sun_dir[1]) + @abs(sun_dir[2] - self.last_sun_dir[2]);
        const sun_moved_enough = (sky_cfg.kind == .procedural or sky_cfg.kind == .physical) and (dsun > 0.15 or !std.mem.eql(f32, &self.last_sun_col, &sun_col) or @abs(sun_int - self.last_sun_int) > 0.15);
        const analytic_sun = dirs.len > 0 and !pp.quality.sun_in_ibl_diffuse;
        const sky_changed = !self.ibl_initialized or
            self.last_analytic_sun != analytic_sun or
            self.last_hdri_width != sky_cfg.hdri_width or
            self.last_hdri_height != sky_cfg.hdri_height or
            sun_moved_enough or
            self.last_sky_kind != sky_cfg.kind or
            !std.mem.eql(f32, &self.last_sky_tint, &sky_cfg.sky_tint) or
            !std.mem.eql(f32, &self.last_horizon_tint, &sky_cfg.horizon_tint) or
            !std.mem.eql(f32, &self.last_ground_albedo, &sky_cfg.ground_albedo) or
            !std.mem.eql(f32, &self.last_solid_color, &sky_cfg.solid_color) or
            self.last_atmo_thick != sky_cfg.atmosphere_thickness or
            self.last_rayleigh_scale != sky_cfg.rayleigh_scale or
            self.last_mie_scale != sky_cfg.mie_scale or
            self.last_ozone_scale != sky_cfg.ozone_scale or
            self.last_observer_altitude != sky_cfg.observer_altitude_m or
            self.last_hdri_ev != sky_cfg.hdri_exposure_ev or
            hdri_ptr != self.last_hdri_ptr or
            hdri_hash != self.last_hdri_hash or
            (sky_cfg.kind == .hdri and self.last_hdri_rot != sky_cfg.hdri_rotation_rad) or
            self.last_sun_size != sky_cfg.sun_size or
            self.last_sun_disk != sky_cfg.sun_disk or
            self.last_hdri_sun_radius != sky_cfg.hdri_sun_radius_rad or
            (sky_cfg.kind == .hdri and sky_cfg.hdri_sun_radius_rad > 0 and dsun > 0.0001);
        if (sky_changed) {
            // The very first build is always synchronous: there is no previous environment to keep showing.
            const first_build = !self.ibl_initialized;
            const request = self.makeIblRequest(sun_dir, sun_col, sun_int, hdri_ptr, hdri_hash, analytic_sun) catch |err| {
                self.ibl_initialized = false;
                return err;
            };
            if (self.ibl_job != null) {
                if (self.pending_ibl_request) |*old_request| old_request.deinit(self.allocator);
                self.pending_ibl_request = request;
            } else {
                self.startIblJob(request) catch |err| {
                    var failed_request = request;
                    failed_request.deinit(self.allocator);
                    self.ibl_initialized = false;
                    return err;
                };
                if (first_build) try self.advanceIblJob(device, g, .unlimited);
            }
            self.last_sun_dir = sun_dir;
            self.last_sun_col = sun_col;
            self.last_sun_int = sun_int;
            self.last_sky_kind = sky_cfg.kind;
            self.last_sky_tint = sky_cfg.sky_tint;
            self.last_horizon_tint = sky_cfg.horizon_tint;
            self.last_ground_albedo = sky_cfg.ground_albedo;
            self.last_solid_color = sky_cfg.solid_color;
            self.last_atmo_thick = sky_cfg.atmosphere_thickness;
            self.last_rayleigh_scale = sky_cfg.rayleigh_scale;
            self.last_mie_scale = sky_cfg.mie_scale;
            self.last_ozone_scale = sky_cfg.ozone_scale;
            self.last_observer_altitude = sky_cfg.observer_altitude_m;
            self.last_hdri_ev = sky_cfg.hdri_exposure_ev;
            self.last_hdri_ptr = hdri_ptr;
            self.last_hdri_hash = hdri_hash;
            self.last_hdri_rot = sky_cfg.hdri_rotation_rad;
            self.last_sun_size = sky_cfg.sun_size;
            self.last_sun_disk = sky_cfg.sun_disk;
            self.last_hdri_sun_radius = sky_cfg.hdri_sun_radius_rad;
            self.last_analytic_sun = analytic_sun;
            self.last_hdri_width = sky_cfg.hdri_width;
            self.last_hdri_height = sky_cfg.hdri_height;
            self.ibl_initialized = true;
        }
        try self.advanceIblJob(device, g, pp.quality.ibl_rebuild_budget);

        // Uniform storage for the depth-only passes must exist while recording (bind groups are created up front).
        const shadow_slot = gpu_objects.slotSize(device, 80);
        const mask_slot = gpu_objects.slotSize(device, @sizeOf(layout.ShadowMaskParams));
        // Reserve for the passes that will really run (see `shadowDrawBudget`), not for every caster in every pass.
        const pt_count = @min(self.frame_data.point_lights.len, 256);
        const sp_count = @min(self.frame_data.spot_lights.len, 256);
        const splan = shadow_plan.plan(
            self.frame_data.point_lights[0..pt_count],
            self.frame_data.spot_lights[0..sp_count],
            self.frame_data.camera_position,
            .{ .prioritize = pp.quality.shadows.prioritize_local_lights, .adaptive = pp.quality.shadows.adaptive_atlas },
        );
        const budget_cascades: usize = if (dirs.len > 0 and dirs[0].shadows_enabled) @min(dirs[0].cascade_count, 4) else 0;
        const budget_sun_layers: u32 = if (dirs.len > 0) dirs[0].layers else pbr.ALL_LAYERS;
        const budget = self.shadowDrawBudget(budget_cascades, budget_sun_layers, &splan, pt_count, sp_count, pp.ssao.enabled or pp.contact_shadows.enabled);
        try self.ensureDrawBuffer(g, &self.shadow_vs, g.l_vs_shadow, 64, (budget.shadow + 16) * shadow_slot, "shadow vs uniforms");
        {
            self.joint_palette_scratch.clearRetainingCapacity();
            const total_joint_slots = self.queued_draws.items.len + self.shadow_caster_custom_data.items.len;
            try self.joint_palette_offsets.resize(self.allocator, total_joint_slots);
            for (self.queued_draws.items, 0..) |qm, qi| {
                if (qm.joint_matrices) |jm| {
                    if (jm.len > 0) {
                        self.joint_palette_offsets.items[qi] = @intCast(self.joint_palette_scratch.items.len);
                        try self.joint_palette_scratch.appendSlice(self.allocator, jm);
                        continue;
                    }
                }
                self.joint_palette_offsets.items[qi] = 0;
            }
            for (self.shadow_caster_custom_data.items, 0..) |scd, sci| {
                const slot_idx = self.queued_draws.items.len + sci;
                if (scd.joint_matrices) |jm| {
                    if (jm.len > 0) {
                        self.joint_palette_offsets.items[slot_idx] = @intCast(self.joint_palette_scratch.items.len);
                        try self.joint_palette_scratch.appendSlice(self.allocator, jm);
                        continue;
                    }
                }
                self.joint_palette_offsets.items[slot_idx] = 0;
            }
            try self.previous_joint_offsets.resize(self.allocator, self.queued_draws.items.len);
            @memset(self.previous_joint_offsets.items, .{ 0, 0 });
            if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key) {
                for (self.queued_draws.items, 0..) |draw, index| {
                    if (!draw.motion_history_valid) continue;
                    const joints = draw.joint_matrices orelse continue;
                    const range = self.joint_history.get(draw.entity_key) orelse continue;
                    if (range[1] == 0 or range[1] != joints.len) continue;
                    const start: usize = range[0];
                    const end = start + range[1];
                    if (end > self.joint_history_data.items.len) continue;
                    self.previous_joint_offsets.items[index] = .{ @intCast(self.joint_palette_scratch.items.len), range[1] };
                    try self.joint_palette_scratch.appendSlice(self.allocator, self.joint_history_data.items[start..end]);
                }
            }
            const need_joints = self.joint_palette_scratch.items.len;
            if (need_joints > 0) {
                if (self.joint_palette_buffer == null or self.joint_palette_capacity < need_joints) {
                    const new_cap = @max(need_joints * 2, 64);
                    const new_buf = try device.createBuffer(.{
                        .label = "pbr joint palette",
                        .size = new_cap * @sizeOf([16]f32),
                        .usage = .{ .storage = true, .copy_dst = true },
                    });
                    if (self.joint_palette_buffer) |old_buf| device.destroyBuffer(old_buf);
                    self.joint_palette_buffer = new_buf;
                    self.joint_palette_capacity = new_cap;
                }
                try device.writeBuffer(self.joint_palette_buffer.?, 0, std.mem.sliceAsBytes(self.joint_palette_scratch.items));
            }
        }
        try self.uploadMorphWeights(device);
        try self.ensureDrawBuffer(g, &self.mask_params, g.l_mask_params, @sizeOf(layout.ShadowMaskParams), (budget.mask + 16) * mask_slot, "shadow mask uniforms");

        if (prism_frame) |active| {
            // The RenderGraph of the extension lifecycle owns the built-in passes and their order (A07.2). A service
            // without an attached graph cannot record a frame, so the error is explicit instead of a silent fallback.
            const frame_graph = self.prism_service.?.extensions.passes orelse return error.PassGraphNotAttached;
            prism_graph = try buildPrismRecordedPassGraph(self.allocator, prism_arena.allocator(), frame_graph, self.screen_on, volumetric_active, pp.auto_exposure.enabled);
            graph_execution = try self.prism_service.?.beginGraphForViewAtEpoch(active.view_id, &prism_graph.?, active.epoch);
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Shadow", .before_opaque, null, null);

        // 1. Four-cascade directional shadow atlas (2x2 quadrants).
        var light_vps: [4]math3d.Mat4 = @splat(math3d.Mat4.identity());
        var cascade_splits: [4]f32 = .{ 10.0, 23.0, 52.0, 120.0 };
        var cascade_depth_ranges: [4]f32 = .{ 80.0, 100.0, 140.0, 220.0 };
        var cascade_texel_world: [4]f32 = @splat(0.0);
        var cascade_overlap: f32 = 0.18;
        var shadows_enabled: f32 = 0.0;
        var cascade_count: f32 = 0.0;
        var shadow_bias: f32 = 0.005;
        var normal_offset_texels: f32 = 0.0;
        const sun_layers: u32 = if (dirs.len > 0) dirs[0].layers else pbr.ALL_LAYERS;
        const shadow_q = pp.quality.shadows;
        if (dirs.len > 0 and dirs[0].shadows_enabled) {
            const dl = dirs[0];
            shadows_enabled = 1.0;
            shadow_bias = dl.shadow_depth_bias;
            if (shadow_q.normal_offset) normal_offset_texels = dl.shadow_normal_bias * 50.0;
            cascade_splits = dl.cascade_bounds;
            cascade_overlap = dl.overlap_proportion;
            const ldir = math3d.Vec3.normalize(.{ .x = dl.direction[0], .y = dl.direction[1], .z = dl.direction[2] });
            const cam_p = math3d.Vec3{ .x = self.frame_data.camera_position[0], .y = self.frame_data.camera_position[1], .z = self.frame_data.camera_position[2] };
            const cam_f = math3d.Vec3.normalize(.{ .x = self.frame_data.camera_forward[0], .y = self.frame_data.camera_forward[1], .z = self.frame_data.camera_forward[2] });
            const half_w: f32 = @floatFromInt(layout.SHADOW_W / 2);
            const half_h: f32 = @floatFromInt(layout.SHADOW_H / 2);
            var prev_b: f32 = dl.minimum_distance;
            const active_cascades: usize = @min(dl.cascade_count, 4);
            cascade_count = @floatFromInt(active_cascades);
            for (0..active_cascades) |ci| {
                const far_b = cascade_splits[ci];
                const fit = util.cascadeFit(unjittered_projection, prev_b, far_b, half_w);
                const center_d = fit.distance;
                const center = math3d.Vec3{ .x = cam_p.x + cam_f.x * center_d, .y = cam_p.y + cam_f.y * center_d, .z = cam_p.z + cam_f.z * center_d };
                const half_ext = fit.radius;
                const d_range = @max(2 * half_ext + 1, far_b * 2.5, 100.0);
                cascade_depth_ranges[ci] = d_range - 0.5;
                cascade_texel_world[ci] = 2.0 * half_ext / half_w;
                light_vps[ci] = util.computeCascadeMatrix(ldir, center, half_ext, half_w, d_range);
                // The next slice is sampled before the split during the transition.
                const start = if (ci == 0) 0 else cascade_splits[ci - 1];
                prev_b = @max(0, far_b - @max(0.5, (far_b - start) * std.math.clamp(cascade_overlap, 0.02, 0.4)));
            }

            // Cached cascades are reused only while the casters that reach them and their matrices are unchanged.
            const cache_on = shadow_q.static_cache;
            var cascade_miss: [4]bool = @splat(true);
            var any_miss = false;
            for (0..active_cascades) |ci| {
                if (cache_on) {
                    const key = self.shadowMapKey(light_vps[ci], sun_layers, &.{ @floatFromInt(ci), cascade_count });
                    cascade_miss[ci] = !self.dir_cascade_cache[ci].hit(key, true);
                } else {
                    self.dir_cascade_cache[ci].invalidate();
                    cascade_miss[ci] = true;
                }
                any_miss = any_miss or cascade_miss[ci];
            }
            for (active_cascades..4) |ci| self.dir_cascade_cache[ci].invalidate();
            if (any_miss) {
                // Without the cache every cascade is redrawn into a cleared atlas. With it, an atlas that already
                // holds valid content is kept and only the missed quadrants are reset and redrawn.
                const keep = cache_on and self.dir_atlas_valid;
                try rec.beginRenderPass(.{ .label = "shadow cascades", .depth = .{ .view = g.shadow_atlas.view, .depth_load = if (keep) .load else .clear } });
                try rec.setBindGroup(0, g.empty_group, &.{});
                for (0..active_cascades) |ci| {
                    if (!cascade_miss[ci]) continue;
                    const qx: u32 = @intCast((ci & 1) * (layout.SHADOW_W / 2));
                    const qy: u32 = @intCast((ci >> 1) * (layout.SHADOW_H / 2));
                    try rec.setViewport(@floatFromInt(qx), @floatFromInt(qy), half_w, half_h);
                    try rec.setScissor(qx, qy, layout.SHADOW_W / 2, layout.SHADOW_H / 2);
                    if (keep) {
                        try rec.setRenderPipeline(g.depth_clear);
                        try rec.draw(3, 1, 0, 0);
                    }
                    try self.drawShadowQueue(g, rec, input.textures, .light, light_vps[ci], sun_layers, shadow_slot, mask_slot);
                }
                try rec.endRenderPass();
            }
            self.dir_atlas_valid = cache_on;
        } else {
            for (&self.dir_cascade_cache) |*k| k.invalidate();
            self.dir_atlas_valid = false;
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Local Shadows", .before_opaque, null, null);

        // 1.2 Local shadow atlas (4x4 tiles) + clustered forward+ light/probe buffers.
        const cl_lights = self.cluster_lights;
        cl_lights.* = .{};
        cl_lights.gi = self.frame_data.dynamic_gi;
        const local_sh = self.local_shadow;
        local_sh.* = .{};
        const next_tile: u32 = splan.tile_count;
        var tile_layers: [shadow_plan.MAX_TILES]u32 = @splat(pbr.ALL_LAYERS);
        const atlas_f: f32 = @floatFromInt(shadow_plan.ATLAS);
        for (0..next_tile) |t| {
            const r = splan.tiles[t];
            local_sh.atlas_rect[t] = .{
                @as(f32, @floatFromInt(r.x)) / atlas_f,
                @as(f32, @floatFromInt(r.y)) / atlas_f,
                @as(f32, @floatFromInt(r.size)) / atlas_f,
                @as(f32, @floatFromInt(r.size)) / atlas_f,
            };
        }

        for (0..pt_count) |i| {
            const pl = self.frame_data.point_lights[i];
            const sc = pl.intensity_lumens / 100.0;
            var tile_id: f32 = -1.0;
            const asg = splan.point[i];
            if (asg.first_tile >= 0) {
                const first: usize = @intCast(asg.first_tile);
                tile_id = @floatFromInt(first);
                const cube_dirs = [6]math3d.Vec3{
                    .{ .x = 1, .y = 0, .z = 0 }, .{ .x = -1, .y = 0, .z = 0 },
                    .{ .x = 0, .y = 1, .z = 0 }, .{ .x = 0, .y = -1, .z = 0 },
                    .{ .x = 0, .y = 0, .z = 1 }, .{ .x = 0, .y = 0, .z = -1 },
                };
                const ups = [6]math3d.Vec3{
                    .{ .x = 0, .y = 1, .z = 0 },  .{ .x = 0, .y = 1, .z = 0 },
                    .{ .x = 0, .y = 0, .z = -1 }, .{ .x = 0, .y = 0, .z = 1 },
                    .{ .x = 0, .y = 1, .z = 0 },  .{ .x = 0, .y = 1, .z = 0 },
                };
                // Slightly >90 deg FOV (92 deg) gives an 8-texel overlap margin that removes 45-degree cubemap seams.
                const p_proj = util.perspectiveMat(std.math.pi * 0.512, 1.0, 0.1, @max(pl.range, 1.0));
                const eye = math3d.Vec3{ .x = pl.position[0], .y = pl.position[1], .z = pl.position[2] };
                for (0..6) |f| {
                    const tgt = math3d.Vec3{ .x = eye.x + cube_dirs[f].x, .y = eye.y + cube_dirs[f].y, .z = eye.z + cube_dirs[f].z };
                    local_sh.shadow_vp[first + f] = math3d.Mat4.mul(p_proj, math3d.Mat4.lookAt(eye, tgt, ups[f])).m;
                    tile_layers[first + f] = pl.layers;
                    local_sh.info[first + f] = .{ @tan(std.math.pi * 0.256), 0.1, @max(pl.range, 1.0), 0 };
                }
            }
            cl_lights.points[i] = .{
                .pos_range = .{ pl.position[0], pl.position[1], pl.position[2], pl.range },
                .col_radius = .{ pl.color[0] * sc, pl.color[1] * sc, pl.color[2] * sc, tile_id },
                .shadow_params = .{ pl.radius, @floatFromInt(pl.layers & pbr.ALL_LAYERS), pl.specular_scale, pl.shadow_depth_bias },
            };
        }

        for (0..sp_count) |i| {
            const sl = self.frame_data.spot_lights[i];
            const sc = sl.intensity_lumens / 100.0;
            var tile_id: f32 = -1.0;
            const asg = splan.spot[i];
            if (asg.first_tile >= 0) {
                const tile: usize = @intCast(asg.first_tile);
                tile_id = @floatFromInt(tile);
                const eye = math3d.Vec3{ .x = sl.position[0], .y = sl.position[1], .z = sl.position[2] };
                const dir = math3d.Vec3.normalize(.{ .x = sl.direction[0], .y = sl.direction[1], .z = sl.direction[2] });
                const up = math3d.Vec3{ .x = 0, .y = if (@abs(dir.y) > 0.95) 0.0 else 1.0, .z = if (@abs(dir.y) > 0.95) 1.0 else 0.0 };
                const tgt = math3d.Vec3{ .x = eye.x + dir.x, .y = eye.y + dir.y, .z = eye.z + dir.z };
                const spot_fov = std.math.clamp(sl.outer_angle_rad * 2.0, 0.2, std.math.pi * 0.9);
                const s_proj = util.perspectiveMat(spot_fov, 1.0, 0.1, @max(sl.range, 1.0));
                local_sh.shadow_vp[tile] = math3d.Mat4.mul(s_proj, math3d.Mat4.lookAt(eye, tgt, up)).m;
                tile_layers[tile] = sl.layers;
                local_sh.info[tile] = .{ @tan(spot_fov * 0.5), 0.1, @max(sl.range, 1.0), 0 };
            }
            cl_lights.spots[i] = .{
                .pos_range = .{ sl.position[0], sl.position[1], sl.position[2], sl.range },
                .dir_cos_inner = .{ sl.direction[0], sl.direction[1], sl.direction[2], @cos(sl.inner_angle_rad) },
                .col_cos_outer = .{ sl.color[0] * sc, sl.color[1] * sc, sl.color[2] * sc, @cos(sl.outer_angle_rad) },
                .shadow_params = .{ tile_id, sl.shadow_depth_bias, sl.radius, @floatFromInt(sl.layers & pbr.ALL_LAYERS) },
            };
        }

        const rc_count = @min(self.frame_data.rect_lights.len, 64);
        for (0..rc_count) |i| {
            const rl = self.frame_data.rect_lights[i];
            const sc = rl.intensity_lumens / 100.0;
            cl_lights.rects[i] = .{
                .pos_range = .{ rl.position[0], rl.position[1], rl.position[2], rl.range },
                .dir_two = .{ rl.direction[0], rl.direction[1], rl.direction[2], if (rl.two_sided) 1.0 else 0.0 },
                .right_hx = .{ rl.right[0], rl.right[1], rl.right[2], rl.half_extents[0] },
                .up_hy = .{ rl.up[0], rl.up[1], rl.up[2], rl.half_extents[1] },
                .col_pad = .{ rl.color[0] * sc, rl.color[1] * sc, rl.color[2] * sc, @floatFromInt(rl.layers & pbr.ALL_LAYERS) },
            };
        }

        const pr_count = @min(self.frame_data.reflection_probes.len, 32);
        var probe_view: gpu.TextureViewHandle = g.env_prefilter.view;
        var authored_probe: ?usize = null;
        var best_probe_score: f32 = -1;
        var previous_probe: ?usize = null;
        var previous_probe_score: f32 = -1;
        for (self.frame_data.reflection_probes[0..pr_count], 0..) |pr, i| {
            if (pr.environment_texture == 0 or !std.math.isFinite(pr.intensity) or pr.intensity <= 0) continue;
            const entry = input.textures.get2d(pr.environment_texture) orelse continue;
            const cam = self.frame_data.camera_position;
            const dx = cam[0] - pr.position[0];
            const dy = cam[1] - pr.position[1];
            const dz = cam[2] - pr.position[2];
            const score = @max(pr.intensity, 0) / (1 + dx * dx + dy * dy + dz * dz);
            if (pr.environment_texture == self.previous_probe_texture and score > previous_probe_score) {
                previous_probe = i;
                previous_probe_score = score;
            }
            if (score > best_probe_score) {
                best_probe_score = score;
                authored_probe = i;
                probe_view = entry.view;
            }
        }
        if (previous_probe) |i| {
            if (best_probe_score < previous_probe_score * 1.15) {
                authored_probe = i;
                probe_view = input.textures.get2d(self.frame_data.reflection_probes[i].environment_texture).?.view;
            }
        }
        self.previous_probe_texture = if (authored_probe) |i| self.frame_data.reflection_probes[i].environment_texture else 0;
        for (0..pr_count) |i| {
            const pr = self.frame_data.reflection_probes[i];
            const available_mips = if (input.textures.get2d(pr.environment_texture)) |entry| @max(entry.mip_levels, 1) else 1;
            cl_lights.probes[i] = .{
                .pos_int = .{ pr.position[0], pr.position[1], pr.position[2], pr.intensity },
                .half_blend = .{ pr.half_extents[0], pr.half_extents[1], pr.half_extents[2], pr.blend_distance },
                .sky_box = .{ pr.sky_tint[0], pr.sky_tint[1], pr.sky_tint[2], if (pr.box_projection) 1.0 else 0.0 },
                .ground_pad = .{ pr.ground_tint[0], pr.ground_tint[1], pr.ground_tint[2], pr.diffuse_scale },
                .environment_info = .{ if (authored_probe != null and authored_probe.? == i) 1 else 0, @floatFromInt(std.math.clamp(pr.environment_mips, 1, @min(available_mips, 16)) - 1), 0, 0 },
            };
        }

        // Per-tile cache: a tile is redrawn only when a caster that reaches it, its matrix or its rect changed.
        var tile_miss: [shadow_plan.MAX_TILES]bool = @splat(true);
        var any_tile_miss = false;
        for (0..next_tile) |tidx| {
            if (shadow_q.static_cache) {
                const key = self.shadowMapKey(.{ .m = local_sh.shadow_vp[tidx] }, tile_layers[tidx], &local_sh.atlas_rect[tidx]);
                tile_miss[tidx] = !self.local_tile_cache[tidx].hit(key, true);
            } else {
                self.local_tile_cache[tidx].invalidate();
                tile_miss[tidx] = true;
            }
            any_tile_miss = any_tile_miss or tile_miss[tidx];
        }
        for (next_tile..shadow_plan.MAX_TILES) |tidx| self.local_tile_cache[tidx].invalidate();
        if (splan.tile_count > 0) {}
        if (any_tile_miss) {
            const keep = shadow_q.static_cache and self.local_atlas_valid;
            try rec.beginRenderPass(.{ .label = "local shadow atlas", .depth = .{ .view = g.local_shadow.view, .depth_load = if (keep) .load else .clear } });
            try rec.setBindGroup(0, g.empty_group, &.{});
            for (0..next_tile) |tidx| {
                if (!tile_miss[tidx]) continue;
                const tr = splan.tiles[tidx];
                try rec.setViewport(@floatFromInt(tr.x), @floatFromInt(tr.y), @floatFromInt(tr.size), @floatFromInt(tr.size));
                try rec.setScissor(tr.x, tr.y, tr.size, tr.size);
                if (keep) {
                    try rec.setRenderPipeline(g.depth_clear);
                    try rec.draw(3, 1, 0, 0);
                }
                try self.drawShadowQueue(g, rec, input.textures, .light, .{ .m = local_sh.shadow_vp[tidx] }, tile_layers[tidx], shadow_slot, mask_slot);
            }
            try rec.endRenderPass();
        }
        self.local_atlas_valid = shadow_q.static_cache and next_tile > 0;

        // Near/far come from the active camera's projection, so the depth slicing matches what is rendered.
        const cluster_range = cluster.depthProjection(self.frame_data.proj_matrix) orelse cluster.NearFar{ .near = 0.1, .far = 200.0 };
        // Compute clustering is attempted by the GPU test. The lit pass keeps the CPU grid and names that fallback.
        self.cluster_path = cluster_compute.path_cpu_fallback;
        const built_clusters = try cluster.buildClustersInto(
            &self.cluster_scratch,
            self.allocator,
            self.frame_data.view_matrix,
            self.frame_data.proj_matrix,
            cluster_range.near,
            cluster_range.far,
            self.frame_data.point_lights[0..pt_count],
            self.frame_data.spot_lights[0..sp_count],
            self.frame_data.rect_lights[0..rc_count],
        );
        if (built_clusters.dropped_refs != self.last_cluster_drops) {
            self.last_cluster_drops = built_clusters.dropped_refs;
            if (built_clusters.dropped_refs > 0) std.debug.print("[pbr] cluster light references dropped: {d}\n", .{built_clusters.dropped_refs});
        }

        // Helios GPU GI keeps the probe grid resident on the GPU, so the CPU upload must not overwrite it.
        const gi_input = self.frame_data.gpu_gi;
        const gi_requested = gi_input.enabled and cl_lights.gi.origin_enabled[3] > 0;
        if (!gi_requested) {
            self.gi.valid = false;
            self.gi.failed = false;
        }
        var gi_active = gi_requested and !self.gi.failed;
        if (gi_active) {
            self.gi.prepare(g, self.ring.?.buffer, gi_input) catch |err| {
                self.gi.failed = true;
                self.gi.valid = false;
                gi_active = false;
                std.debug.print("[pbr] GPU GI unavailable ({s}); using the CPU grid or the IBL fallback\n", .{@errorName(err)});
            };
        }
        const preserve_gi_grid = gi_active and self.gi.valid and self.gi.grid_epoch != null and self.gi.grid_epoch.? == gi_input.grid_epoch;
        if (gi_active and !preserve_gi_grid) cl_lights.gi.probes = @splat(.{});

        // Light/cluster/shadow buffers are persistent storage buffers rewritten every frame.
        {
            // Only overwrite the light prefix when the probe cache is GPU-resident.
            const lights_bytes = std.mem.asBytes(cl_lights)[0..if (preserve_gi_grid) @offsetOf(layout.ClusterLightsBuffer, "gi") else @sizeOf(layout.ClusterLightsBuffer)];
            const grid_bytes = std.mem.sliceAsBytes(built_clusters.entries);
            const idx_raw = std.mem.sliceAsBytes(built_clusters.indices);
            const idx_bytes = idx_raw[0..@min(idx_raw.len, 65536 * 4)];
            try device.writeBuffer(g.cluster_lights, 0, lights_bytes);
            if (grid_bytes.len > 0) try device.writeBuffer(g.cluster_grid, 0, grid_bytes);
            if (idx_bytes.len > 0) try device.writeBuffer(g.cluster_indices, 0, idx_bytes);
            try device.writeBuffer(g.local_shadow_buf, 0, std.mem.asBytes(local_sh));
        }

        if (gi_active) {
            const params = self.giParams(cl_lights, pt_count, sun_dir, sun_col);
            const gi_mark = rec.mark();
            self.gi.dispatch(&self.groups.?, &self.ring.?, rec, g.cluster_lights, @offsetOf(layout.ClusterLightsBuffer, "gi"), gi_input, params) catch |err| {
                // GPU GI is optional: drop its half-recorded commands, stop using it, and fall back to the CPU grid
                // the frame already carries (the probes this frame zeroed or preserved are rewritten from it).
                rec.rollbackTo(gi_mark);
                self.gi.failed = true;
                self.gi.valid = false;
                std.debug.print("[pbr] GPU GI dispatch failed ({s}); using the CPU grid or the IBL fallback\n", .{@errorName(err)});
                cl_lights.gi = self.frame_data.dynamic_gi;
                try device.writeBuffer(g.cluster_lights, @offsetOf(layout.ClusterLightsBuffer, "gi"), std.mem.asBytes(&cl_lights.gi));
            };
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Dynamic GI", .before_opaque, null, null);
        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "SSAO", .before_opaque, null, null);

        // 1.5 Depth prepass + SSAO + contact shadows + bilateral blur.
        const reuse_depth = prepass_ran and pp.quality.reuse_depth_prepass;
        const ssao_t = self.ssao.?;
        const blur_t = self.ssao_blur.?;
        if (prepass_ran) {
            try rec.beginRenderPass(.{ .label = "depth prepass", .depth = .{ .view = depth_view } });
            try rec.setBindGroup(0, g.empty_group, &.{});
            try rec.setViewport(0, 0, @floatFromInt(tex_w), @floatFromInt(tex_h));
            try self.drawShadowQueue(g, rec, input.textures, .depth_prepass, math3d.Mat4.identity(), pbr.ALL_LAYERS, shadow_slot, mask_slot);
            try rec.endRenderPass();

            const vw = self.frame_data.view_matrix;
            const sd_w = if (dirs.len > 0) [3]f32{ -dirs[0].direction[0], -dirs[0].direction[1], -dirs[0].direction[2] } else [3]f32{ 0.4, 0.8, 0.45 };
            const sun_view = [3]f32{
                vw[0] * sd_w[0] + vw[4] * sd_w[1] + vw[8] * sd_w[2],
                vw[1] * sd_w[0] + vw[5] * sd_w[1] + vw[9] * sd_w[2],
                vw[2] * sd_w[0] + vw[6] * sd_w[1] + vw[10] * sd_w[2],
            };
            const ssao_u = layout.SsaoParams{
                .proj = self.frame_data.proj_matrix,
                .inv_proj = util.invertMat4(self.frame_data.proj_matrix),
                .params = .{ pp.ssao.radius, pp.ssao.bias, pp.ssao.intensity, if (pp.ssao.enabled) 1.0 else 0.0 },
                .sun_view_dir = .{ sun_view[0], sun_view[1], sun_view[2], pp.contact_shadows.length },
                .contact_params = .{ pp.contact_shadows.opacity, pp.contact_shadows.thickness, @floatFromInt(pp.contact_shadows.sample_count), if (pp.contact_shadows.enabled) 1.0 else 0.0 },
                .fade_range = .{ pp.contact_shadows.distance_fade * 0.5, pp.contact_shadows.distance_fade, 0, 0 },
                .ao_fade_range = .{ pp.ssao.fade_start, pp.ssao.fade_end, if (pp.ssao.horizon_based) 1.0 else 0.0, 0 },
            };
            const ssao_group = try groups.get(frame_res.key(&.{ 0x55a0, frame_res.bits(depth_view) }), .{ .layout = g.l_ssao, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = depth_view } },
                .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
            } });
            const ssao_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = ssao_t.view }, .load = .clear }};
            try rec.beginRenderPass(.{ .label = "ssao", .color_attachments = &ssao_attachments });
            try rec.setRenderPipeline(g.ssao);
            try rec.setBindGroup(0, ssao_group, &.{});
            try rec.setBindGroup(1, self.g_ssao, &.{try ring.pushValue(ssao_u)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();

            const blur_nf = cluster.perspectiveNearFar(self.frame_data.proj_matrix) orelse cluster.NearFar{ .near = 0.1, .far = 200.0 };
            const blur_u = layout.SsaoBlurParams{ .depth_range = .{ blur_nf.near, blur_nf.far, 0, 0 } };
            const blur_group = try groups.get(frame_res.key(&.{ 0x55a1, frame_res.bits(ssao_t.view), frame_res.bits(depth_view) }), .{ .layout = g.l_ssao_blur, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = ssao_t.view } },
                .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
                .{ .binding = 1, .resource = .{ .texture_view = depth_view } },
                .{ .binding = 33, .resource = .{ .sampler = g.nearest } },
            } });
            const blur_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = blur_t.view }, .load = .clear }};
            // The blur is also the bilateral upsample, so it writes full resolution.
            try rec.beginRenderPass(.{ .label = "ssao blur", .color_attachments = &blur_attachments });
            try rec.setRenderPipeline(g.ssao_blur);
            try rec.setBindGroup(0, blur_group, &.{});
            try rec.setBindGroup(1, self.g_blur, &.{try ring.pushValue(blur_u)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Sky", .before_opaque, null, if (prepass_ran) depth_view else null);

        // 2. Sky pass into the HDR target.
        {
            const sky = self.frame_data.sky;
            const sky_mode: f32 = switch (sky.kind) {
                .procedural => 0.0,
                .solid_color => 1.0,
                .physical => 2.0,
                .hdri => 3.0,
            };
            const sky_u = layout.SkyUniforms{
                .inv_view_proj = util.invertMat4(self.frame_data.view_proj),
                .sun_dir_size = .{ sun_dir[0], sun_dir[1], sun_dir[2], sky.sun_size },
                .sky_zenith_thick = .{ sky.sky_tint[0], sky.sky_tint[1], sky.sky_tint[2], sky.atmosphere_thickness },
                .sky_horizon_mode = .{ sky.horizon_tint[0], sky.horizon_tint[1], sky.horizon_tint[2], sky_mode },
                .ground_solid = .{
                    if (sky.kind == .solid_color) sky.solid_color[0] else sky.ground_albedo[0],
                    if (sky.kind == .solid_color) sky.solid_color[1] else sky.ground_albedo[1],
                    if (sky.kind == .solid_color) sky.solid_color[2] else sky.ground_albedo[2],
                    @floatFromInt(@backingInt(sky.sun_disk)),
                },
                .sun_col_intensity = .{ sun_col[0], sun_col[1], sun_col[2], if (sky.kind == .hdri) sky.hdri_exposure_ev else sun_int },
                .hdri_rotation = .{ if (sky.kind == .hdri) sky.hdri_rotation_rad / (2.0 * std.math.pi) else 0.0, pre_gain, 0, 0 },
            };
            const sky_view = if (sky.kind == .physical) g.env_prefilter.view else if (self.hdri_texture) |t| t.view else g.black.view;
            const sky_group = try groups.get(frame_res.key(&.{ 0x5b79, frame_res.bits(sky_view) }), .{ .layout = g.l_sky, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = sky_view } },
                .{ .binding = 32, .resource = .{ .sampler = g.ibl } },
            } });
            const sky_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = hdr.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } }};
            try rec.beginRenderPass(.{ .label = "sky", .color_attachments = &sky_attachments });
            try rec.setRenderPipeline(g.sky);
            try rec.setBindGroup(0, sky_group, &.{});
            try rec.setBindGroup(1, self.g_sky, &.{try ring.pushValue(sky_u)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Forward+", .before_opaque, hdr, if (prepass_ran) depth_view else null);
        try self.executePrismPoint(input, prism_frame, .before_opaque, hdr, null);

        // 3. PBR lit meshes into the HDR target.
        try self.litPass(input, g, hdr, depth_view, probe_view, reuse_depth, motion_needed, prism_frame, .{
            .light_vps = light_vps,
            .cascade_texel_world = cascade_texel_world,
            .cascade_splits = cascade_splits,
            .cascade_depth_ranges = cascade_depth_ranges,
            .cascade_overlap = cascade_overlap,
            .cascade_count = cascade_count,
            .shadows_enabled = shadows_enabled,
            .shadow_bias = shadow_bias,
            .normal_offset_texels = normal_offset_texels,
            .sun_layers = sun_layers,
            .pre_gain = pre_gain,
            .pr_count = pr_count,
            .z_scale = built_clusters.factors.z_scale,
            .z_bias = built_clusters.factors.z_bias,
            .volumetric_active = volumetric_active,
            .ssao_view = if (prepass_ran) blur_t.view else g.white.view,
        });

        try self.recordPrismPhase(input, prism_frame, .opaque_geometry, hdr, depth_view);

        // 3.2 Screen-space transport replaces indirect lighting with traced reflections / diffuse bounces.
        var scene = hdr;
        var volumetric_recorded = false;
        if (graph_execution) |*execution| {
            // The compiled schedule owns dispatch order for these two adjacent HDR scene transforms. Exposure
            // remains later in the frame, after temporal effects, because its histogram must see the final scene.
            while (execution.nextPassKind()) |kind| {
                if (kind == .auto_exposure) break;
                try self.advancePrismGraph(input, prism_frame, &graph_cursor, if (kind == .screen_transport) "Screen Transport" else "Volumetric", .after_opaque, scene, depth_view);
                switch (kind) {
                    .screen_transport => {
                        var context = ScreenTransportRecordContext{
                            .renderer = self,
                            .input = input,
                            .gpu = g,
                            .hdr = hdr,
                            .depth_view = depth_view,
                            .pre_gain = pre_gain,
                            .projection_key = projection_key,
                            .scene = &scene,
                        };
                        _ = try execution.dispatchNext(.{
                            .ctx = &context,
                            .record = recordScreenTransportPass,
                        });
                    },
                    .volumetric => {
                        var context = VolumetricRecordContext{
                            .renderer = self,
                            .input = input,
                            .gpu = g,
                            .scene = scene,
                            .depth_view = depth_view,
                            .vol_ctx = .{
                                .light_vps = light_vps,
                                .cascade_splits = cascade_splits,
                                .cascade_count = cascade_count,
                                .shadows_enabled = shadows_enabled,
                                .pre_gain = pre_gain,
                                .pt_count = pt_count,
                                .sp_count = sp_count,
                            },
                        };
                        _ = try execution.dispatchNext(.{
                            .ctx = &context,
                            .record = recordVolumetricPass,
                        });
                        volumetric_recorded = true;
                    },
                    else => return error.UnsupportedPbrGraphPass,
                }
            }
        } else {
            if (self.screen_on) {
                try self.screenResolve(input, g, hdr, depth_view, pre_gain, projection_key);
                scene = self.screen.?.composite;
            }
            if (volumetric_active) {
                try self.volumetricPass(input, g, scene, depth_view, .{
                    .light_vps = light_vps,
                    .cascade_splits = cascade_splits,
                    .cascade_count = cascade_count,
                    .shadows_enabled = shadows_enabled,
                    .pre_gain = pre_gain,
                    .pt_count = pt_count,
                    .sp_count = sp_count,
                });
                volumetric_recorded = true;
            }
        }
        if (!volumetric_recorded) {
            self.vol_history_valid = false;
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Screen Transport", .after_opaque, scene, depth_view);
        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Volumetric", .after_opaque, scene, depth_view);
        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Temporal Resolve", .after_opaque, scene, depth_view);
        try self.executePrismPoint(input, prism_frame, .after_opaque, scene, depth_view);

        if (taa_enabled) {
            const taa = try g.ensureTaa(ring.buffer);
            const read_idx: usize = self.taa_history_read;
            const write_idx: usize = 1 - read_idx;
            const history_color = self.taa_color[read_idx].?;
            const history_depth = self.taa_depth[read_idx].?;
            const resolved_color = self.taa_color[write_idx].?;
            const resolved_depth = self.taa_depth[write_idx].?;
            const resolve_group = try groups.get(frame_res.key(&.{
                0x7aa0,
                frame_res.bits(scene.view),
                frame_res.bits(history_color.view),
                frame_res.bits(self.motion_vectors.?.view),
                frame_res.bits(depth_view),
                frame_res.bits(history_depth.view),
            }), .{ .layout = taa.l_resolve, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = scene.view } },
                .{ .binding = 32, .resource = .{ .sampler = g.linear } },
                .{ .binding = 1, .resource = .{ .texture_view = history_color.view } },
                .{ .binding = 33, .resource = .{ .sampler = g.linear } },
                .{ .binding = 2, .resource = .{ .texture_view = self.motion_vectors.?.view } },
                .{ .binding = 34, .resource = .{ .sampler = g.nearest } },
                .{ .binding = 3, .resource = .{ .texture_view = depth_view } },
                .{ .binding = 4, .resource = .{ .texture_view = history_depth.view } },
            } });
            const exposure_ratio = if (std.math.isFinite(self.taa_history_pre_gain) and self.taa_history_pre_gain > 0)
                pre_gain / self.taa_history_pre_gain
            else
                1.0;
            const history_valid = self.taa_history_valid and self.motion_history_valid and std.math.isFinite(exposure_ratio) and exposure_ratio >= 0.0625 and exposure_ratio <= 16.0;
            const params = layout.TaaParams{ .dimensions_blend_history = .{
                @floatFromInt(tex_w),
                @floatFromInt(tex_h),
                0.1,
                if (history_valid) 1.0 else 0.0,
            }, .history_exposure = .{ if (history_valid) exposure_ratio else 1.0, 0, 0, 0 } };
            const attachments = [_]gpu.ColorAttachment{
                .{ .target = .{ .view = resolved_color.view }, .load = .clear },
                .{ .target = .{ .view = resolved_depth.view }, .load = .clear },
            };
            try rec.beginRenderPass(.{ .label = "taa resolve", .color_attachments = &attachments });
            try rec.setRenderPipeline(taa.resolve);
            try rec.setBindGroup(0, resolve_group, &.{});
            try rec.setBindGroup(1, taa.g_u_resolve, &.{try ring.pushValue(params)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
            self.taa_resolve_draw_count +%= 1;
            self.prism_resolved_camera = .{ .proj = unjittered_projection, .view_proj = camera_view_proj };
            scene = resolved_color;
            self.taa_pending_write = @intCast(write_idx);
            self.taa_pending_pre_gain = pre_gain;
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Motion Blur", .after_opaque, scene, depth_view);

        var post_scratch_write: usize = 0;
        if (motion_blur_enabled) {
            const effects = try g.ensurePostEffects(ring.buffer);
            const target = self.postfx_scratch[post_scratch_write].?;
            post_scratch_write = 1 - post_scratch_write;
            const group = try groups.get(frame_res.key(&.{ 0x4d424c, frame_res.bits(scene.view), frame_res.bits(self.motion_vectors.?.view), frame_res.bits(depth_view) }), .{ .layout = effects.l_motion, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = scene.view } },
                .{ .binding = 1, .resource = .{ .texture_view = self.motion_vectors.?.view } },
                .{ .binding = 2, .resource = .{ .texture_view = depth_view } },
            } });
            const nf = cluster.depthProjection(self.frame_data.proj_matrix) orelse cluster.NearFar{ .near = 0.1, .far = 200.0 };
            const params = layout.MotionBlurParams{
                .dimensions = .{ @floatFromInt(tex_w), @floatFromInt(tex_h), 0, 0 },
                .motion = .{
                    self.taa_jitter_delta_uv[0],
                    self.taa_jitter_delta_uv[1],
                    std.math.clamp(pp.motion_blur.shutter_angle, 0.0, 360.0) / 360.0,
                    std.math.clamp(pp.motion_blur.max_radius_pixels, 0.0, 64.0),
                },
                .quality = .{ @floatFromInt(std.math.clamp(pp.motion_blur.sample_count, 4, 16)), nf.near, nf.far, if (nf.orthographic) 1.0 else 0.0 },
            };
            const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = target.view }, .load = .clear }};
            try rec.beginRenderPass(.{ .label = "motion blur", .color_attachments = &attachments });
            try rec.setRenderPipeline(effects.motion_blur);
            try rec.setBindGroup(0, group, &.{});
            try rec.setBindGroup(1, effects.g_u_motion, &.{try ring.pushValue(params)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
            self.motion_blur_draw_count +%= 1;
            scene = target;
        }
        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Depth of Field", .after_opaque, scene, depth_view);
        if (dof_enabled) {
            const effects = try g.ensurePostEffects(ring.buffer);
            const target = self.postfx_scratch[post_scratch_write].?;
            post_scratch_write = 1 - post_scratch_write;
            const group = try groups.get(frame_res.key(&.{ 0x444f46, frame_res.bits(scene.view), frame_res.bits(depth_view) }), .{ .layout = effects.l_dof, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = scene.view } },
                .{ .binding = 1, .resource = .{ .texture_view = depth_view } },
            } });
            const nf = cluster.depthProjection(self.frame_data.proj_matrix) orelse cluster.NearFar{ .near = 0.1, .far = 200.0 };
            const params = layout.DepthOfFieldParams{
                .dimensions = .{ @floatFromInt(tex_w), @floatFromInt(tex_h), if (nf.orthographic) 1.0 else 0.0, 0 },
                .lens = .{
                    std.math.clamp(pp.depth_of_field.focal_length_mm, 1.0, 200.0),
                    std.math.clamp(pp.depth_of_field.focus_distance_m, 0.1, 10_000.0),
                    std.math.clamp(pp.depth_of_field.f_stop, 0.7, 32.0),
                    std.math.clamp(pp.depth_of_field.sensor_width_mm, 1.0, 100.0),
                },
                .quality = .{
                    std.math.clamp(pp.depth_of_field.max_radius_pixels, 0.0, 48.0),
                    nf.near,
                    nf.far,
                    @floatFromInt(std.math.clamp(pp.depth_of_field.sample_count, 4, 16)),
                },
            };
            const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = target.view }, .load = .clear }};
            try rec.beginRenderPass(.{ .label = "depth of field", .color_attachments = &attachments });
            try rec.setRenderPipeline(effects.depth_of_field);
            try rec.setBindGroup(0, group, &.{});
            try rec.setBindGroup(1, effects.g_u_dof, &.{try ring.pushValue(params)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
            self.depth_of_field_draw_count +%= 1;
            scene = target;
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Auto Exposure", .before_bloom, scene, depth_view);

        // 4. Automatic exposure: luminance histogram, then adaptation into the 1x1 exposure texture.
        if (pp.auto_exposure.enabled) {
            if (graph_execution) |*execution| {
                var context = AutoExposureRecordContext{
                    .renderer = self,
                    .input = input,
                    .gpu = g,
                    .scene = scene,
                    .pre_log2 = pre_log2,
                };
                _ = try execution.dispatchNext(.{
                    .ctx = &context,
                    .record = recordAutoExposurePass,
                });
            } else {
                try self.autoExposure(input, g, scene, pre_log2);
            }
        } else {
            try self.autoExposure(input, g, scene, pre_log2);
        }

        // Transparent plugin items were interleaved with lit transparent meshes inside `litPass`,
        // before temporal effects. A later `.before_bloom` pass still sees them.
        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "Bloom", .before_bloom, scene, depth_view);
        try self.executePrismPoint(input, prism_frame, .before_bloom, scene, depth_view);

        // 5. Bloom: downsample chain, then additive upsample back to the first level.
        if (pp.bloom.enabled) {}
        const bloom_view: gpu.TextureViewHandle = if (pp.bloom.enabled) blk: {
            for (0..layout.BLOOM_MIPS) |i| {
                const src_view = if (i == 0) scene.view else self.bloom[i - 1].?.view;
                const src_w: f32 = @floatFromInt(if (i == 0) tex_w else self.bloom[i - 1].?.width);
                const src_h: f32 = @floatFromInt(if (i == 0) tex_h else self.bloom[i - 1].?.height);
                const dst = self.bloom[i].?;
                const group = try groups.get(frame_res.key(&.{ 0xb100, frame_res.bits(src_view) }), .{ .layout = g.l_float1, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = src_view } },
                    .{ .binding = 32, .resource = .{ .sampler = g.linear } },
                } });
                const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = dst.view }, .load = .clear }};
                try rec.beginRenderPass(.{ .label = "bloom down", .color_attachments = &attachments });
                try rec.setRenderPipeline(g.bloom_down);
                try rec.setBindGroup(0, group, &.{});
                const params = layout.BloomParams{ .p = .{ 1.0 / src_w, 1.0 / src_h, pp.bloom.threshold * pre_gain, if (i == 0) 1.0 else 0.0 } };
                try rec.setBindGroup(1, self.g_bloom, &.{try ring.pushValue(params)});
                try rec.draw(3, 1, 0, 0);
                try rec.endRenderPass();
            }
            var i: usize = layout.BLOOM_MIPS - 1;
            while (i > 0) : (i -= 1) {
                const src = self.bloom[i].?;
                const dst = self.bloom[i - 1].?;
                const group = try groups.get(frame_res.key(&.{ 0xb100, frame_res.bits(src.view) }), .{ .layout = g.l_float1, .entries = &.{
                    .{ .binding = 0, .resource = .{ .texture_view = src.view } },
                    .{ .binding = 32, .resource = .{ .sampler = g.linear } },
                } });
                const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = dst.view }, .load = .load }};
                try rec.beginRenderPass(.{ .label = "bloom up", .color_attachments = &attachments });
                try rec.setRenderPipeline(g.bloom_up);
                try rec.setBindGroup(0, group, &.{});
                const params = layout.BloomParams{ .p = .{ 1.0 / @as(f32, @floatFromInt(src.width)), 1.0 / @as(f32, @floatFromInt(src.height)), pp.bloom.scatter, 0.0 } };
                try rec.setBindGroup(1, self.g_bloom, &.{try ring.pushValue(params)});
                try rec.draw(3, 1, 0, 0);
                try rec.endRenderPass();
            }
            break :blk self.bloom[0].?.view;
        } else g.black.view;

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, "PostFX", .before_tonemap, scene, depth_view);
        try self.executePrismPoint(input, prism_frame, .before_tonemap, scene, depth_view);

        input.offerCapture(.hdr, .{ .texture = scene.texture, .format = hdr_format, .width = scene.width, .height = scene.height });
        if (prepass_ran) input.offerCapture(.ssao, .{ .texture = blur_t.texture, .format = ao_format, .width = blur_t.width, .height = blur_t.height });

        // 6. Post-process composite + tonemap into the frame target.
        {
            const post_pipeline = try g.postfxFor(input.target.color_format);
            const scale_log2 = physical_cfg.scaleLog2();
            const camera_ev_bias: f32 = if (physical_cfg.enabled)
                @log2(@as(f32, 1.2)) - scale_log2 + (if (pp.auto_exposure.enabled) @as(f32, 0.0) else physical_cfg.manualEv100())
            else
                0.0;
            const pf_u = layout.PostFxParams{
                .bloom_tint_int = .{ pp.bloom.tint[0], pp.bloom.tint[1], pp.bloom.tint[2], if (pp.bloom.enabled) pp.bloom.intensity else 0.0 },
                .grade_params = .{ pp.color_adjustments.exposure_ev + camera_ev_bias + pre_log2, pp.color_adjustments.contrast, pp.color_adjustments.saturation, @floatFromInt(@backingInt(pp.tonemap_mode)) },
                .grade_tint_look = .{ pp.color_adjustments.filter_tint[0], pp.color_adjustments.filter_tint[1], pp.color_adjustments.filter_tint[2], if (pp.tonemap_look == .punchy) 1.0 else 0.0 },
                .vignette_params = .{ pp.vignette.color[0], pp.vignette.color[1], pp.vignette.color[2], if (pp.vignette.enabled) pp.vignette.intensity else 0.0 },
                .vignette_extra = .{ pp.vignette.smoothness, if (pp.auto_exposure.enabled) 1.0 else 0.0, if (aa_mode == .fxaa) 1.0 else 0.0, pre_gain },
                .local_exposure = .{ physical_cfg.local_exposure_strength, physical_cfg.local_exposure_radius, physical_cfg.local_exposure_max_stops, if (input.target.color_format.isSrgb()) 1 else 0 },
            };
            const group = try groups.get(frame_res.key(&.{ 0x9057, frame_res.bits(scene.view), frame_res.bits(bloom_view), frame_res.bits(g.exposure.view) }), .{ .layout = g.l_post, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = scene.view } },
                .{ .binding = 32, .resource = .{ .sampler = g.linear } },
                .{ .binding = 1, .resource = .{ .texture_view = bloom_view } },
                .{ .binding = 33, .resource = .{ .sampler = g.linear } },
                .{ .binding = 2, .resource = .{ .texture_view = g.exposure.view } },
                .{ .binding = 34, .resource = .{ .sampler = g.nearest } },
            } });
            const attachment = input.colorAttachment();
            const attachments = [_]gpu.ColorAttachment{attachment};
            try rec.beginRenderPass(.{ .label = "postfx", .color_attachments = &attachments });
            try rec.setRenderPipeline(post_pipeline);
            const viewport = input.output_viewport orelse frame.OutputViewport{ .x = 0, .y = 0, .width = tex_w, .height = tex_h };
            try rec.setViewport(@floatFromInt(viewport.x), @floatFromInt(viewport.y), @floatFromInt(viewport.width), @floatFromInt(viewport.height));
            try rec.setScissor(viewport.x, viewport.y, viewport.width, viewport.height);
            try rec.setBindGroup(0, group, &.{});
            try rec.setBindGroup(1, self.g_post, &.{try ring.pushValue(pf_u)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
        }

        try self.advancePrismGraph(input, prism_frame, &graph_cursor, null, .after_tonemap, null, null);
        try self.executePrismPoint(input, prism_frame, .after_tonemap, null, null);

        // Upload everything written this frame, now that recording is complete.
        try ring.flush();
        // Recorded passes already reference these buffers, so exceeding the reservation is an error, never a regrow.
        if (self.shadow_scratch.items.len > self.shadow_vs.capacity or self.mask_scratch.items.len > self.mask_params.capacity) return error.ShadowDrawBudgetExceeded;
        try self.flushScratch(g, &self.shadow_vs, &self.shadow_scratch, g.l_vs_shadow, 64, "shadow vs uniforms");
        try self.flushScratch(g, &self.mask_params, &self.mask_scratch, g.l_mask_params, @sizeOf(layout.ShadowMaskParams), "shadow mask uniforms");
        if (graph_execution) |*execution| {
            try execution.finish();
        } else if (prism_frame) |active| {
            try self.prism_service.?.completeExtensionFrame(active.view_id);
        }
        try self.stageMotionHistory();
        self.recordSubmissionFence(device, rec);
        self.rendered_this_frame = true;
        self.base.pbr_rendered = true;
        self.base.offerPbrDepth(camera_view_proj, depth_view, tex_w == input.target.width and tex_h == input.target.height);
        if (self.timing) |*t| t.endFrame(rec, first_command) catch {
            t.abortRecorded();
        };
    }

    /// Light importance table and sky constants for the GI compute pass.
    fn giParams(self: *PbrRenderer, lights: *const layout.ClusterLightsBuffer, count: usize, sun_dir: [3]f32, sun_color: [3]f32) gpu_gi.Params {
        var cdf: [64][4]f32 = @splat(@splat(0));
        var weights: [256]f64 = @splat(0);
        var total: f64 = 0;
        for (lights.points[0..count], 0..) |light, i| {
            const rgb = light.col_radius;
            const lum = @as(f64, rgb[0]) * 0.2126 + @as(f64, rgb[1]) * 0.7152 + @as(f64, rgb[2]) * 0.0722;
            if (std.math.isFinite(lum) and lum > 0 and light.shadow_params[2] > 0) {
                weights[i] = lum;
                total += lum;
            }
        }
        var cumulative: f64 = 0;
        for (0..count) |i| {
            cumulative += if (total > 0) weights[i] / total else 1.0 / @as(f64, @floatFromInt(count));
            cdf[i / 4][i % 4] = if (i + 1 == count) 1.0 else @floatCast(@min(cumulative, 1));
        }
        const hash = std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(lights.points[0..count]));
        // Keep Helios's sky sampling derived from the same completed diffuse IBL used by PBR.
        const ambient = ibl.sampleSkyAmbient(&self.sky_sh);
        const intensity: f32 = if (self.frame_data.directional_lights.len > 0) self.frame_data.directional_lights[0].illuminance_lux / 2500.0 else 0;
        return .{
            .counts = .{ 0, 0, 0, @intCast(count) },
            .offsets = .{ 0, 0, 0, 0 },
            .dispatch_info = .{ 0, 0, 0, 0 },
            .light_key = .{ @truncate(hash), @truncate(hash >> 32), 0, 0 },
            .config = .{ 16, 0.85, 0.4, 0 },
            .sun_dir_int = .{ sun_dir[0], sun_dir[1], sun_dir[2], intensity },
            .sun_color = .{ sun_color[0], sun_color[1], sun_color[2], 0 },
            .sky_zenith = .{ ambient.zenith[0], ambient.zenith[1], ambient.zenith[2], 0 },
            .sky_horizon = .{ ambient.horizon[0], ambient.horizon[1], ambient.horizon[2], 0 },
            .sky_ground = .{ ambient.ground[0], ambient.ground[1], ambient.ground[2], 0 },
            .cdf = cdf,
        };
    }

    const ScreenState = struct {
        width: u32,
        height: u32,
        trace_width: u32,
        trace_height: u32,
        half_resolution: bool,
        layout: screen_transport.Layout,
        bounds: gpu.BufferHandle,
        surface: Target,
        diffuse: Target,
        specular: Target,
        resolved: Target,
        composite: Target,
        guide: Target,
        history: [2]Target,
        ssr_history: [2]?Target = @splat(null),
        history_read: u8 = 0,
        history_valid: bool = false,
        pending_write: ?u8 = null,
        frame_index: u32 = 0,
        camera_key: u64 = 0,
        history_key: u64 = 0,
        pending_history_key: ?u64 = null,
        ssgi_strength: f32 = 0,
        ssr_strength: f32 = 0,
    };

    fn transportHistoryKey(cfg: pbr.ScreenTransportSettings, camera_key: u64, width: u32, height: u32, projection_key: u64, pre_gain: f32) u64 {
        var fields: [12]u64 = .{
            camera_key,
            width,
            height,
            @intFromBool(cfg.half_resolution),
            @bitCast(@as(f64, cfg.ssr_strength)),
            @bitCast(@as(f64, cfg.ssgi_strength)),
            @bitCast(@as(f64, cfg.max_distance)),
            @bitCast(@as(f64, cfg.thickness)),
            cfg.max_iterations,
            cfg.diffuse_rays,
            cfg.specular_rays,
            @bitCast(@as(f64, pre_gain)),
        };
        var hash = std.hash.Wyhash.hash(0, std.mem.asBytes(&fields));
        hash = std.hash.Wyhash.hash(hash, std.mem.asBytes(&projection_key));
        return hash;
    }

    fn destroyScreen(self: *PbrRenderer, device: gpu.GpuDevice) void {
        if (self.screen) |s| {
            device.destroyBuffer(s.bounds);
            for ([_]Target{ s.surface, s.diffuse, s.specular, s.resolved, s.composite, s.guide, s.history[0], s.history[1] }) |t| self.destroyTarget(device, t);
            for (s.ssr_history) |target| if (target) |t| self.destroyTarget(device, t);
        }
        self.screen = null;
    }

    /// (Re)allocates the transport targets when the frame size changes; they exist only while a view uses them.
    fn ensureScreen(self: *PbrRenderer, device: gpu.GpuDevice, w: u32, h: u32, half_resolution: bool, ssr_enabled: bool) !*ScreenState {
        const trace_w = if (half_resolution) @max((w + 1) / 2, 1) else w;
        const trace_h = if (half_resolution) @max((h + 1) / 2, 1) else h;
        if (self.screen) |*s| {
            if (s.width == w and s.height == h and s.half_resolution == half_resolution) {
                if (ssr_enabled and s.ssr_history[1] == null) {
                    s.ssr_history[1] = try newTarget(device, trace_w, trace_h, hdr_format, "screen reflection history 1");
                    s.history_valid = false;
                }
                if (!ssr_enabled) if (s.ssr_history[1]) |target| {
                    if (self.groups) |*groups| groups.clear();
                    self.destroyTarget(device, target);
                    s.ssr_history[1] = null;
                };
                return s;
            }
        }
        if (self.groups) |*groups| groups.clear();
        self.destroyScreen(device);
        const lay = try screen_transport.Layout.init(w, h);
        const limits = device.capabilities().limits;
        if (lay.bytes > limits.max_buffer_size or lay.bytes > limits.max_storage_buffer_binding_size) return error.ScreenBufferTooLarge;
        const bounds = try device.createBuffer(.{ .label = "hiz bounds", .size = lay.bytes, .usage = .{ .storage = true } });
        errdefer device.destroyBuffer(bounds);
        const surface = try newTarget(device, w, h, .rgba32_float, "screen surface");
        errdefer self.destroyTarget(device, surface);
        const diffuse = try newTarget(device, w, h, hdr_format, "screen diffuse");
        errdefer self.destroyTarget(device, diffuse);
        const specular = try newTarget(device, w, h, hdr_format, "screen specular");
        errdefer self.destroyTarget(device, specular);
        const resolved = try newTarget(device, trace_w, trace_h, hdr_format, "screen transport delta");
        errdefer self.destroyTarget(device, resolved);
        const composite = try newTarget(device, w, h, hdr_format, "screen transport composite");
        errdefer self.destroyTarget(device, composite);
        const guide = try newTarget(device, trace_w, trace_h, hdr_format, "screen transport guide");
        errdefer self.destroyTarget(device, guide);
        var history: [2]Target = undefined;
        history[0] = try newTarget(device, trace_w, trace_h, hdr_format, "screen transport history 0");
        errdefer self.destroyTarget(device, history[0]);
        history[1] = try newTarget(device, trace_w, trace_h, hdr_format, "screen transport history 1");
        errdefer self.destroyTarget(device, history[1]);
        var ssr_history: [2]?Target = @splat(null);
        ssr_history[0] = try newTarget(device, trace_w, trace_h, hdr_format, "screen reflection history 0");
        errdefer if (ssr_history[0]) |target| self.destroyTarget(device, target);
        if (ssr_enabled) {
            ssr_history[1] = try newTarget(device, trace_w, trace_h, hdr_format, "screen reflection history 1");
            errdefer if (ssr_history[1]) |target| self.destroyTarget(device, target);
        }
        self.screen = .{ .width = w, .height = h, .trace_width = trace_w, .trace_height = trace_h, .half_resolution = half_resolution, .layout = lay, .bounds = bounds, .surface = surface, .diffuse = diffuse, .specular = specular, .resolved = resolved, .composite = composite, .guide = guide, .history = history, .ssr_history = ssr_history };
        return &self.screen.?;
    }

    /// Hi-Z reduction of the depth buffer, then the SSR/SSGI resolve into `resolved`.
    fn screenResolve(self: *PbrRenderer, input: *frame.FrameInput, g: *Gpu, hdr: Target, depth_view: gpu.TextureViewHandle, pre_gain: f32, projection_key: u64) !void {
        const rec = input.recorder;
        const ring = &self.ring.?;
        const groups = &self.groups.?;
        const sc = &self.screen.?;
        const ex = g.screen_gpu.?;
        const cfg = self.frame_data.post_process.quality.screen_transport;

        const depth_group = try groups.get(frame_res.key(&.{ 0x5c01, frame_res.bits(depth_view) }), .{ .layout = ex.l_reduce_depth, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = depth_view } },
            .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
        } });
        const bounds_group = try groups.get(frame_res.key(&.{ 0x5c02, frame_res.bits(sc.bounds) }), .{ .layout = ex.l_reduce_bounds, .entries = &.{
            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = sc.bounds } } },
        } });
        // One pass per pyramid level: each level reads the storage the previous pass wrote.
        for (0..sc.layout.count) |i| {
            const dst = sc.layout.levels[i];
            try rec.beginComputePass(.{ .label = "hiz reduce" });
            try rec.setComputePipeline(ex.reduce);
            try rec.setBindGroup(0, depth_group, &.{});
            try rec.setBindGroup(1, bounds_group, &.{});
            try rec.setBindGroup(2, ex.g_u_reduce, &.{try ring.pushValue(sc.layout.reduceParams(i))});
            try rec.dispatch((dst[1] + 15) / 16, (dst[2] + 15) / 16, 1);
            try rec.endComputePass();
        }

        const read_idx: usize = sc.history_read;
        const write_idx: usize = 1 - read_idx;
        const history_key = transportHistoryKey(cfg, self.frame_data.camera_key, sc.width, sc.height, projection_key, pre_gain);
        const transport_history_valid = sc.history_valid and sc.history_key == history_key;
        const ssr_enabled = cfg.ssr_strength > 0.0;
        const ssr_read = if (ssr_enabled) sc.ssr_history[read_idx].?.view else g.black.view;
        const ssr_write = sc.ssr_history[if (ssr_enabled) write_idx else 0].?.view;
        const motion_view = self.motion_vectors.?.view;
        const res_group = try groups.get(frame_res.key(&.{ 0x5c03, frame_res.bits(hdr.view), frame_res.bits(depth_view), frame_res.bits(sc.surface.view), frame_res.bits(sc.diffuse.view), frame_res.bits(sc.specular.view), frame_res.bits(sc.bounds), frame_res.bits(motion_view), frame_res.bits(sc.history[read_idx].view), frame_res.bits(ssr_read) }), .{ .layout = ex.l_resolve, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = hdr.view } },
            .{ .binding = 32, .resource = .{ .sampler = g.linear } },
            .{ .binding = 1, .resource = .{ .texture_view = depth_view } },
            .{ .binding = 33, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 2, .resource = .{ .texture_view = sc.surface.view } },
            .{ .binding = 34, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 3, .resource = .{ .texture_view = sc.diffuse.view } },
            .{ .binding = 35, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 4, .resource = .{ .texture_view = sc.specular.view } },
            .{ .binding = 36, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 5, .resource = .{ .texture_view = g.brdf_lut.view } },
            .{ .binding = 37, .resource = .{ .sampler = g.linear } },
            .{ .binding = 6, .resource = .{ .buffer = .{ .buffer = sc.bounds } } },
            .{ .binding = 7, .resource = .{ .texture_view = motion_view } },
            .{ .binding = 8, .resource = .{ .texture_view = sc.history[read_idx].view } },
            .{ .binding = 9, .resource = .{ .texture_view = ssr_read } },
        } });
        const cam = self.frame_data.camera_position;
        const params = screen_transport.Params{
            .view_proj = self.frame_data.view_proj,
            .inv_view_proj = util.invertMat4(self.frame_data.view_proj),
            .camera_gain = .{ cam[0], cam[1], cam[2], pre_gain },
            .controls = .{ clampOr(cfg.ssr_strength, 0, 1, 0), clampOr(cfg.ssgi_strength, 0, 1, 0), clampOr(cfg.max_distance, 0.5, 100, 20), clampOr(cfg.thickness, 0.02, 2, 0.15) },
            .levels = sc.layout.levels,
            .budget = .{ sc.layout.count, std.math.clamp(cfg.max_iterations, 8, 128), std.math.clamp(cfg.diffuse_rays, 1, 4), std.math.clamp(cfg.specular_rays, 1, 8) },
            .frame = .{ sc.frame_index, 0, 0, 0 },
            .temporal = .{ if (transport_history_valid) 1 else 0, 0.95, 0.015, 0.05 },
            .output_size = .{ sc.trace_width, sc.trace_height, sc.width, sc.height },
        };
        const attachments = [_]gpu.ColorAttachment{
            .{ .target = .{ .view = sc.resolved.view }, .load = .clear },
            .{ .target = .{ .view = sc.history[write_idx].view }, .load = .clear },
            .{ .target = .{ .view = ssr_write }, .load = .clear },
            .{ .target = .{ .view = sc.guide.view }, .load = .clear },
        };
        try rec.beginRenderPass(.{ .label = "screen transport", .color_attachments = &attachments });
        try rec.setRenderPipeline(ex.resolve);
        try rec.setBindGroup(0, res_group, &.{});
        try rec.setBindGroup(1, ex.g_u_resolve, &.{try ring.pushValue(params)});
        try rec.draw(3, 1, 0, 0);
        try rec.endRenderPass();

        const composite_group = try groups.get(frame_res.key(&.{ 0x5c04, frame_res.bits(hdr.view), frame_res.bits(sc.resolved.view), frame_res.bits(sc.guide.view), frame_res.bits(depth_view), frame_res.bits(sc.surface.view) }), .{ .layout = ex.l_composite, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = hdr.view } },
            .{ .binding = 1, .resource = .{ .texture_view = sc.resolved.view } },
            .{ .binding = 2, .resource = .{ .texture_view = sc.guide.view } },
            .{ .binding = 3, .resource = .{ .texture_view = depth_view } },
            .{ .binding = 4, .resource = .{ .texture_view = sc.surface.view } },
        } });
        const composite_params = screen_transport.CompositeParams{ .trace_size = .{ sc.trace_width, sc.trace_height }, .source_size = .{ sc.width, sc.height } };
        const composite_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = sc.composite.view }, .load = .clear }};
        try rec.beginRenderPass(.{ .label = "screen transport reconstruction", .color_attachments = &composite_attachments });
        try rec.setRenderPipeline(ex.composite);
        try rec.setBindGroup(0, composite_group, &.{});
        try rec.setBindGroup(1, ex.g_u_composite, &.{try ring.pushValue(composite_params)});
        try rec.draw(3, 1, 0, 0);
        try rec.endRenderPass();
        sc.pending_write = @intCast(write_idx);
        sc.pending_history_key = history_key;
        sc.camera_key = self.frame_data.camera_key;
        sc.ssgi_strength = cfg.ssgi_strength;
        sc.ssr_strength = cfg.ssr_strength;
    }

    /// Clamps a user setting, mapping NaN/inf to `fallback`.
    fn clampOr(value: f32, lo: f32, hi: f32, fallback: f32) f32 {
        return if (std.math.isFinite(value)) std.math.clamp(value, lo, hi) else fallback;
    }

    /// True when a caster with `layers` can shadow volumetric fog through any of the active `reaches`.
    fn volumetricReaches(reaches: []const shadow_cull.Reach, sphere: shadow_cull.Sphere, layers: u32) bool {
        for (reaches) |r| {
            if (pbr.layersOverlap(r.layers, layers) and shadow_cull.sphereWithinReach(sphere, r)) return true;
        }
        return false;
    }

    const VolCtx = struct {
        light_vps: [4]math3d.Mat4,
        cascade_splits: [4]f32,
        cascade_count: f32,
        shadows_enabled: f32,
        pre_gain: f32,
        pt_count: usize,
        sp_count: usize,
    };

    /// Keeps `slot` at `w x h` in the HDR format, recreating it only when the size changes.
    fn ensureHdrTarget(self: *PbrRenderer, device: gpu.GpuDevice, slot: *?Target, w: u32, h: u32, label: []const u8) !Target {
        if (slot.*) |t| if (t.width == w and t.height == h) return t;
        const fresh = try newTarget(device, w, h, hdr_format, label);
        if (slot.*) |old| self.destroyTarget(device, old);
        slot.* = fresh;
        return fresh;
    }

    fn volumetricPass(self: *PbrRenderer, input: *frame.FrameInput, g: *Gpu, hdr: Target, depth_view: gpu.TextureViewHandle, vc: VolCtx) !void {
        const device = input.device;
        const rec = input.recorder;
        const ring = &self.ring.?;
        const groups = &self.groups.?;
        const vol = try g.ensureVolumetric(ring.buffer);
        const tex_w = input.target.width;
        const tex_h = input.target.height;
        const fogc = self.frame_data.fog;
        const vol_cfg = fogc.volumetric;
        const pp = self.frame_data.post_process;
        const local_sh = self.local_shadow;
        const cl_lights = self.cluster_lights;
        const dirs = self.frame_data.directional_lights;

        // Ray-march at half resolution by default; the composite pass upsamples depth-aware (~4x fewer marched pixels).
        const vol_half = vol_cfg.half_resolution;
        if (!vol_cfg.froxel_enabled) self.froxel_failed = false;
        var froxel_on = vol_cfg.froxel_enabled and !self.froxel_failed;
        var froxel_pixel = std.math.clamp(vol_cfg.froxel_pixel_size, 8, 32);
        const froxel_slices = std.math.clamp(vol_cfg.froxel_slices, 8, 64);
        const max_dim = @max(device.capabilities().limits.max_texture_dimension_2d, 1);
        const max_rows = max_dim / froxel_slices;
        if (max_rows == 0) froxel_on = false;
        if (max_rows > 0) froxel_pixel = @max(froxel_pixel, (tex_h + max_rows - 1) / max_rows);
        froxel_pixel = @max(froxel_pixel, (tex_w + max_dim - 1) / max_dim);
        const fw = @max((tex_w + froxel_pixel - 1) / froxel_pixel, 1);
        const fh = @max((tex_h + froxel_pixel - 1) / froxel_pixel, 1);
        var froxel_target: ?Target = null;
        if (froxel_on) {
            froxel_target = self.ensureHdrTarget(device, &self.froxel_texture, fw, fh * froxel_slices, "froxels") catch blk: {
                froxel_on = false;
                self.froxel_failed = true;
                std.debug.print("[pbr] froxel allocation failed; falling back to ray marching\n", .{});
                break :blk null;
            };
        }
        const vol_w: u32 = if (vol_half) @max(tex_w / 2, 1) else tex_w;
        const vol_h: u32 = if (vol_half) @max(tex_h / 2, 1) else tex_h;
        const vol_t = try self.ensureHdrTarget(device, &self.vol_target, vol_w, vol_h, "volumetric");
        const temporal = vol_cfg.temporal;
        if (temporal) {
            // A size change drops the history.
            const have = self.vol_history[0] != null and self.vol_history[0].?.width == vol_w and self.vol_history[0].?.height == vol_h;
            if (!have) {
                const first = try newTarget(device, vol_w, vol_h, hdr_format, "volumetric history");
                errdefer self.destroyTarget(device, first);
                const second = try newTarget(device, vol_w, vol_h, hdr_format, "volumetric history");
                for (self.vol_history) |h| if (h) |t| self.destroyTarget(device, t);
                self.vol_history = .{ first, second };
                self.vol_history_read = 0;
                self.vol_history_valid = false;
            }
        }
        // Golden-ratio sequence: successive frames sample different positions along each ray.
        self.vol_frame +%= 1;
        const jitter_offset: f32 = if (temporal) @floatCast(@mod(@as(f64, @floatFromInt(self.vol_frame)) * 0.6180339887498949, 1.0)) else 0.0;

        const has_dir_vf = dirs.len > 0;
        const vf_sun_dir: [3]f32 = if (has_dir_vf) .{ -dirs[0].direction[0], -dirs[0].direction[1], -dirs[0].direction[2] } else .{ 0.4, 0.8, 0.45 };
        const vf_sun_col: [3]f32 = if (has_dir_vf) dirs[0].color else .{ 1, 1, 1 };
        const vf_sun_int: f32 = if (has_dir_vf) dirs[0].illuminance_lux / 2500.0 else 0.0;

        // Spot lights get the same relevance ranking as point lights, with one local-atlas tile per shadowed slot.
        var vf_sp_pos: [4][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var vf_sp_dir: [4][4]f32 = @splat(.{ 0, -1, 0, 0.8 });
        var vf_sp_col: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        var vf_sp_shadow: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        self.vol_sp_fader.update(self.frame_data.spot_lights[0..vc.sp_count], self.frame_data.camera_position, self.frame_data.dt);
        for (self.vol_sp_fader.slots, 0..) |s, slot| {
            if (!s.active or s.weight <= 0.0) continue;
            const li = s.idx;
            const sl = self.frame_data.spot_lights[li];
            const sc = (sl.intensity_lumens / 100.0) * s.weight;
            vf_sp_pos[slot] = .{ sl.position[0], sl.position[1], sl.position[2], sl.range };
            vf_sp_dir[slot] = .{ sl.direction[0], sl.direction[1], sl.direction[2], @cos(sl.outer_angle_rad) };
            vf_sp_col[slot] = .{ sl.color[0] * sc, sl.color[1] * sc, sl.color[2] * sc, 1.0 };
            const tile = cl_lights.spots[li].shadow_params[0];
            if (tile >= 0.0) vf_sp_shadow[slot] = .{ tile, 1.0, 0.0, 0.0 };
        }

        var vf_pt_pos: [4][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var vf_pt_col: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        var vf_pt_shadow: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        // Only lights that received a cluster entry this frame are candidates, so `cl_lights` indices stay valid.
        self.vol_pt_fader.update(self.frame_data.point_lights[0..vc.pt_count], self.frame_data.camera_position, self.frame_data.dt);
        for (self.vol_pt_fader.slots, 0..) |s, slot| {
            if (!s.active or s.weight <= 0.0) continue;
            const li = s.idx;
            const pl = self.frame_data.point_lights[li];
            const sc = (pl.intensity_lumens / 100.0) * s.weight;
            vf_pt_pos[slot] = .{ pl.position[0], pl.position[1], pl.position[2], pl.range };
            vf_pt_col[slot] = .{ pl.color[0] * sc, pl.color[1] * sc, pl.color[2] * sc, 1.0 };
            // Local-atlas tile of the first cube face (six consecutive tiles), or -1 when unshadowed.
            const tile = cl_lights.points[li].col_radius[3];
            if (tile >= 0.0) vf_pt_shadow[slot] = .{ tile, 1.0, 0.0, 0.0 };
        }

        const inv_view_proj = util.invertMat4(self.frame_data.view_proj);
        const vfp = layout.VolFogParams{
            .inv_view_proj = inv_view_proj,
            .light_vp = .{ vc.light_vps[0].m, vc.light_vps[1].m, vc.light_vps[2].m, vc.light_vps[3].m },
            .cam_pos_density = .{ self.frame_data.camera_position[0], self.frame_data.camera_position[1], self.frame_data.camera_position[2], fogc.density },
            .sun_dir_int = .{ vf_sun_dir[0], vf_sun_dir[1], vf_sun_dir[2], vf_sun_int },
            .sun_col_aniso = .{ vf_sun_col[0], vf_sun_col[1], vf_sun_col[2], vol_cfg.anisotropy },
            .fog_col_scat = .{ fogc.color[0], fogc.color[1], fogc.color[2], vol_cfg.scattering },
            .cascade_splits = if (vc.shadows_enabled > 0.5) vc.cascade_splits else .{ -1.0, -1.0, -1.0, -1.0 },
            .cam_fwd_maxd = .{ self.frame_data.camera_forward[0], self.frame_data.camera_forward[1], self.frame_data.camera_forward[2], vol_cfg.max_distance },
            .spot_pos_range = vf_sp_pos,
            .spot_dir_cos = vf_sp_dir,
            .spot_col_on = vf_sp_col,
            .spot_shadow = vf_sp_shadow,
            .point_pos = vf_pt_pos,
            .point_col = vf_pt_col,
            .local_vp = local_sh.shadow_vp,
            .local_rect = local_sh.atlas_rect,
            .point_shadow = vf_pt_shadow,
            .cascade_info = .{ vc.cascade_count, jitter_offset, @floatFromInt(std.math.clamp(vol_cfg.raymarch_steps, 8, 128)), if (vol_cfg.physical_scattering) 1.0 else 0.0 },
            .fog_extra = .{ fogc.start_distance, 0, 0, 0 },
            .froxel_params = .{ @floatFromInt(fw), @floatFromInt(fh), @floatFromInt(froxel_slices), if (froxel_on) 1 else 0 },
        };

        const fog_group = try groups.get(frame_res.key(&.{ 0x70a1, frame_res.bits(depth_view) }), .{ .layout = vol.l_fog, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = depth_view } },
            .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 1, .resource = .{ .texture_view = g.shadow_atlas.view } },
            .{ .binding = 33, .resource = .{ .sampler = g.shadow_cmp } },
            .{ .binding = 2, .resource = .{ .texture_view = g.local_shadow.view } },
            .{ .binding = 34, .resource = .{ .sampler = g.shadow_cmp } },
        } });
        const fog_target = if (froxel_on) froxel_target.? else vol_t;
        const fog_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = fog_target.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } }};
        try rec.beginRenderPass(.{ .label = "volumetric fog", .color_attachments = &fog_attachments });
        try rec.setRenderPipeline(vol.fog);
        try rec.setBindGroup(0, fog_group, &.{});
        try rec.setBindGroup(1, vol.g_u_fog, &.{try ring.pushValue(vfp)});
        try rec.draw(3, 1, 0, 0);
        try rec.endRenderPass();

        if (froxel_on) {
            const froxel_group = try groups.get(frame_res.key(&.{ 0x70a2, frame_res.bits(froxel_target.?.view), frame_res.bits(depth_view) }), .{ .layout = vol.l_froxel, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = froxel_target.?.view } },
                .{ .binding = 32, .resource = .{ .sampler = g.linear } },
                .{ .binding = 1, .resource = .{ .texture_view = depth_view } },
                .{ .binding = 33, .resource = .{ .sampler = g.nearest } },
            } });
            const cam = self.frame_data.camera_position;
            const params = layout.FroxelIntegrateParams{
                .inv_view_proj = inv_view_proj,
                .cam_max = .{ cam[0], cam[1], cam[2], vol_cfg.max_distance },
                .dimensions = .{ @floatFromInt(fw), @floatFromInt(fh), @floatFromInt(froxel_slices), fogc.density },
            };
            const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = vol_t.view }, .load = .clear }};
            try rec.beginRenderPass(.{ .label = "froxel integrate", .color_attachments = &attachments });
            try rec.setRenderPipeline(vol.froxel);
            try rec.setBindGroup(0, froxel_group, &.{});
            try rec.setBindGroup(1, vol.g_u_froxel, &.{try ring.pushValue(params)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
        }

        // Temporal resolve: reproject the previous result, clip it to this frame's neighbourhood and blend.
        var vol_final = vol_t;
        if (temporal) {
            const cam_now = self.frame_data.camera_position;
            const fwd_now = self.frame_data.camera_forward;
            // History also dies when the fog itself changed: density, scattering, the sun, or any light that the
            // volume uses moved, recoloured or switched slot. Reprojecting old scatter would trail behind the change.
            var key_hasher = std.hash.Wyhash.init(0x76f6);
            key_hasher.update(std.mem.asBytes(&vfp.sun_dir_int));
            key_hasher.update(std.mem.asBytes(&vfp.sun_col_aniso));
            key_hasher.update(std.mem.asBytes(&vfp.fog_col_scat));
            key_hasher.update(std.mem.asBytes(&vfp.fog_extra));
            key_hasher.update(std.mem.asBytes(&vfp.cam_pos_density[3]));
            key_hasher.update(std.mem.asBytes(&vfp.spot_pos_range));
            key_hasher.update(std.mem.asBytes(&vfp.spot_dir_cos));
            key_hasher.update(std.mem.asBytes(&vfp.spot_col_on));
            key_hasher.update(std.mem.asBytes(&vfp.point_pos));
            key_hasher.update(std.mem.asBytes(&vfp.point_col));
            key_hasher.update(std.mem.asBytes(&vfp.point_shadow));
            key_hasher.update(std.mem.asBytes(&vfp.spot_shadow));
            key_hasher.update(std.mem.asBytes(&vfp.cam_fwd_maxd[3]));
            key_hasher.update(std.mem.asBytes(&vfp.cascade_info[2]));
            key_hasher.update(std.mem.asBytes(&vfp.cascade_info[3]));
            key_hasher.update(std.mem.asBytes(&vfp.froxel_params));
            // Only casters that can shadow the fog invalidate the history: a character far from every volumetric
            // light, or outside the volume, must not reset the accumulation.
            var reaches: [9]shadow_cull.Reach = undefined;
            var reach_count: usize = 0;
            if (vc.shadows_enabled > 0.5 and vf_sun_int > 0.0) {
                // Sun shadows exist only inside the cascades, and fog is only marched up to `max_distance`.
                const last_cascade = if (dirs.len > 0) dirs[0].cascade_bounds[@min(dirs[0].cascade_count, 4) -| 1] else 0.0;
                const reach_radius = @min(vol_cfg.max_distance, last_cascade) * 1.25 + 8.0;
                reaches[reach_count] = .{ .center = cam_now, .radius = reach_radius, .layers = if (dirs.len > 0) dirs[0].layers else pbr.ALL_LAYERS };
                reach_count += 1;
            }
            for (self.vol_sp_fader.slots, 0..) |slot, i| {
                if (!slot.active or slot.weight <= 0.0 or vf_sp_shadow[i][1] < 0.5) continue;
                const sl = self.frame_data.spot_lights[slot.idx];
                reaches[reach_count] = .{ .center = sl.position, .radius = sl.range, .layers = sl.layers };
                reach_count += 1;
            }
            for (self.vol_pt_fader.slots, 0..) |slot, i| {
                if (!slot.active or slot.weight <= 0.0 or vf_pt_shadow[i][1] < 0.5) continue;
                const pl = self.frame_data.point_lights[slot.idx];
                reaches[reach_count] = .{ .center = pl.position, .radius = pl.range, .layers = pl.layers };
                reach_count += 1;
            }
            var caster_hash = shadow_plan.CasterHasher.init(0x30b0_116a);
            for (self.queued_draws.items) |draw| {
                const mesh = self.base.meshes.get(@bitCast(draw.mesh_asset)) orelse continue;
                const sphere = shadow_cull.transformSphere(draw.model_matrix, mesh.bounds);
                if (volumetricReaches(reaches[0..reach_count], sphere, draw.layers)) caster_hash.addDraw(draw);
            }
            for (self.shadow_casters.items) |caster| {
                const mesh = self.base.meshes.get(@bitCast(caster.mesh_asset)) orelse continue;
                const sphere = shadow_cull.transformSphere(caster.model_matrix, mesh.bounds);
                if (volumetricReaches(reaches[0..reach_count], sphere, caster.layers)) caster_hash.addCaster(caster);
            }
            const geometry_key = caster_hash.final();
            key_hasher.update(std.mem.asBytes(&geometry_key));
            const light_key = key_hasher.final();
            const fog_unchanged = light_key == self.vol_light_key;
            self.vol_light_key = light_key;
            const usable = self.vol_history_valid and self.vol_history_camera_key == self.frame_data.camera_key and
                self.vol_history_epoch == pp.auto_exposure.history_epoch and fog_unchanged and
                volumetric_lights.historyUsable(self.vol_prev_cam, self.vol_prev_fwd, cam_now, fwd_now);
            const read_idx: usize = self.vol_history_read;
            const write_idx: usize = 1 - read_idx;
            const write_t = self.vol_history[write_idx].?;
            const read_t = self.vol_history[read_idx].?;
            const res_group = try groups.get(frame_res.key(&.{ 0x70a3, frame_res.bits(vol_t.view), frame_res.bits(read_t.view), frame_res.bits(depth_view) }), .{ .layout = vol.l_resolve, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = vol_t.view } },
                .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
                .{ .binding = 1, .resource = .{ .texture_view = read_t.view } },
                .{ .binding = 33, .resource = .{ .sampler = g.linear } },
                .{ .binding = 2, .resource = .{ .texture_view = depth_view } },
                .{ .binding = 34, .resource = .{ .sampler = g.nearest } },
            } });
            const res_u = layout.VolResolveParams{
                .inv_view_proj = inv_view_proj,
                .prev_view_proj = self.vol_prev_view_proj,
                .cam_pos_max = .{ cam_now[0], cam_now[1], cam_now[2], vol_cfg.max_distance },
                .size_blend = .{ @floatFromInt(vol_w), @floatFromInt(vol_h), std.math.clamp(vol_cfg.temporal_blend, 0.02, 1.0), if (usable) 1.0 else 0.0 },
            };
            const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = write_t.view }, .load = .clear }};
            try rec.beginRenderPass(.{ .label = "volumetric resolve", .color_attachments = &attachments });
            try rec.setRenderPipeline(vol.resolve);
            try rec.setBindGroup(0, res_group, &.{});
            try rec.setBindGroup(1, vol.g_u_resolve, &.{try ring.pushValue(res_u)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();

            vol_final = write_t;
            self.vol_history_read = @intCast(write_idx);
            self.vol_history_valid = true;
            self.vol_history_camera_key = self.frame_data.camera_key;
            self.vol_history_epoch = pp.auto_exposure.history_epoch;
            self.vol_prev_view_proj = self.frame_data.view_proj;
            self.vol_prev_cam = cam_now;
            self.vol_prev_fwd = fwd_now;
        } else {
            self.vol_history_valid = false;
        }

        // Physically based composition on the HDR scene: L = L_scene * T + L_scatter.
        // Pass 0 multiplies by T; pass 1 adds the upsampled, integrated in-scatter.
        const vc_base = layout.VolCompositeParams{
            .inv_view_proj = inv_view_proj,
            .cam_pos = .{ self.frame_data.camera_position[0], self.frame_data.camera_position[1], self.frame_data.camera_position[2], vc.pre_gain },
            .vol_size_dist = .{ @floatFromInt(vol_w), @floatFromInt(vol_h), vol_cfg.max_distance, 0 },
            .fog_extra = .{ fogc.start_distance, 0, 0, 0 },
            .fog_color_density = .{ fogc.color[0], fogc.color[1], fogc.color[2], fogc.density },
        };
        const comp_group = try groups.get(frame_res.key(&.{ 0x70a4, frame_res.bits(vol_final.view), frame_res.bits(depth_view) }), .{ .layout = vol.l_composite, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = vol_final.view } },
            .{ .binding = 32, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 1, .resource = .{ .texture_view = depth_view } },
            .{ .binding = 33, .resource = .{ .sampler = g.nearest } },
        } });
        const passes = [_]struct { mode: f32, pipeline: gpu.RenderPipelineHandle }{
            .{ .mode = 0.0, .pipeline = vol.transmittance },
            .{ .mode = 1.0, .pipeline = vol.composite },
        };
        for (passes) |p| {
            var vcp = vc_base;
            vcp.vol_size_dist[3] = p.mode;
            const attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = hdr.view }, .load = .load }};
            try rec.beginRenderPass(.{ .label = "volumetric composite", .color_attachments = &attachments });
            try rec.setRenderPipeline(p.pipeline);
            try rec.setBindGroup(0, comp_group, &.{});
            try rec.setBindGroup(1, vol.g_u_composite, &.{try ring.pushValue(vcp)});
            try rec.draw(3, 1, 0, 0);
            try rec.endRenderPass();
        }
    }

    fn autoExposure(self: *PbrRenderer, input: *frame.FrameInput, g: *Gpu, hdr: Target, pre_log2: f32) !void {
        const pp = self.frame_data.post_process;
        const exposure = pp.auto_exposure;
        const physical = exposure.physical;
        if (!exposure.enabled) {
            self.exposure_history_valid = false;
            return;
        }
        const rec = input.recorder;
        const ring = &self.ring.?;
        const groups = &self.groups.?;
        const ex = try g.ensureExposure(ring.buffer);
        const tex_w = input.target.width;
        const tex_h = input.target.height;

        const scale_log2 = physical.scaleLog2();
        const hist_a = if (std.math.isFinite(exposure.histogram_min_log2)) std.math.clamp(exposure.histogram_min_log2, -32.0, 32.0) else -12.0;
        const hist_b = if (std.math.isFinite(exposure.histogram_max_log2)) std.math.clamp(exposure.histogram_max_log2, -32.0, 32.0) else 12.0;
        const min_log2 = @min(hist_a, hist_b);
        const log2_range = @max(@abs(hist_b - hist_a), 0.25);
        const stride = std.math.clamp(exposure.metering_stride, 1, 16);
        const meter_w = @max((tex_w + stride - 1) / stride, 1);
        const meter_h = @max((tex_h + stride - 1) / stride, 1);
        const cam = self.frame_data.camera_position;
        const dx = cam[0] - self.exposure_prev_camera[0];
        const dy = cam[1] - self.exposure_prev_camera[1];
        const dz = cam[2] - self.exposure_prev_camera[2];
        const reset = !self.exposure_history_valid or exposure.reset_history or
            self.exposure_camera_key != self.frame_data.camera_key or
            self.exposure_history_epoch != exposure.history_epoch or
            self.exposure_physical_mode != physical.enabled or
            (physical.enabled and self.exposure_scale_log2 != scale_log2) or
            dx * dx + dy * dy + dz * dz > 400.0;
        self.exposure_history_valid = false; // Only commit validity after both passes are recorded.
        const frame_phase: f32 = @floatFromInt(self.exposure_frame % 256);
        const phase_x: f32 = if (stride == 1) 0.5 else @mod(frame_phase * 0.754877666 + 0.5, 1.0);
        const phase_y: f32 = if (stride == 1) 0.5 else @mod(frame_phase * 0.569840296 + 0.5, 1.0);
        const center_weight: f32 = if (std.math.isFinite(exposure.metering_center_weight)) std.math.clamp(exposure.metering_center_weight, 0.0, 1.0) else 0.0;

        const hdr_group = try groups.get(frame_res.key(&.{ 0xe501, frame_res.bits(hdr.view) }), .{ .layout = ex.l_hist_hdr, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = hdr.view } },
        } });
        const hp = layout.HistParams{
            .range_params = .{ min_log2 + pre_log2, 1.0 / log2_range, @floatFromInt(meter_w), @floatFromInt(meter_h) },
            .metering_params = .{ center_weight, phase_x, phase_y, @floatFromInt(@max(@as(u64, 1), @min(@as(u64, 8), @as(u64, std.math.maxInt(u32)) / (@as(u64, meter_w) * meter_h)))) },
        };
        if (reset) try rec.clearBuffer(g.histogram, 0, 66 * 4);
        try rec.beginComputePass(.{ .label = "exposure histogram" });
        try rec.setComputePipeline(ex.hist);
        try rec.setBindGroup(0, hdr_group, &.{});
        try rec.setBindGroup(1, ex.g_hist_buffer, &.{});
        try rec.setBindGroup(2, ex.g_hist_uniform, &.{try ring.pushValue(hp)});
        try rec.dispatch((meter_w + 15) / 16, (meter_h + 15) / 16, 1);
        try rec.endComputePass();

        const ap = layout.AdaptParams{
            .ev_bounds = .{ if (physical.enabled) physical.min_ev100 else exposure.min_ev100, if (physical.enabled) physical.max_ev100 else exposure.max_ev100, exposure.low_percent, exposure.high_percent },
            .speed_dt = .{ exposure.speed_brighten, exposure.speed_darken, if (std.math.isFinite(self.frame_data.dt)) std.math.clamp(self.frame_data.dt, 0.0, 0.1) else 0.0, exposure.compensation_ev },
            .hist_range = .{ min_log2, log2_range, if (reset) 2.0 else 1.0, exposure.hybrid_transition_stops },
            .physical_params = .{ if (physical.enabled) 1.0 else 0.0, scale_log2, physical.manualEv100(), 0.0 },
        };
        try rec.beginComputePass(.{ .label = "exposure adapt" });
        try rec.setComputePipeline(ex.adapt);
        try rec.setBindGroup(0, g.empty_group, &.{});
        try rec.setBindGroup(1, ex.g_adapt_out, &.{});
        try rec.setBindGroup(2, ex.g_adapt_uniform, &.{try ring.pushValue(ap)});
        try rec.dispatch(1, 1, 1);
        try rec.endComputePass();

        self.exposure_history_valid = true;
        self.exposure_prev_camera = cam;
        self.exposure_camera_key = self.frame_data.camera_key;
        self.exposure_physical_mode = physical.enabled;
        self.exposure_scale_log2 = scale_log2;
        self.exposure_history_epoch = exposure.history_epoch;
        self.exposure_frame +%= 1;
    }

    const LitParams = struct {
        light_vps: [4]math3d.Mat4,
        cascade_texel_world: [4]f32,
        cascade_splits: [4]f32,
        cascade_depth_ranges: [4]f32,
        cascade_overlap: f32,
        cascade_count: f32,
        shadows_enabled: f32,
        shadow_bias: f32,
        normal_offset_texels: f32,
        sun_layers: u32,
        pre_gain: f32,
        pr_count: usize,
        z_scale: f32,
        z_bias: f32,
        volumetric_active: bool,
        ssao_view: gpu.TextureViewHandle,
    };

    fn shadowMapKey(self: *PbrRenderer, light_vp: math3d.Mat4, light_layers: u32, extra: []const f32) u64 {
        var hs = shadow_plan.CasterHasher.init(0x5ad0_77a1);
        for (self.queued_draws.items) |qm| {
            if (!pbr.layersOverlap(light_layers, qm.layers)) continue;
            const mesh = self.base.meshes.get(@bitCast(qm.mesh_asset)) orelse continue;
            if (shadow_cull.sphereOutsideLightFrustum(light_vp.m, shadow_cull.transformSphere(qm.model_matrix, mesh.bounds))) continue;
            hs.addDraw(qm);
        }
        for (self.shadow_casters.items) |sc| {
            if (!pbr.layersOverlap(light_layers, sc.layers)) continue;
            const mesh = self.base.meshes.get(@bitCast(sc.mesh_asset)) orelse continue;
            if (shadow_cull.sphereOutsideLightFrustum(light_vp.m, shadow_cull.transformSphere(sc.model_matrix, mesh.bounds))) continue;
            hs.addCaster(sc);
        }
        hs.addFloats(&.{@as(f32, @floatFromInt(light_layers & pbr.ALL_LAYERS))});
        hs.addFloats(&light_vp.m);
        hs.addFloats(extra);
        return hs.final();
    }

    /// Redraws sky and opaque meshes into the expanded transmission capture.
    /// Clip XY is scaled by `1 / transmission_capture_expand`, so the presented view occupies the center
    /// and geometry just outside the screen remains available to a refracted sample. Transparent and
    /// transmissive draws are omitted. Custom pipelines are omitted because they may write extra attachments.
    fn recordTransmissionCapture(
        self: *PbrRenderer,
        input: *frame.FrameInput,
        g: *Gpu,
        color: Target,
        probe_view: gpu.TextureViewHandle,
        frame_group: gpu.BindGroupHandle,
        lp: LitParams,
        vs_stride: u32,
        fs_stride: u32,
    ) !void {
        _ = probe_view;
        const rec = input.recorder;
        const groups = &self.groups.?;
        const expand: f32 = @floatFromInt(pbr.transmission_capture_expand);
        const capture_vp = scaleClipXY(self.frame_data.view_proj, expand);
        const dirs = self.frame_data.directional_lights;
        const has_dir = dirs.len > 0;
        const dl_dir: [3]f32 = if (has_dir) .{ -dirs[0].direction[0], -dirs[0].direction[1], -dirs[0].direction[2] } else .{ 0.4, 0.8, 0.45 };
        const dl_col: [3]f32 = if (has_dir) dirs[0].color else .{ 1, 1, 1 };
        const dl_int: f32 = if (has_dir) dirs[0].illuminance_lux / 2500.0 else 0.0;
        const sun_col: [3]f32 = if (has_dir) dirs[0].color else .{ 1.0, 0.96, 0.90 };
        const sun_int: f32 = if (has_dir) dirs[0].illuminance_lux / 10_000.0 else 1.0;
        const pp = self.frame_data.post_process;
        const shadow_q = pp.quality.shadows;

        var pt_pos: [4][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var pt_col: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        const p_n = @min(self.frame_data.point_lights.len, 4);
        for (0..p_n) |i| {
            const pl = self.frame_data.point_lights[i];
            const sc = pl.intensity_lumens / 100.0;
            pt_pos[i] = .{ pl.position[0], pl.position[1], pl.position[2], pl.range };
            pt_col[i] = .{ pl.color[0] * sc, pl.color[1] * sc, pl.color[2] * sc, pl.radius };
        }
        var sp_pos: [2][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var sp_dir: [2][4]f32 = @splat(.{ 0, -1, 0, 0.9 });
        var sp_col: [2][4]f32 = @splat(.{ 0, 0, 0, 0.8 });
        const s_n = @min(self.frame_data.spot_lights.len, 2);
        for (0..s_n) |i| {
            const sl = self.frame_data.spot_lights[i];
            const sc = sl.intensity_lumens / 100.0;
            sp_pos[i] = .{ sl.position[0], sl.position[1], sl.position[2], sl.range };
            sp_dir[i] = .{ sl.direction[0], sl.direction[1], sl.direction[2], @cos(sl.inner_angle_rad) };
            sp_col[i] = .{ sl.color[0] * sc, sl.color[1] * sc, sl.color[2] * sc, @cos(sl.outer_angle_rad) };
        }
        var sh_arr: [9][4]f32 = undefined;
        for (0..9) |i| sh_arr[i] = .{ self.sky_sh.coeffs[i][0], self.sky_sh.coeffs[i][1], self.sky_sh.coeffs[i][2], 0.0 };
        // SSAO was built for the presented view. Leave it off in the wider capture.
        sh_arr[1][3] = 1.0 / @as(f32, @floatFromInt(color.width));
        sh_arr[2][3] = 1.0 / @as(f32, @floatFromInt(color.height));
        sh_arr[4][3] = if (pp.quality.specular_aa) 1.0 else 0.0;
        const pcss_on: f32 = if (has_dir and dirs[0].pcss_enabled) (if (shadow_q.pcss) 2.0 else 1.0) else 0.0;
        const vol_on: f32 = if (lp.volumetric_active) 1.0 else 0.0;

        const sky = self.frame_data.sky;
        const sky_mode: f32 = switch (sky.kind) {
            .procedural => 0.0,
            .solid_color => 1.0,
            .physical => 2.0,
            .hdri => 3.0,
        };
        const sky_u = layout.SkyUniforms{
            .inv_view_proj = util.invertMat4(capture_vp),
            .sun_dir_size = .{ dl_dir[0], dl_dir[1], dl_dir[2], sky.sun_size },
            .sky_zenith_thick = .{ sky.sky_tint[0], sky.sky_tint[1], sky.sky_tint[2], sky.atmosphere_thickness },
            .sky_horizon_mode = .{ sky.horizon_tint[0], sky.horizon_tint[1], sky.horizon_tint[2], sky_mode },
            .ground_solid = .{
                if (sky.kind == .solid_color) sky.solid_color[0] else sky.ground_albedo[0],
                if (sky.kind == .solid_color) sky.solid_color[1] else sky.ground_albedo[1],
                if (sky.kind == .solid_color) sky.solid_color[2] else sky.ground_albedo[2],
                @floatFromInt(@backingInt(sky.sun_disk)),
            },
            .sun_col_intensity = .{ sun_col[0], sun_col[1], sun_col[2], if (sky.kind == .hdri) sky.hdri_exposure_ev else sun_int },
            .hdri_rotation = .{ if (sky.kind == .hdri) sky.hdri_rotation_rad / (2.0 * std.math.pi) else 0.0, lp.pre_gain, 0, 0 },
        };
        const sky_view = if (sky.kind == .physical) g.env_prefilter.view else if (self.hdri_texture) |t| t.view else g.black.view;
        const sky_group = try groups.get(frame_res.key(&.{ 0x5b79, frame_res.bits(sky_view) }), .{ .layout = g.l_sky, .entries = &.{
            .{ .binding = 0, .resource = .{ .texture_view = sky_view } },
            .{ .binding = 32, .resource = .{ .sampler = g.ibl } },
        } });
        const sky_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = color.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 1 } }};
        try rec.beginRenderPass(.{ .label = "pbr transmission capture sky", .color_attachments = &sky_attachments });
        try rec.setViewport(0, 0, @floatFromInt(color.width), @floatFromInt(color.height));
        try rec.setRenderPipeline(g.sky);
        try rec.setBindGroup(0, sky_group, &.{});
        try rec.setBindGroup(1, self.g_sky, &.{try self.ring.?.pushValue(sky_u)});
        try rec.draw(3, 1, 0, 0);
        try rec.endRenderPass();

        const depth = self.scene_capture_depth orelse return;
        const mesh_attachments = [_]gpu.ColorAttachment{.{ .target = .{ .view = color.view }, .load = .load }};
        try rec.beginRenderPass(.{
            .label = "pbr transmission capture",
            .color_attachments = &mesh_attachments,
            .depth = .{ .view = depth.view, .depth_load = .clear },
        });
        try rec.setViewport(0, 0, @floatFromInt(color.width), @floatFromInt(color.height));
        try rec.setBindGroup(2, frame_group, &.{});

        var active_pipe: ?gpu.RenderPipelineHandle = null;
        for (self.queued_draws.items, 0..) |qm, index| {
            const mat = qm.material;
            const draw_is_trans = mat.alpha_mode == .blend or mat.transmission > 0 or qm.pipeline_state.phase == .transparent or qm.pipeline_state.blend != .none;
            if (draw_is_trans) continue;
            const mesh = self.base.meshes.get(@bitCast(qm.mesh_asset)) orelse continue;
            const dcd = if (index < self.draw_custom_data.items.len) self.draw_custom_data.items[index] else DrawCustomData{};
            const custom_desc_opt: ?materials.MaterialDescriptor = if (self.material_registry) |reg|
                (if (qm.material_handle) |mh| reg.getSlotDescriptor(mh) else null)
            else
                null;
            const custom_bindings: []const materials.BindingDesc = if (dcd.bindings_len > 0)
                self.draw_custom_bindings_pool.items[dcd.bindings_start..][0..dcd.bindings_len]
            else if (custom_desc_opt) |d|
                d.bindings
            else
                &.{};
            const is_custom = qm.custom_vs_wgsl != null or qm.custom_fs_wgsl != null or custom_bindings.len > 0;
            if (is_custom) continue;
            const is_skinned = qm.joint_matrices != null and qm.joint_matrices.?.len > 0 and mesh.skin_buffer != null;
            const use_morph = self.canMorph(mesh, qm.morph_weights);
            const want: gpu.RenderPipelineHandle = if (use_morph)
                try g.morphLitPipeline(mat.double_sided, false, false, false, false)
            else if (is_skinned)
                (if (mat.double_sided) g.pbr_skinned_double_sided_no_motion else g.pbr_skinned_opaque_no_motion)
            else if (mat.double_sided)
                g.pbr_double_sided_no_motion
            else
                g.pbr_opaque_no_motion;
            if (active_pipe == null or !active_pipe.?.eql(want)) {
                try rec.setRenderPipeline(want);
                active_pipe = want;
            }

            const store = input.textures;
            const base_v = if (store.get2d(mat.base_color_tex)) |e| e.view else g.white.view;
            const norm_v = if (store.get2d(mat.normal_tex)) |e| e.view else g.flat_normal.view;
            const mr_v = if (store.get2d(mat.metallic_roughness_tex)) |e| e.view else g.white.view;
            const ao_v = if (store.get2d(mat.ao_tex)) |e| e.view else g.white.view;
            const em_v = if (store.get2d(mat.emissive_tex)) |e| e.view else g.white.view;
            const feature_v = self.featureView(g, mat);
            const feature_b = self.featureBuffer(g, mat);
            const mat_group = try groups.get(frame_res.key(&.{ 0x6d01, frame_res.bits(base_v), frame_res.bits(norm_v), frame_res.bits(mr_v), frame_res.bits(ao_v), frame_res.bits(em_v), frame_res.bits(feature_v), frame_res.bits(feature_b) }), .{ .layout = g.l_material, .entries = &.{
                .{ .binding = 0, .resource = .{ .texture_view = base_v } },
                .{ .binding = 32, .resource = .{ .sampler = g.material } },
                .{ .binding = 1, .resource = .{ .texture_view = norm_v } },
                .{ .binding = 33, .resource = .{ .sampler = g.material } },
                .{ .binding = 2, .resource = .{ .texture_view = mr_v } },
                .{ .binding = 34, .resource = .{ .sampler = g.material } },
                .{ .binding = 8, .resource = .{ .texture_view = ao_v } },
                .{ .binding = 40, .resource = .{ .sampler = g.material } },
                .{ .binding = 9, .resource = .{ .texture_view = em_v } },
                .{ .binding = 41, .resource = .{ .sampler = g.material } },
                .{ .binding = 20, .resource = .{ .texture_view = feature_v } },
                .{ .binding = 47, .resource = .{ .sampler = g.material } },
                .{ .binding = 21, .resource = .{ .buffer = .{ .buffer = feature_b, .size = pbr.feature_slot_count * 16 } } },
            } });

            var skin_offset: u32 = 0;
            var skin_count: u32 = 0;
            if (is_skinned and index < self.joint_palette_offsets.items.len) {
                skin_offset = self.joint_palette_offsets.items[index];
                skin_count = @intCast(qm.joint_matrices.?.len);
            }
            const prev_skin = if (index < self.previous_joint_offsets.items.len) self.previous_joint_offsets.items[index] else [2]u32{ 0, 0 };
            const prev_morph = if (index < self.previous_morph_ranges.items.len) self.previous_morph_ranges.items[index] else [2]u32{ 0, 0 };
            const vu = layout.PbrVertUniforms{
                .model = qm.model_matrix,
                .normal_matrix = util.normalMatrixFromModel(qm.model_matrix),
                .mvp = math3d.Mat4.mul(.{ .m = capture_vp }, .{ .m = qm.model_matrix }).m,
                .prev_mvp = math3d.Mat4.mul(.{ .m = capture_vp }, .{ .m = qm.prev_model_matrix }).m,
                .light_vp = .{ lp.light_vps[0].m, lp.light_vps[1].m, lp.light_vps[2].m, lp.light_vps[3].m },
                .shadow_offset = .{ lp.normal_offset_texels, 0, 0, if (qm.motion_history_valid) 1.0 else 0.0 },
                .cascade_texel = lp.cascade_texel_world,
                .to_sun = .{ dl_dir[0], dl_dir[1], dl_dir[2], 0 },
                .skin_info = .{ skin_offset, skin_count, prev_skin[0], prev_skin[1] },
                .morph_info = if (use_morph) .{ qm.morph_weights[0], qm.morph_weights[1], prev_morph[0], prev_morph[1] } else .{ 0, 0, 0, 0 },
            };
            const fu = layout.PbrFragUniforms{
                .camera_pos_fog = .{ self.frame_data.camera_position[0], self.frame_data.camera_position[1], self.frame_data.camera_position[2], if (self.frame_data.fog.enabled) 1.0 else 0.0 },
                .base_color = .{ mat.base_color[0] * qm.tint[0], mat.base_color[1] * qm.tint[1], mat.base_color[2] * qm.tint[2], mat.base_color[3] * qm.tint[3] },
                .emissive_weight = .{ mat.emissive[0], mat.emissive[1], mat.emissive[2], mat.emissive_exposure_weight },
                .mat_params = .{ mat.metallic, mat.roughness, mat.reflectance, mat.ao_strength },
                .mat_flags = .{ if (mat.unlit) 1.0 else 0.0, if (mat.normal_tex != 0) mat.normal_scale else 0.0, lp.shadow_bias, lp.shadows_enabled },
                .ambient_sky = .{ self.frame_data.ambient.color[0] * self.frame_data.ambient.brightness, self.frame_data.ambient.color[1] * self.frame_data.ambient.brightness, self.frame_data.ambient.color[2] * self.frame_data.ambient.brightness, self.frame_data.fog.density },
                .fog_color_start = .{ self.frame_data.fog.color[0], self.frame_data.fog.color[1], self.frame_data.fog.color[2], self.frame_data.fog.start_distance },
                .dir_light_dir = .{ dl_dir[0], dl_dir[1], dl_dir[2], dl_int },
                .dir_light_col = .{ dl_col[0], dl_col[1], dl_col[2], @floatFromInt(p_n) },
                .point_pos = pt_pos,
                .point_col = pt_col,
                .sky_zenith = .{ self.frame_data.sky.sky_tint[0], self.frame_data.sky.sky_tint[1], self.frame_data.sky.sky_tint[2], @floatFromInt(s_n) },
                .sky_horizon = .{ self.frame_data.sky.horizon_tint[0], self.frame_data.sky.horizon_tint[1], self.frame_data.sky.horizon_tint[2], @floatFromInt(layout.ENV_MIPS - 1) },
                .spot_pos = sp_pos,
                .spot_dir = sp_dir,
                .spot_col = sp_col,
                .sh_coeffs = sh_arr,
                .camera_fwd_overlap = .{ self.frame_data.camera_forward[0], self.frame_data.camera_forward[1], self.frame_data.camera_forward[2], lp.cascade_overlap },
                .cascade_splits = lp.cascade_splits,
                .cascade_depth_ranges = lp.cascade_depth_ranges,
                .cascade_texel_world = lp.cascade_texel_world,
                .cluster_factors = .{ lp.z_scale, lp.z_bias, 1.0, if (mat.alpha_mode == .mask) mat.alpha_cutoff else -1.0 },
                .probe_volumetric = .{ @floatFromInt(lp.pr_count), pcss_on, vol_on, self.frame_data.fog.volumetric.scattering },
                .layer_info = .{ @floatFromInt(qm.layers & pbr.ALL_LAYERS), @floatFromInt(lp.sun_layers & pbr.ALL_LAYERS), lp.pre_gain, if (pp.quality.ltc_area_lights and g.ltc != null) 2.0 else if (pp.quality.area_light_quadrature) 1.0 else 0.0 },
                .cascade_info = .{ lp.cascade_count, if (has_dir) dirs[0].pcss_light_size else 0.03, shadow_q.depth_bias_floor_m, if (shadow_q.pcss) 1.0 else 0.0 },
                .surface_ext = .{ mat.transmission, mat.anisotropy, mat.specular_factor, mat.height_scale },
                .uv_offset_scale = .{ mat.uv_offset[0], mat.uv_offset[1], mat.uv_scale[0], mat.uv_scale[1] },
                .uv_rotation = .{ mat.uv_rotation, @floatFromInt(mat.tex_coord), if (mesh.uv1_present) 1 else 0, rectLightSampled(self, mat) },
                .feature_flags = featureFlagsForDraw(self, mat),
                .decal_center = decalCenter(self.frame_data.decal),
                .decal_extents = decalExtents(self.frame_data.decal, self.featureCopied(mat)),
                .surface_ior = .{ mat.ior, 0, mat.thickness, @floatFromInt(@max(mat.height_steps, 1)) },
                .specular_color = .{ mat.specular_color[0], mat.specular_color[1], mat.specular_color[2], @floatFromInt(decalLayerMask(self.frame_data.decal) & pbr.ALL_LAYERS) },
                .decal_tint = decalTint(self.frame_data.decal),
                .transmission_view = .{
                    1,
                    if ((self.featureCopied(mat) & 64) != 0) 1 else 0,
                    if ((self.featureCopied(mat) & 256) != 0) 1 else 0,
                    if ((self.featureCopied(mat) & 512) != 0) 1 else 0,
                },
                .map_uv = layout.packMapUv(mat),
                .anisotropy_frame = .{ mat.anisotropy_rotation, 0, 0, 0 },
            };
            const vs_off = try pushSlot(&self.vs_scratch, self.allocator, vs_stride, std.mem.asBytes(&vu));
            const fs_off = try pushSlot(&self.fs_scratch, self.allocator, fs_stride, std.mem.asBytes(&fu));
            try rec.setBindGroup(0, mat_group, &.{});
            if (use_morph) {
                const morph_group = try self.morphVertexGroup(g, groups, .forward, mesh.morph_buffer.?, mesh.morph_buffer_size);
                try rec.setBindGroup(1, morph_group, &.{vs_off});
            } else if (is_skinned and self.joint_palette_buffer != null) {
                const jbuf = self.joint_palette_buffer.?;
                const skinned_group = try groups.get(frame_res.key(&.{ 0x6d02, frame_res.bits(self.draw_vs.buffer.?), frame_res.bits(jbuf) }), .{
                    .layout = g.l_vs_pbr_skinned,
                    .entries = &.{
                        .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.draw_vs.buffer.?, .offset = 0, .size = @sizeOf(layout.PbrVertUniforms) } } },
                        .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = jbuf, .offset = 0, .size = self.joint_palette_capacity * @sizeOf([16]f32) } } },
                    },
                });
                try rec.setBindGroup(1, skinned_group, &.{vs_off});
            } else {
                try rec.setBindGroup(1, self.draw_vs.group.?, &.{vs_off});
            }
            try rec.setBindGroup(3, self.draw_fs.group.?, &.{fs_off});
            try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
            if (is_skinned or use_morph) {
                try rec.setVertexBuffer(1, mesh.skin_buffer.?, 0, 0);
                try rec.setVertexBuffer(2, mesh.uv1_buffer, 0, 0);
            } else {
                try rec.setVertexBuffer(1, mesh.uv1_buffer, 0, 0);
            }
            try rec.setIndexBuffer(mesh.index_buffer, .uint32, 0, 0);
            try rec.drawIndexed(mesh.index_count, 1, 0, 0, 0);
        }
        try rec.endRenderPass();
    }

    /// The lit pass: opaque draws front to back, then blended draws back to front, into the HDR target.
    fn litPass(self: *PbrRenderer, input: *frame.FrameInput, g: *Gpu, hdr: Target, depth_view: gpu.TextureViewHandle, probe_view: gpu.TextureViewHandle, reuse_depth: bool, motion_needed: bool, prism_frame: ?PrismFrame, lp: LitParams) !void {
        const rec = input.recorder;
        const device = input.device;
        try self.prepareFeatureArrays(input, rec);
        const groups = &self.groups.?;
        const pp = self.frame_data.post_process;
        const dirs = self.frame_data.directional_lights;
        const shadow_q = pp.quality.shadows;
        const tex_w = input.target.width;
        const tex_h = input.target.height;

        var pt_pos: [4][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var pt_col: [4][4]f32 = @splat(.{ 0, 0, 0, 0 });
        const p_n = @min(self.frame_data.point_lights.len, 4);
        for (0..p_n) |i| {
            const pl = self.frame_data.point_lights[i];
            const sc = pl.intensity_lumens / 100.0;
            pt_pos[i] = .{ pl.position[0], pl.position[1], pl.position[2], pl.range };
            pt_col[i] = .{ pl.color[0] * sc, pl.color[1] * sc, pl.color[2] * sc, pl.radius };
        }
        var sp_pos: [2][4]f32 = @splat(.{ 0, 0, 0, 1 });
        var sp_dir: [2][4]f32 = @splat(.{ 0, -1, 0, 0.9 });
        var sp_col: [2][4]f32 = @splat(.{ 0, 0, 0, 0.8 });
        const s_n = @min(self.frame_data.spot_lights.len, 2);
        for (0..s_n) |i| {
            const sl = self.frame_data.spot_lights[i];
            const sc = sl.intensity_lumens / 100.0;
            sp_pos[i] = .{ sl.position[0], sl.position[1], sl.position[2], sl.range };
            sp_dir[i] = .{ sl.direction[0], sl.direction[1], sl.direction[2], @cos(sl.inner_angle_rad) };
            sp_col[i] = .{ sl.color[0] * sc, sl.color[1] * sc, sl.color[2] * sc, @cos(sl.outer_angle_rad) };
        }

        const has_dir = dirs.len > 0;
        const dl_dir: [3]f32 = if (has_dir) .{ -dirs[0].direction[0], -dirs[0].direction[1], -dirs[0].direction[2] } else .{ 0.4, 0.8, 0.45 };
        const dl_col: [3]f32 = if (has_dir) dirs[0].color else .{ 1, 1, 1 };
        const dl_int: f32 = if (has_dir) dirs[0].illuminance_lux / 2500.0 else 0.0;

        var sh_arr: [9][4]f32 = undefined;
        for (0..9) |i| sh_arr[i] = .{ self.sky_sh.coeffs[i][0], self.sky_sh.coeffs[i][1], self.sky_sh.coeffs[i][2], 0.0 };
        sh_arr[0][3] = if (pp.ssao.enabled) 1.0 else 0.0;
        sh_arr[1][3] = 1.0 / @as(f32, @floatFromInt(tex_w));
        sh_arr[2][3] = 1.0 / @as(f32, @floatFromInt(tex_h));
        sh_arr[3][3] = if (pp.contact_shadows.enabled) 1.0 else 0.0;
        sh_arr[4][3] = if (pp.quality.specular_aa) 1.0 else 0.0;
        // 1 = distance-widened filter, 2 = blocker-search PCSS (needs the quality switch as well).
        const pcss_on: f32 = if (has_dir and dirs[0].pcss_enabled) (if (shadow_q.pcss) 2.0 else 1.0) else 0.0;
        const vol_on: f32 = if (lp.volumetric_active) 1.0 else 0.0;

        // Opaque before transparent; transparent back to front, so alpha blending composes correctly.
        self.draw_order.clearRetainingCapacity();
        try self.draw_order.ensureTotalCapacity(self.allocator, self.queued_draws.items.len);
        self.instance_scratch.clearRetainingCapacity();
        self.submission_stats = .{};
        self.submission_stats.instance_buffer_bytes = self.instance_buffer_capacity;
        self.submission_stats.culling_execution_mode = self.pending_culling_mode;
        self.submission_stats.culling_fallback_reason = self.pending_culling_fallback;
        const cam_p = self.frame_data.camera_position;
        for (self.queued_draws.items, 0..) |qm, i| {
            const dx = qm.model_matrix[12] - cam_p[0];
            const dy = qm.model_matrix[13] - cam_p[1];
            const dz = qm.model_matrix[14] - cam_p[2];
            const mesh = self.base.meshes.get(@bitCast(qm.mesh_asset));
            const custom_data = if (i < self.draw_custom_data.items.len) self.draw_custom_data.items[i] else DrawCustomData{};
            const descriptor = if (self.material_registry) |registry|
                (if (qm.material_handle) |handle| registry.getSlotDescriptor(handle) else null)
            else
                null;
            const has_custom_layout = custom_data.bindings_len != 0 or custom_data.resources_len != 0 or
                (if (descriptor) |d| d.bindings.len != 0 else false);
            const has_motion_override = if (descriptor) |d|
                d.compiled_motion_vs_wgsl != null or d.compiled_motion_fs_wgsl != null
            else
                false;
            const batchable = if (mesh) |m|
                !has_custom_layout and !has_motion_override and isBatchCandidate(qm, m.skin_buffer != null, self.screen_on)
            else
                false;
            self.draw_order.appendAssumeCapacity(.{
                .index = @intCast(i),
                .depth = dx * dx + dy * dy + dz * dz,
                .blend = qm.material.alpha_mode == .blend or qm.material.transmission > 0 or qm.pipeline_state.phase == .transparent or qm.pipeline_state.blend != .none,
                .double_sided = qm.material.double_sided or qm.pipeline_state.cull == .none,
                .batchable = batchable,
                .batch_key = if (batchable) batchOrderKey(qm) else 0,
            });
        }
        // `drawOrderLess` ends on the unique draw index, so any correct sort yields this exact order; pdqsort is faster.
        std.mem.sortUnstable(layout.DrawOrderEntry, self.draw_order.items, {}, layout.drawOrderLess);

        var order_index: usize = 0;
        while (order_index < self.draw_order.items.len) {
            const first = self.draw_order.items[order_index];
            var end = order_index + 1;
            if (first.batchable) {
                while (end < self.draw_order.items.len) : (end += 1) {
                    const next = self.draw_order.items[end];
                    if (!next.batchable or next.batch_key != first.batch_key) break;
                    const a = self.queued_draws.items[self.draw_order.items[end - 1].index];
                    const b = self.queued_draws.items[next.index];
                    if (!canBatchDraws(a, b)) break;
                }
            }
            const batch_len = end - order_index;
            if (batch_len > 1) {
                const offset: u32 = @intCast(self.instance_scratch.items.len);
                self.draw_order.items[order_index].batch_len = @intCast(batch_len);
                self.draw_order.items[order_index].instance_offset = offset;
                for (order_index..end) |batch_index| {
                    const draw_index = self.draw_order.items[batch_index].index;
                    const draw = self.queued_draws.items[draw_index];
                    try self.instance_scratch.append(self.allocator, .{
                        .model = draw.model_matrix,
                        .normal_matrix = util.normalMatrixFromModel(draw.model_matrix),
                        .mvp = math3d.Mat4.mul(.{ .m = self.frame_data.view_proj }, .{ .m = draw.model_matrix }).m,
                        .prev_mvp = math3d.Mat4.mul(
                            .{ .m = if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key) self.taa_prev_view_proj else self.frame_data.view_proj },
                            .{ .m = draw.prev_model_matrix },
                        ).m,
                    });
                    if (batch_index != order_index) self.draw_order.items[batch_index].batch_len = 0;
                }
                self.submission_stats.instanced_batches +|= 1;
                self.submission_stats.instanced_objects +|= @intCast(batch_len);
            }
            order_index = end;
        }
        self.submission_stats.visible_objects = @intCast(self.draw_order.items.len);
        if (self.instance_scratch.items.len > 0) {
            const instance_bytes = std.mem.sliceAsBytes(self.instance_scratch.items);
            try self.ensureInstanceBuffer(instance_bytes.len);
            // A static camera and unchanged instances reuse the previous upload. View-dependent mvp
            // bytes change whenever the camera moves, so a moving camera still transmits the payload.
            const planned = try instance_upload.plan(self.allocator, self.instance_uploaded.items, instance_bytes, @sizeOf(layout.PbrInstanceData));
            defer self.allocator.free(planned.spans);
            for (planned.spans) |span| {
                try device.writeBuffer(self.instance_buffer.?, span.offset, instance_bytes[span.offset..][0..span.len]);
            }
            if (planned.bytes > 0 or self.instance_uploaded.items.len != instance_bytes.len) {
                self.instance_uploaded.clearRetainingCapacity();
                try self.instance_uploaded.appendSlice(self.allocator, instance_bytes);
            }
            self.submission_stats.instance_bytes_transmitted = planned.bytes;
            self.submission_stats.instance_buffer_bytes = self.instance_buffer_capacity;
        } else {
            self.instance_uploaded.clearRetainingCapacity();
        }

        // Per-draw uniform buffers must be big enough before recording (their bind groups are referenced below).
        const vs_stride = gpu_objects.slotSize(device, @sizeOf(layout.PbrVertUniforms));
        const fs_stride = gpu_objects.slotSize(device, @sizeOf(layout.PbrFragUniforms));
        const draws = self.queued_draws.items.len;
        // The transmission capture redraws the opaque queue, so reserve a second uniform slot per draw.
        const uniform_slots = @max(draws * 2, 1);
        try self.ensureDrawBuffer(g, &self.draw_vs, g.l_vs_pbr, @sizeOf(layout.PbrVertUniforms), uniform_slots * vs_stride, "pbr vs uniforms");
        try self.ensureDrawBuffer(g, &self.draw_fs, g.l_fs_pbr, @sizeOf(layout.PbrFragUniforms), uniform_slots * fs_stride, "pbr fs uniforms");

        // Collect retired custom pipelines whose submission serial has completed on the GPU.
        self.collectRetiredCustomPipelines(g, self.completed_submission_serial);

        var needs_prepass_copy = false;
        for (self.queued_draws.items) |qm| {
            if (qm.pipeline_state.needs_scene_color or qm.pipeline_state.needs_scene_depth or qm.material.transmission > 0) {
                needs_prepass_copy = true;
                break;
            }
        }
        if (self.depth == null) needs_prepass_copy = false;
        // Prepare prepass copy textures BEFORE acquiring bind groups or beginning any render pass,
        // so resize invalidation never destroys bind groups referenced by recorded commands.
        const prepass_copies = if (needs_prepass_copy) try self.ensurePrepassCopies(self.device.?, tex_w, tex_h) else null;

        const opaque_frame_entries = [_]gpu.BindGroupEntry{
            .{ .binding = 3, .resource = .{ .texture_view = g.shadow_atlas.view } },
            .{ .binding = 35, .resource = .{ .sampler = g.shadow_cmp } },
            .{ .binding = 4, .resource = .{ .texture_view = g.env_prefilter.view } },
            .{ .binding = 36, .resource = .{ .sampler = g.ibl } },
            .{ .binding = 5, .resource = .{ .texture_view = g.brdf_lut.view } },
            .{ .binding = 37, .resource = .{ .sampler = g.linear } },
            .{ .binding = 6, .resource = .{ .texture_view = lp.ssao_view } },
            .{ .binding = 38, .resource = .{ .sampler = g.linear } },
            .{ .binding = 7, .resource = .{ .texture_view = g.local_shadow.view } },
            .{ .binding = 39, .resource = .{ .sampler = g.shadow_cmp } },
            .{ .binding = 10, .resource = .{ .texture_view = g.shadow_atlas.view } },
            .{ .binding = 42, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 11, .resource = .{ .texture_view = g.local_shadow.view } },
            .{ .binding = 43, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 12, .resource = .{ .texture_view = probe_view } },
            .{ .binding = 44, .resource = .{ .sampler = g.ibl } },
            .{ .binding = 13, .resource = .{ .texture_view = if (g.ltc) |l| l.view else g.black.view } },
            .{ .binding = 45, .resource = .{ .sampler = g.nearest } },
            .{ .binding = 14, .resource = .{ .buffer = .{ .buffer = g.cluster_lights } } },
            .{ .binding = 15, .resource = .{ .buffer = .{ .buffer = g.cluster_grid } } },
            .{ .binding = 16, .resource = .{ .buffer = .{ .buffer = g.cluster_indices } } },
            .{ .binding = 17, .resource = .{ .buffer = .{ .buffer = g.local_shadow_buf } } },
            .{ .binding = 18, .resource = .{ .texture_view = g.black.view } },
            .{ .binding = 46, .resource = .{ .sampler = g.linear } },
            .{ .binding = 19, .resource = .{ .texture_view = g.shadow_atlas.view } },
        };
        const opaque_frame_key = frame_res.key(&.{ 0xf4a3, frame_res.bits(lp.ssao_view), frame_res.bits(probe_view) });
        const frame_group = try groups.get(opaque_frame_key, .{ .layout = g.l_frame, .entries = &opaque_frame_entries });
        var active_frame_entries: []const gpu.BindGroupEntry = &opaque_frame_entries;
        var active_frame_key: u64 = opaque_frame_key;
        var active_frame_group: gpu.BindGroupHandle = frame_group;

        // With screen transport the lit pass also writes surface/diffuse/specular metadata; they start as "no data".
        var lit_attachments: [5]gpu.ColorAttachment = undefined;
        lit_attachments[0] = .{ .target = .{ .view = hdr.view }, .load = .load };
        var lit_attachment_count: usize = 1;
        const transport: ?Gpu.Screen = if (self.screen_on) g.screen_gpu.? else null;
        if (self.screen_on) {
            const sc = self.screen.?;
            lit_attachments[1] = .{ .target = .{ .view = sc.surface.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = -1, .a = 0 } };
            lit_attachments[2] = .{ .target = .{ .view = sc.diffuse.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
            lit_attachments[3] = .{ .target = .{ .view = sc.specular.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
            lit_attachments[4] = .{ .target = .{ .view = self.motion_vectors.?.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
            lit_attachment_count = 5;
        } else if (motion_needed) {
            lit_attachments[1] = .{ .target = .{ .view = self.motion_vectors.?.view }, .load = .clear, .clear_value = .{ .r = 0, .g = 0, .b = 0, .a = 0 } };
            lit_attachment_count = 2;
        }
        try rec.beginRenderPass(.{
            .label = "pbr lit",
            .color_attachments = lit_attachments[0..lit_attachment_count],
            // Reusing the prepass depth relies on both passes producing identical depth (same MVP, invariant
            // position, same alpha-mask discard) and on the less-or-equal pipelines.
            .depth = .{ .view = depth_view, .depth_load = if (reuse_depth) .load else .clear },
        });
        try rec.setViewport(0, 0, @floatFromInt(tex_w), @floatFromInt(tex_h));
        try rec.setBindGroup(2, active_frame_group, &.{});
        var group2_custom = false;
        var lit_open = true;
        var plugin_cursor: usize = 0;
        var plugin_count: usize = 0;
        var plugin_context: ?prism.RenderExtensionContext = null;
        if (prism_frame) |active| if (self.prism_service) |service| {
            plugin_context = self.extensionContext(input, active, .before_bloom, hdr, depth_view);
            plugin_count = try service.prepareTransparent(&plugin_context.?);
        };

        var trans_attachments: [5]gpu.ColorAttachment = undefined;
        for ([2]bool{ false, true }) |pass_is_transparent| {
            var trans_frame_entries: [25]gpu.BindGroupEntry = opaque_frame_entries;
            if (pass_is_transparent) {
                if (!needs_prepass_copy) break;
                if (lit_open) {
                    try rec.endRenderPass();
                    lit_open = false;
                }
                const copies = prepass_copies.?;
                try rec.copyTextureToTexture(.{ .texture = self.depth.?.texture }, .{ .texture = copies.depth.texture }, .{ .width = tex_w, .height = tex_h });
                try self.recordTransmissionCapture(input, g, copies.color, probe_view, frame_group, lp, vs_stride, fs_stride);
                trans_frame_entries[22] = .{ .binding = 18, .resource = .{ .texture_view = copies.color.view } };
                trans_frame_entries[24] = .{ .binding = 19, .resource = .{ .texture_view = copies.depth.view } };
                const trans_frame_key = frame_res.key(&.{
                    0xf4a4,
                    frame_res.bits(lp.ssao_view),
                    frame_res.bits(probe_view),
                    frame_res.bits(copies.color.view),
                    frame_res.bits(copies.depth.view),
                });
                const trans_frame_group = try groups.get(trans_frame_key, .{ .layout = g.l_frame, .entries = &trans_frame_entries });
                active_frame_entries = &trans_frame_entries;
                active_frame_key = trans_frame_key;
                active_frame_group = trans_frame_group;
                for (0..lit_attachment_count) |ai| {
                    trans_attachments[ai] = .{ .target = lit_attachments[ai].target, .load = .load };
                }
                try rec.beginRenderPass(.{
                    .label = "pbr lit transparent",
                    .color_attachments = trans_attachments[0..lit_attachment_count],
                    .depth = .{ .view = depth_view, .depth_load = .load },
                });
                try rec.setViewport(0, 0, @floatFromInt(tex_w), @floatFromInt(tex_h));
                try rec.setBindGroup(2, active_frame_group, &.{});
                group2_custom = false;
                lit_open = true;
            }

            var active_pipe: ?gpu.RenderPipelineHandle = null;
            for (self.draw_order.items) |entry| {
                if (entry.batch_len == 0) continue;
                const qm = self.queued_draws.items[entry.index];
                const mat = qm.material;
                const is_instanced = entry.batch_len > 1;
                const draw_is_trans = mat.alpha_mode == .blend or mat.transmission > 0 or qm.pipeline_state.phase == .transparent or qm.pipeline_state.blend != .none;
                if (needs_prepass_copy and draw_is_trans != pass_is_transparent) continue;
                // Blend draws stay in the first lit pass when no scene-color copy is required.
                // Interleave plugin items there as well; otherwise leftover plugins draw after every glass.
                const interleave_plugins = draw_is_trans and (!needs_prepass_copy or pass_is_transparent);
                if (interleave_plugins and plugin_context != null and plugin_cursor < plugin_count) {
                    const engine_depth = prism.draw_phase.cameraDepth(
                        .{ qm.model_matrix[12], qm.model_matrix[13], qm.model_matrix[14] },
                        self.frame_data.camera_position,
                        self.frame_data.camera_forward,
                    );
                    const service = self.prism_service.?;
                    while (plugin_cursor < plugin_count and service.transparentDepth(plugin_cursor, &plugin_context.?) > engine_depth) {
                        if (lit_open) {
                            try rec.endRenderPass();
                            lit_open = false;
                        }
                        try service.recordTransparentSlice(&plugin_context.?, plugin_cursor, plugin_cursor + 1);
                        plugin_cursor += 1;
                    }
                    if (!lit_open) {
                        // The first lit pass never fills `trans_attachments`. Reopening it with those
                        // undefined views is an InvalidHandle. Reload the live lit targets instead.
                        for (0..lit_attachment_count) |ai| {
                            trans_attachments[ai] = .{ .target = lit_attachments[ai].target, .load = .load };
                        }
                        try rec.beginRenderPass(.{
                            .label = "pbr lit transparent",
                            .color_attachments = trans_attachments[0..lit_attachment_count],
                            .depth = .{ .view = depth_view, .depth_load = .load },
                        });
                        try rec.setViewport(0, 0, @floatFromInt(tex_w), @floatFromInt(tex_h));
                        try rec.setBindGroup(2, active_frame_group, &.{});
                        active_pipe = null;
                        group2_custom = false;
                        lit_open = true;
                    }
                }
                const mesh = self.base.meshes.get(@bitCast(qm.mesh_asset)) orelse continue;
                const is_skinned = qm.joint_matrices != null and qm.joint_matrices.?.len > 0 and mesh.skin_buffer != null;
                const dcd = if (entry.index < self.draw_custom_data.items.len) self.draw_custom_data.items[entry.index] else DrawCustomData{};
                const custom_desc_opt: ?materials.MaterialDescriptor = if (self.material_registry) |reg|
                    (if (qm.material_handle) |mh| reg.getSlotDescriptor(mh) else null)
                else
                    null;
                const custom_bindings: []const materials.BindingDesc = if (dcd.bindings_len > 0)
                    self.draw_custom_bindings_pool.items[dcd.bindings_start..][0..dcd.bindings_len]
                else if (custom_desc_opt) |d|
                    d.bindings
                else
                    &.{};
                const custom_bindings_hash = Gpu.hashBindings(custom_bindings);
                const custom_resources: []const materials.CustomResourceBinding = if (dcd.resources_len > 0)
                    self.draw_custom_resources_pool.items[dcd.resources_start..][0..dcd.resources_len]
                else
                    &.{};
                const has_motion_shader = self.motion_vectors != null and
                    (if (custom_desc_opt) |d| d.compiled_motion_vs_wgsl != null or d.compiled_motion_fs_wgsl != null else false);
                const is_custom = qm.custom_vs_wgsl != null or qm.custom_fs_wgsl != null or
                    custom_bindings.len > 0 or has_motion_shader;
                // Custom vertex/binding paths keep their own pipelines and draw the mesh undeformed.
                const use_morph = !is_custom and !is_instanced and self.canMorph(mesh, qm.morph_weights);
                const want: gpu.RenderPipelineHandle = if (is_custom) blk: {
                    // The motion variant is rendered with the color pass into the
                    // motion attachment. Its shaders must match that MRT layout.
                    const motion_desc = if (self.motion_vectors != null) custom_desc_opt else null;
                    const motion_vs = if (motion_desc) |d| d.compiled_motion_vs_wgsl else null;
                    const motion_fs = if (motion_desc) |d| d.compiled_motion_fs_wgsl else null;
                    const vs_entry = if (motion_vs != null)
                        motion_desc.?.shaders.motion_vertex_entry
                    else if (!std.mem.eql(u8, qm.vertex_entry, "main"))
                        qm.vertex_entry
                    else if (custom_desc_opt) |d|
                        d.shaders.vertex_entry
                    else
                        qm.vertex_entry;
                    const fs_entry = if (motion_fs != null)
                        motion_desc.?.shaders.motion_fragment_entry
                    else if (!std.mem.eql(u8, qm.fragment_entry, "main"))
                        qm.fragment_entry
                    else if (custom_desc_opt) |d|
                        d.shaders.fragment_entry
                    else
                        qm.fragment_entry;
                    var variant_hash = std.hash.Wyhash.init(qm.spec_key_hash);
                    if (motion_vs) |src| variant_hash.update(src);
                    if (motion_fs) |src| variant_hash.update(src);
                    break :blk (try self.resolveCustomPipeline(g, .{
                        .material_type_id = qm.material_type_id,
                        .spec_key_hash = if (motion_vs != null or motion_fs != null) variant_hash.final() else qm.spec_key_hash,
                        .pass_kind = if (transport != null) .screen_transport else .forward,
                        .vs_wgsl = motion_vs orelse qm.custom_vs_wgsl,
                        .fs_wgsl = motion_fs orelse qm.custom_fs_wgsl,
                        .vertex_entry = vs_entry,
                        .fragment_entry = fs_entry,
                        .bindings = custom_bindings,
                        .bindings_hash = custom_bindings_hash,
                        .pipeline_state = qm.pipeline_state,
                        .double_sided_fallback = mat.double_sided,
                        .blend_fallback = mat.alpha_mode == .blend,
                        .reuse_depth = reuse_depth,
                        .is_skinned = is_skinned,
                        .transport = transport != null,
                        .motion_vectors = self.motion_vectors != null,
                        .instanced = is_instanced,
                    })).?;
                } else if (use_morph)
                    // Same render state as the matching skinned pipeline below (blend is double sided, never reuses depth).
                    try g.morphLitPipeline(
                        mat.alpha_mode == .blend or mat.double_sided,
                        mat.alpha_mode == .blend,
                        mat.alpha_mode != .blend and reuse_depth,
                        transport != null,
                        transport != null or self.motion_vectors != null,
                    )
                else if (is_instanced)
                    (if (self.motion_vectors != null)
                        (if (mat.double_sided)
                            (if (reuse_depth) g.pbr_instanced_reuse_double_sided else g.pbr_instanced_double_sided)
                        else
                            (if (reuse_depth) g.pbr_instanced_reuse else g.pbr_instanced_opaque))
                    else if (mat.double_sided)
                        (if (reuse_depth) g.pbr_instanced_reuse_double_sided_no_motion else g.pbr_instanced_double_sided_no_motion)
                    else
                        (if (reuse_depth) g.pbr_instanced_reuse_no_motion else g.pbr_instanced_opaque_no_motion))
                else if (transport) |t|
                    (if (is_skinned)
                        (if (mat.alpha_mode == .blend)
                            t.pbr_skinned_blend
                        else if (mat.double_sided)
                            (if (reuse_depth) t.pbr_skinned_reuse_double_sided else t.pbr_skinned_double_sided)
                        else
                            (if (reuse_depth) t.pbr_skinned_reuse else t.pbr_skinned_opaque))
                    else
                        (if (mat.alpha_mode == .blend)
                            t.pbr_blend
                        else if (mat.double_sided)
                            (if (reuse_depth) t.pbr_reuse_double_sided else t.pbr_double_sided)
                        else
                            (if (reuse_depth) t.pbr_reuse else t.pbr_opaque)))
                else if (is_skinned)
                    (if (self.motion_vectors != null)
                        (if (mat.alpha_mode == .blend)
                            g.pbr_skinned_blend
                        else if (mat.double_sided)
                            (if (reuse_depth) g.pbr_skinned_reuse_double_sided else g.pbr_skinned_double_sided)
                        else
                            (if (reuse_depth) g.pbr_skinned_reuse else g.pbr_skinned_opaque))
                    else
                        (if (mat.alpha_mode == .blend)
                            g.pbr_skinned_blend_no_motion
                        else if (mat.double_sided)
                            (if (reuse_depth) g.pbr_skinned_reuse_double_sided_no_motion else g.pbr_skinned_double_sided_no_motion)
                        else
                            (if (reuse_depth) g.pbr_skinned_reuse_no_motion else g.pbr_skinned_opaque_no_motion)))
                else if (self.motion_vectors != null) blk: {
                    if (mat.alpha_mode == .blend) break :blk g.pbr_blend;
                    if (mat.double_sided) break :blk if (reuse_depth) g.pbr_reuse_double_sided else g.pbr_double_sided;
                    break :blk if (reuse_depth) g.pbr_reuse else g.pbr_opaque;
                } else blk: {
                    if (mat.alpha_mode == .blend) break :blk g.pbr_blend_no_motion;
                    if (mat.double_sided) break :blk if (reuse_depth) g.pbr_reuse_double_sided_no_motion else g.pbr_double_sided_no_motion;
                    break :blk if (reuse_depth) g.pbr_reuse_no_motion else g.pbr_opaque_no_motion;
                };
                if (active_pipe == null or !active_pipe.?.eql(want)) {
                    try rec.setRenderPipeline(want);
                    active_pipe = want;
                }
                const store = input.textures;
                const base_v = if (store.get2d(mat.base_color_tex)) |e| e.view else g.white.view;
                const norm_v = if (store.get2d(mat.normal_tex)) |e| e.view else g.flat_normal.view;
                const mr_v = if (store.get2d(mat.metallic_roughness_tex)) |e| e.view else g.white.view;
                const ao_v = if (store.get2d(mat.ao_tex)) |e| e.view else g.white.view;
                const em_v = if (store.get2d(mat.emissive_tex)) |e| e.view else g.white.view;
                const feature_v = self.featureView(g, mat);
                const feature_b = self.featureBuffer(g, mat);
                const custom_slot = if (is_custom and entry.index < self.custom_slots.items.len) self.custom_slots.items[entry.index] else CustomUniformSlot{};
                const mat_group = if (is_custom and custom_bindings.len == 0)
                    try groups.get(frame_res.key(&.{
                        0x6d03,
                        frame_res.bits(base_v),
                        frame_res.bits(norm_v),
                        frame_res.bits(mr_v),
                        frame_res.bits(ao_v),
                        frame_res.bits(em_v),
                        frame_res.bits(feature_v),
                        frame_res.bits(feature_b),
                        frame_res.bits(self.custom_ubo orelse g.dummy_ubo),
                        custom_slot.binding_size,
                    }), .{ .layout = g.l_material_custom, .entries = &.{
                        .{ .binding = 0, .resource = .{ .texture_view = base_v } },
                        .{ .binding = 32, .resource = .{ .sampler = g.material } },
                        .{ .binding = 1, .resource = .{ .texture_view = norm_v } },
                        .{ .binding = 33, .resource = .{ .sampler = g.material } },
                        .{ .binding = 2, .resource = .{ .texture_view = mr_v } },
                        .{ .binding = 34, .resource = .{ .sampler = g.material } },
                        .{ .binding = 8, .resource = .{ .texture_view = ao_v } },
                        .{ .binding = 40, .resource = .{ .sampler = g.material } },
                        .{ .binding = 9, .resource = .{ .texture_view = em_v } },
                        .{ .binding = 41, .resource = .{ .sampler = g.material } },
                        .{ .binding = 20, .resource = .{ .texture_view = feature_v } },
                        .{ .binding = 47, .resource = .{ .sampler = g.material } },
                        .{ .binding = 21, .resource = .{ .buffer = .{ .buffer = feature_b, .size = pbr.feature_slot_count * 16 } } },
                        .{ .binding = 3, .resource = .{ .buffer = .{ .buffer = self.custom_ubo orelse g.dummy_ubo, .offset = 0, .size = if (self.custom_ubo != null) custom_slot.binding_size else 64 } } },
                    } })
                else if (is_custom)
                    try self.resolveCustomGroup0(
                        g,
                        groups,
                        store,
                        custom_bindings_hash,
                        custom_bindings,
                        custom_resources,
                        dcd.resources_start,
                        base_v,
                        norm_v,
                        mr_v,
                        ao_v,
                        em_v,
                        feature_v,
                        feature_b,
                        custom_slot.binding_size,
                    )
                else
                    try groups.get(frame_res.key(&.{ 0x6d01, frame_res.bits(base_v), frame_res.bits(norm_v), frame_res.bits(mr_v), frame_res.bits(ao_v), frame_res.bits(em_v), frame_res.bits(feature_v), frame_res.bits(feature_b) }), .{ .layout = g.l_material, .entries = &.{
                        .{ .binding = 0, .resource = .{ .texture_view = base_v } },
                        .{ .binding = 32, .resource = .{ .sampler = g.material } },
                        .{ .binding = 1, .resource = .{ .texture_view = norm_v } },
                        .{ .binding = 33, .resource = .{ .sampler = g.material } },
                        .{ .binding = 2, .resource = .{ .texture_view = mr_v } },
                        .{ .binding = 34, .resource = .{ .sampler = g.material } },
                        .{ .binding = 8, .resource = .{ .texture_view = ao_v } },
                        .{ .binding = 40, .resource = .{ .sampler = g.material } },
                        .{ .binding = 9, .resource = .{ .texture_view = em_v } },
                        .{ .binding = 41, .resource = .{ .sampler = g.material } },
                        .{ .binding = 20, .resource = .{ .texture_view = feature_v } },
                        .{ .binding = 47, .resource = .{ .sampler = g.material } },
                        .{ .binding = 21, .resource = .{ .buffer = .{ .buffer = feature_b, .size = pbr.feature_slot_count * 16 } } },
                    } });

                var skin_offset: u32 = 0;
                var skin_count: u32 = 0;
                if (is_skinned) {
                    const jm = qm.joint_matrices.?;
                    skin_offset = self.joint_palette_offsets.items[entry.index];
                    skin_count = @intCast(jm.len);
                }
                const vu = layout.PbrVertUniforms{
                    .model = qm.model_matrix,
                    .normal_matrix = util.normalMatrixFromModel(qm.model_matrix),
                    .mvp = math3d.Mat4.mul(.{ .m = self.frame_data.view_proj }, .{ .m = qm.model_matrix }).m,
                    .prev_mvp = math3d.Mat4.mul(
                        .{ .m = if (self.motion_history_valid and self.previous_camera_key == self.frame_data.camera_key) self.taa_prev_view_proj else self.frame_data.view_proj },
                        .{ .m = qm.prev_model_matrix },
                    ).m,
                    .light_vp = .{ lp.light_vps[0].m, lp.light_vps[1].m, lp.light_vps[2].m, lp.light_vps[3].m },
                    .shadow_offset = .{ lp.normal_offset_texels, 0, 0, if (qm.motion_history_valid) 1.0 else 0.0 },
                    .cascade_texel = lp.cascade_texel_world,
                    .to_sun = .{ dl_dir[0], dl_dir[1], dl_dir[2], 0 },
                    .skin_info = .{ skin_offset, skin_count, self.previous_joint_offsets.items[entry.index][0], self.previous_joint_offsets.items[entry.index][1] },
                    .morph_info = if (use_morph) .{
                        qm.morph_weights[0],
                        qm.morph_weights[1],
                        self.previous_morph_ranges.items[entry.index][0],
                        self.previous_morph_ranges.items[entry.index][1],
                    } else .{ 0, 0, 0, 0 },
                };
                sh_arr[5][3] = if (mat.alpha_mode == .blend) 1.0 else 0.0;
                const fu = layout.PbrFragUniforms{
                    .camera_pos_fog = .{ self.frame_data.camera_position[0], self.frame_data.camera_position[1], self.frame_data.camera_position[2], if (self.frame_data.fog.enabled) 1.0 else 0.0 },
                    .base_color = .{ mat.base_color[0] * qm.tint[0], mat.base_color[1] * qm.tint[1], mat.base_color[2] * qm.tint[2], mat.base_color[3] * qm.tint[3] },
                    .emissive_weight = .{ mat.emissive[0], mat.emissive[1], mat.emissive[2], mat.emissive_exposure_weight },
                    .mat_params = .{ mat.metallic, mat.roughness, mat.reflectance, mat.ao_strength },
                    .mat_flags = .{ if (mat.unlit) 1.0 else 0.0, if (mat.normal_tex != 0) mat.normal_scale else 0.0, lp.shadow_bias, lp.shadows_enabled },
                    .ambient_sky = .{ self.frame_data.ambient.color[0] * self.frame_data.ambient.brightness, self.frame_data.ambient.color[1] * self.frame_data.ambient.brightness, self.frame_data.ambient.color[2] * self.frame_data.ambient.brightness, self.frame_data.fog.density },
                    .fog_color_start = .{ self.frame_data.fog.color[0], self.frame_data.fog.color[1], self.frame_data.fog.color[2], self.frame_data.fog.start_distance },
                    .dir_light_dir = .{ dl_dir[0], dl_dir[1], dl_dir[2], dl_int },
                    .dir_light_col = .{ dl_col[0], dl_col[1], dl_col[2], @floatFromInt(p_n) },
                    .point_pos = pt_pos,
                    .point_col = pt_col,
                    .sky_zenith = .{ self.frame_data.sky.sky_tint[0], self.frame_data.sky.sky_tint[1], self.frame_data.sky.sky_tint[2], @floatFromInt(s_n) },
                    .sky_horizon = .{ self.frame_data.sky.horizon_tint[0], self.frame_data.sky.horizon_tint[1], self.frame_data.sky.horizon_tint[2], @floatFromInt(layout.ENV_MIPS - 1) },
                    .spot_pos = sp_pos,
                    .spot_dir = sp_dir,
                    .spot_col = sp_col,
                    .sh_coeffs = sh_arr,
                    .camera_fwd_overlap = .{ self.frame_data.camera_forward[0], self.frame_data.camera_forward[1], self.frame_data.camera_forward[2], lp.cascade_overlap },
                    .cascade_splits = lp.cascade_splits,
                    .cascade_depth_ranges = lp.cascade_depth_ranges,
                    .cascade_texel_world = lp.cascade_texel_world,
                    .cluster_factors = .{ lp.z_scale, lp.z_bias, 1.0, if (mat.alpha_mode == .mask) mat.alpha_cutoff else -1.0 },
                    .probe_volumetric = .{ @floatFromInt(lp.pr_count), pcss_on, vol_on, self.frame_data.fog.volumetric.scattering },
                    .layer_info = .{ @floatFromInt(qm.layers & pbr.ALL_LAYERS), @floatFromInt(lp.sun_layers & pbr.ALL_LAYERS), lp.pre_gain, if (pp.quality.ltc_area_lights and g.ltc != null) 2.0 else if (pp.quality.area_light_quadrature) 1.0 else 0.0 },
                    .cascade_info = .{ lp.cascade_count, if (has_dir) dirs[0].pcss_light_size else 0.03, shadow_q.depth_bias_floor_m, if (shadow_q.pcss) 1.0 else 0.0 },
                    .surface_ext = .{ mat.transmission, mat.anisotropy, mat.specular_factor, mat.height_scale },
                    .uv_offset_scale = .{ mat.uv_offset[0], mat.uv_offset[1], mat.uv_scale[0], mat.uv_scale[1] },
                    .uv_rotation = .{ mat.uv_rotation, @floatFromInt(mat.tex_coord), if (mesh.uv1_present) 1 else 0, rectLightSampled(self, mat) },
                    .feature_flags = featureFlagsForDraw(self, mat),
                    .decal_center = decalCenter(self.frame_data.decal),
                    .decal_extents = decalExtents(self.frame_data.decal, self.featureCopied(mat)),
                    .surface_ior = .{ mat.ior, if (pass_is_transparent and needs_prepass_copy) 1 else 0, mat.thickness, @floatFromInt(@max(mat.height_steps, 1)) },
                    .specular_color = .{ mat.specular_color[0], mat.specular_color[1], mat.specular_color[2], @floatFromInt(decalLayerMask(self.frame_data.decal) & pbr.ALL_LAYERS) },
                    .decal_tint = decalTint(self.frame_data.decal),
                    .transmission_view = .{
                        if (needs_prepass_copy) @floatFromInt(pbr.transmission_capture_expand) else 1,
                        if ((self.featureCopied(mat) & 64) != 0) 1 else 0,
                        if ((self.featureCopied(mat) & 256) != 0) 1 else 0,
                        if ((self.featureCopied(mat) & 512) != 0) 1 else 0,
                    },
                    .map_uv = layout.packMapUv(mat),
                    .anisotropy_frame = .{ mat.anisotropy_rotation, 0, 0, 0 },
                };
                const vs_off = try pushSlot(&self.vs_scratch, self.allocator, vs_stride, std.mem.asBytes(&vu));
                const fs_off = try pushSlot(&self.fs_scratch, self.allocator, fs_stride, std.mem.asBytes(&fu));
                if (is_custom) {
                    var has_g0_b3 = false;
                    for (custom_bindings) |b| {
                        if (b.group == 0 and b.binding == 3) {
                            has_g0_b3 = true;
                            break;
                        }
                    }
                    if (!has_g0_b3 or self.custom_ubo != null) {
                        try rec.setBindGroup(0, mat_group, &.{custom_slot.offset});
                    } else {
                        try rec.setBindGroup(0, mat_group, &.{});
                    }
                } else {
                    try rec.setBindGroup(0, mat_group, &.{});
                }

                var has_g1_custom = false;
                var has_g2_custom = false;
                var has_g3_custom = false;
                if (is_custom) {
                    for (custom_bindings) |b| {
                        if (b.group == 1) has_g1_custom = true;
                        if (b.group == 2) has_g2_custom = true;
                        if (b.group == 3) has_g3_custom = true;
                    }
                }
                if (has_g2_custom) {
                    const g2 = try self.resolveCustomGroup2Lit(
                        g,
                        groups,
                        store,
                        custom_bindings_hash,
                        custom_bindings,
                        custom_resources,
                        active_frame_entries,
                        active_frame_key,
                    );
                    try rec.setBindGroup(2, g2, &.{});
                    group2_custom = true;
                } else if (group2_custom) {
                    try rec.setBindGroup(2, active_frame_group, &.{});
                    group2_custom = false;
                }

                if (is_instanced) {
                    const instance_buffer = self.instance_buffer.?;
                    const instance_group = try groups.get(frame_res.key(&.{
                        0x6d04,
                        frame_res.bits(self.draw_vs.buffer.?),
                        frame_res.bits(instance_buffer),
                        self.instance_buffer_capacity,
                    }), .{
                        .layout = g.l_vs_pbr_instanced,
                        .entries = &.{
                            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.draw_vs.buffer.?, .size = @sizeOf(layout.PbrVertUniforms) } } },
                            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = instance_buffer, .size = self.instance_buffer_capacity } } },
                        },
                    });
                    try rec.setBindGroup(1, instance_group, &.{vs_off});
                } else if (has_g1_custom) {
                    const g1 = try self.resolveCustomGroup1Lit(
                        g,
                        groups,
                        store,
                        custom_bindings_hash,
                        custom_bindings,
                        custom_resources,
                        is_skinned and self.joint_palette_buffer != null,
                        self.joint_palette_buffer,
                    );
                    try rec.setBindGroup(1, g1, &.{vs_off});
                } else if (use_morph) {
                    const morph_group = try self.morphVertexGroup(g, groups, .forward, mesh.morph_buffer.?, mesh.morph_buffer_size);
                    try rec.setBindGroup(1, morph_group, &.{vs_off});
                } else if (is_skinned and self.joint_palette_buffer != null) {
                    const jbuf = self.joint_palette_buffer.?;
                    const skinned_group = try groups.get(frame_res.key(&.{ 0x6d02, frame_res.bits(self.draw_vs.buffer.?), frame_res.bits(jbuf) }), .{
                        .layout = g.l_vs_pbr_skinned,
                        .entries = &.{
                            .{ .binding = 0, .resource = .{ .buffer = .{ .buffer = self.draw_vs.buffer.?, .offset = 0, .size = @sizeOf(layout.PbrVertUniforms) } } },
                            .{ .binding = 1, .resource = .{ .buffer = .{ .buffer = jbuf, .offset = 0, .size = self.joint_palette_capacity * @sizeOf([16]f32) } } },
                        },
                    });
                    try rec.setBindGroup(1, skinned_group, &.{vs_off});
                } else {
                    try rec.setBindGroup(1, self.draw_vs.group.?, &.{vs_off});
                }
                const g3 = if (has_g3_custom)
                    try self.resolveCustomGroup3Lit(g, groups, store, custom_bindings_hash, custom_bindings, custom_resources)
                else
                    self.draw_fs.group.?;
                try rec.setBindGroup(3, g3, &.{fs_off});
                try rec.setVertexBuffer(0, mesh.vertex_buffer, 0, 0);
                if (is_skinned or use_morph) {
                    try rec.setVertexBuffer(1, mesh.skin_buffer.?, 0, 0);
                    try rec.setVertexBuffer(2, mesh.uv1_buffer, 0, 0);
                } else {
                    try rec.setVertexBuffer(1, mesh.uv1_buffer, 0, 0);
                }
                try rec.setIndexBuffer(mesh.index_buffer, .uint32, 0, 0);
                try rec.drawIndexed(mesh.index_count, entry.batch_len, 0, 0, entry.instance_offset);
                self.submission_stats.recorded_draw_calls +|= 1;
                self.submission_stats.submitted_triangles +|= @as(u64, mesh.index_count / 3) * entry.batch_len;
            }
        }
        if (plugin_context) |*context| if (plugin_cursor < plugin_count) {
            if (lit_open) {
                try rec.endRenderPass();
                lit_open = false;
            }
            try self.prism_service.?.recordTransparentSlice(context, plugin_cursor, plugin_count);
        };
        if (lit_open) try rec.endRenderPass();
        self.joint_palette_scratch.clearRetainingCapacity();
        try self.flushScratch(g, &self.draw_vs, &self.vs_scratch, g.l_vs_pbr, @sizeOf(layout.PbrVertUniforms), "pbr vs uniforms");
        try self.flushScratch(g, &self.draw_fs, &self.fs_scratch, g.l_fs_pbr, @sizeOf(layout.PbrFragUniforms), "pbr fs uniforms");
        self.submission_stats.camera_key = self.frame_data.camera_key;
        if (self.timing_sink) |sink| if (sink.submission) |publish| publish(sink.ctx, self.submission_stats);
    }
};

test "SHD-01: dispatchComputeImpl queues ComputeDispatchDesc and validates pipeline and shader" {
    const allocator = std.testing.allocator;
    var r3d = base.Renderer3D.init(allocator);
    defer r3d.deinit();
    var pbr_renderer = try PbrRenderer.init(allocator, &r3d);
    defer pbr_renderer.deinit();

    const resources = [_]materials.CustomResourceBinding{
        .{ .group = 0, .binding = 0, .kind = .storage_buffer, .buffer_index = 1, .buffer_generation = 2 },
        .{ .group = 0, .binding = 1, .kind = .storage_texture, .texture_id = 11 },
        .{ .group = 0, .binding = 2, .kind = .sampled_texture, .texture_id = 22 },
        .{ .group = 0, .binding = 3, .kind = .sampler, .sampler_id = 33 },
        .{ .group = 0, .binding = 4, .kind = .uniform_bytes, .uniform_bytes = "abcd" },
    };
    const valid_pipe = materials.ComputePipelineDesc{
        .name = "test_compute",
        .shader = .{
            .shader = .{ .id = 1, .revision = 1 },
            .compiled_cs_wgsl = "@compute @workgroup_size(1) fn cs_main() {}",
        },
    };

    if (@hasField(materials.ComputeDispatchDesc, "pipeline")) {
        try std.testing.expectError(error.MissingComputePipeline, pbr_renderer.dispatchComputeImpl(materials.ComputeDispatchDesc{
            .pipeline = null,
        }));
        var no_shader_pipe = valid_pipe;
        no_shader_pipe.shader.compiled_cs_wgsl = null;
        try std.testing.expectError(error.MissingComputeShader, pbr_renderer.dispatchComputeImpl(materials.ComputeDispatchDesc{
            .pipeline = no_shader_pipe,
        }));
        try pbr_renderer.dispatchComputeImpl(materials.ComputeDispatchDesc{
            .pipeline = valid_pipe,
            .workgroups = .{ 2, 3, 4 },
            .resources = &resources,
        });
    } else {
        try std.testing.expectError(error.MissingComputePipeline, pbr_renderer.dispatchComputeImpl(materials.ComputeDispatchDesc{}));
        try pbr_renderer.dispatchComputeImpl(.{
            .pipeline = valid_pipe,
            .dispatch = materials.ComputeDispatchDesc{ .workgroups = .{ 2, 3, 4 } },
            .resources = &resources,
        });
    }

    try std.testing.expectEqual(@as(usize, 1), pbr_renderer.queued_compute_dispatches.items.len);
    const queued = pbr_renderer.queued_compute_dispatches.items[0];
    try std.testing.expectEqual(@as(usize, 5), queued.resources.len);
    try std.testing.expectEqual(shader_buffer.ShaderBufferHandle{ .index = 1, .generation = 2 }, queued.resources[0].resource.shader_buffer);
    try std.testing.expectEqual(@as(u64, 11), queued.resources[1].resource.storage_texture);
    try std.testing.expectEqual(@as(u64, 22), queued.resources[2].resource.sampled_texture);
    try std.testing.expectEqual(@as(u64, 33), queued.resources[3].resource.sampler_id);
    try std.testing.expectEqualStrings("abcd", queued.resources[4].resource.uniform_bytes.bytes);
}

test "SHD-02: OwnedCustomPipelineRequest outlives freed source slices" {
    const allocator = std.testing.allocator;
    const vs = try allocator.dupe(u8, "@vertex fn vs_main() {}");
    const fs = try allocator.dupe(u8, "@fragment fn fs_main() {}");
    const v_entry = try allocator.dupe(u8, "vs_main");
    const f_entry = try allocator.dupe(u8, "fs_main");
    const bindings = try allocator.dupe(materials.BindingDesc, &.{
        .{ .group = 0, .binding = 0, .kind = .uniform_buffer, .min_size = 64 },
    });

    var owned = try PbrRenderer.OwnedCustomPipelineRequest.clone(allocator, .{
        .material_type_id = 7,
        .spec_key_hash = 99,
        .pass_kind = .forward,
        .vs_wgsl = vs,
        .fs_wgsl = fs,
        .vertex_entry = v_entry,
        .fragment_entry = f_entry,
        .bindings = bindings,
        .bindings_hash = 123,
        .pipeline_state = .{},
        .double_sided_fallback = false,
        .blend_fallback = false,
        .reuse_depth = false,
        .is_skinned = false,
        .transport = false,
        .motion_vectors = false,
    }, 0xABCD);
    defer owned.deinit(allocator);

    allocator.free(vs);
    allocator.free(fs);
    allocator.free(v_entry);
    allocator.free(f_entry);
    allocator.free(bindings);

    try std.testing.expectEqual(@as(u64, 0xABCD), owned.slot_key);
    try std.testing.expectEqualStrings("@vertex fn vs_main() {}", owned.req.vs_wgsl.?);
    try std.testing.expectEqualStrings("@fragment fn fs_main() {}", owned.req.fs_wgsl.?);
    try std.testing.expectEqualStrings("vs_main", owned.req.vertex_entry);
    try std.testing.expectEqualStrings("fs_main", owned.req.fragment_entry);
    try std.testing.expectEqual(@as(usize, 1), owned.req.bindings.len);
    try std.testing.expectEqual(@as(u64, 64), owned.req.bindings[0].min_size);
}

test "SHD-03 & SHD-06: publishCompiledCustomPipeline retires old_valid at submission_serial + 1" {
    const allocator = std.testing.allocator;
    var r3d = base.Renderer3D.init(allocator);
    defer r3d.deinit();
    var pbr_renderer = try PbrRenderer.init(allocator, &r3d);
    defer pbr_renderer.deinit();

    const old_handle: gpu.RenderPipelineHandle = @bitCast(@as(u64, 10));
    const new_handle: gpu.RenderPipelineHandle = @bitCast(@as(u64, 20));
    const slot_key: u64 = 0x1111;
    const old_pipe_key: u64 = 0x2222;
    const new_pipe_key: u64 = 0x3333;

    pbr_renderer.submission_serial = 41;
    try pbr_renderer.publishCompiledCustomPipeline(old_pipe_key, slot_key, old_handle);
    try pbr_renderer.publishCompiledCustomPipeline(new_pipe_key, slot_key, new_handle);

    try std.testing.expectEqual(new_handle, pbr_renderer.custom_last_valid.get(slot_key).?);
    try std.testing.expect(pbr_renderer.custom_pipelines.get(old_pipe_key) == null);
    try std.testing.expectEqual(new_handle, pbr_renderer.custom_pipelines.get(new_pipe_key).?);
    try std.testing.expectEqual(@as(usize, 1), pbr_renderer.custom_retirement_queue.pending.items.len);
    try std.testing.expectEqual(old_handle, pbr_renderer.custom_retirement_queue.pending.items[0].item);
    try std.testing.expectEqual(@as(u64, 42), pbr_renderer.custom_retirement_queue.pending.items[0].last_used_serial);
}

test "SHD-04 & SHD-05: submitShadowCaster preserves joint_matrices and alpha_mode" {
    const allocator = std.testing.allocator;
    var r3d = base.Renderer3D.init(allocator);
    defer r3d.deinit();
    var pbr_renderer = try PbrRenderer.init(allocator, &r3d);
    defer pbr_renderer.deinit();

    var mat_reg = try pbr.MaterialRegistry.init(allocator);
    defer mat_reg.deinit();
    const mask_handle = try mat_reg.add(.{ .alpha_mode = .mask, .alpha_cutoff = 0.4 });
    pbr_renderer.material_registry = &mat_reg;
    pbr_renderer.active_view_renderer = &pbr_renderer;

    const joints = [_][16]f32{math3d.Mat4.identity().m};
    pbr_renderer.pending_material_handle = mask_handle;
    pbr_renderer.pending_joint_matrices = &joints;

    try PbrRenderer.submitShadowCaster(@ptrCast(&pbr_renderer), 1, math3d.Mat4.identity().m);

    try std.testing.expectEqual(@as(usize, 1), pbr_renderer.shadow_caster_custom_data.items.len);
    const scd = pbr_renderer.shadow_caster_custom_data.items[0];
    try std.testing.expectEqual(pbr.AlphaMode.mask, scd.alpha_mode);
    try std.testing.expect(scd.joint_matrices != null);
    try std.testing.expectEqual(@as(usize, 1), scd.joint_matrices.?.len);
}

test "compute queue owns its pipeline after the caller frees the descriptor" {
    const allocator = std.testing.allocator;
    var r3d = base.Renderer3D.init(allocator);
    defer r3d.deinit();
    var renderer = try PbrRenderer.init(allocator, &r3d);
    defer renderer.deinit();
    const source = try allocator.dupe(u8, "@compute @workgroup_size(1) fn main() {}");
    const pipeline = materials.ComputePipelineDesc{
        .name = "owned",
        .shader = .{ .shader = .{ .id = 1, .revision = 1 }, .compiled_cs_wgsl = source },
    };
    renderer.dispatchComputeImpl(materials.ComputeDispatchDesc{ .pipeline = pipeline }) catch |err| {
        allocator.free(source);
        return err;
    };
    allocator.free(source);
    try std.testing.expectEqualStrings("@compute @workgroup_size(1) fn main() {}", renderer.queued_compute_dispatches.items[0].pipeline.shader.compiled_cs_wgsl.?);
}

test "custom uniform slots include shadow and prepass-only shaders" {
    try std.testing.expect(!PbrRenderer.needsCustomSlot(false, .{}));
    try std.testing.expect(PbrRenderer.needsCustomSlot(true, .{}));
    try std.testing.expect(PbrRenderer.needsCustomSlot(false, .{ .shadow_vs_wgsl = "vertex" }));
    try std.testing.expect(PbrRenderer.needsCustomSlot(false, .{ .shadow_fs_wgsl = "fragment" }));
    try std.testing.expect(PbrRenderer.needsCustomSlot(false, .{ .prepass_vs_wgsl = "vertex" }));
    try std.testing.expect(PbrRenderer.needsCustomSlot(false, .{ .prepass_fs_wgsl = "fragment" }));
    try std.testing.expect(PbrRenderer.needsCustomSlot(false, .{ .bindings_len = 1 }));
}

test "custom batches require identical material state and shader sources" {
    const draw = layout.QueuedPbrDraw{
        .entity_key = 1,
        .mesh_asset = 1,
        .model_matrix = @splat(0),
        .prev_model_matrix = @splat(0),
        .mvp_matrix = @splat(0),
        .motion_history_valid = false,
        .material = .{},
        .tint = @splat(1),
        .material_type_id = 7,
        .custom_vs_wgsl = "fn zengy_vertex_deform() {}",
        .custom_uniforms = "same",
    };
    try std.testing.expect(PbrRenderer.isBatchCandidate(draw, false, false));
    var other = draw;
    other.entity_key = 2;
    try std.testing.expect(PbrRenderer.canBatchDraws(draw, other));
    other.custom_uniforms = "different";
    try std.testing.expect(!PbrRenderer.canBatchDraws(draw, other));
    other = draw;
    other.custom_vs_wgsl = "@vertex fn main() {}";
    try std.testing.expect(!PbrRenderer.isBatchCandidate(other, false, false));
    try std.testing.expect(!PbrRenderer.isBatchCandidate(draw, true, false));
}

test "IBL job builds every specular mip from the same sky when an HDRI sky has no pixels yet" {
    const allocator = std.testing.allocator;
    var r3d = base.Renderer3D.init(allocator);
    defer r3d.deinit();
    var renderer = try PbrRenderer.init(allocator, &r3d);
    defer renderer.deinit();

    // HDRI kind selected but the image is not loaded: the job falls back to the procedural sky with a sun disc.
    renderer.frame_data.sky = .{ .kind = .hdri, .sun_disk = .high_quality, .sun_size = 0.2 };
    const request = try renderer.makeIblRequest(.{ 0.3, 0.4, -0.85 }, .{ 1, 1, 1 }, 5.0, 0, 0, true);
    try renderer.startIblJob(request);
    defer renderer.cancelIblJob();

    // The sky and mip stages are CPU-only; the GPU arguments are only used by the final upload stage.
    var gpu_unused: Gpu = undefined;
    try renderer.stepIblJob(undefined, &gpu_unused, .unlimited); // sky
    try renderer.stepIblJob(undefined, &gpu_unused, .unlimited); // mip 1
    const job = &renderer.ibl_job.?;
    try std.testing.expect(job.sky_no_sun != null);

    // Level 0 keeps the sun disc, so the rougher levels must be filtered from the same image.
    try std.testing.expectEqualSlices([4]f32, job.sky.?, job.mips[0].?);
    const expected = try ibl.buildPrefilteredEnvMipLevel(allocator, job.sky.?, layout.ENV_W, layout.ENV_H, layout.ENV_MIPS, 1);
    defer allocator.free(expected);
    try std.testing.expectEqualSlices([4]f32, expected, job.mips[1].?);
}

test "IBL requests reuse one HDRI snapshot while only the sun moves" {
    // Counts allocations that are exactly one HDRI copy in size.
    const CopyCounter = struct {
        child: std.mem.Allocator,
        copy_bytes: usize,
        copies: usize = 0,

        fn allocator(self: *@This()) std.mem.Allocator {
            return .{ .ptr = self, .vtable = &.{ .alloc = allocFn, .resize = resizeFn, .remap = remapFn, .free = freeFn } };
        }
        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (len == self.copy_bytes) self.copies += 1;
            return self.child.rawAlloc(len, alignment, ret_addr);
        }
        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawResize(memory, alignment, new_len, ret_addr);
        }
        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.child.rawRemap(memory, alignment, new_len, ret_addr);
        }
        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.child.rawFree(memory, alignment, ret_addr);
        }
    };

    const w: u32 = 37;
    const h: u32 = 19;
    var hdri_a: [w * h][4]f32 = undefined;
    var hdri_b: [w * h][4]f32 = undefined;
    for (&hdri_a, &hdri_b, 0..) |*a, *b, i| {
        const v: f32 = @floatFromInt(i);
        a.* = .{ v, 0.5, 0.25, 1 };
        b.* = .{ 0.5, v, 0.25, 1 };
    }
    var counter = CopyCounter{ .child = std.testing.allocator, .copy_bytes = @sizeOf(@TypeOf(hdri_a)) };
    const allocator = counter.allocator();

    var r3d = base.Renderer3D.init(std.testing.allocator);
    defer r3d.deinit();
    var renderer = try PbrRenderer.init(allocator, &r3d);
    defer renderer.deinit();

    // An HDRI sun aligned with the light: every sun move asks for a new environment (see `sky_changed`).
    renderer.frame_data.sky = .{ .kind = .hdri, .hdri_pixels = &hdri_a, .hdri_width = w, .hdri_height = h, .hdri_sun_radius_rad = 0.02 };
    const hash_a = util.hdriSampleHash(&hdri_a);
    const ptr_a = @intFromPtr(&hdri_a);

    // Frame 1 starts a sliced job; frames 2 and 3 replace the pending request, as `render` does.
    try renderer.startIblJob(try renderer.makeIblRequest(.{ 0.30, 0.40, -0.85 }, .{ 1, 1, 1 }, 5.0, ptr_a, hash_a, true));
    for ([_]f32{ 0.31, 0.32 }) |x| {
        const request = try renderer.makeIblRequest(.{ x, 0.40, -0.85 }, .{ 1, 1, 1 }, 5.0, ptr_a, hash_a, true);
        if (renderer.pending_ibl_request) |*old| old.deinit(allocator);
        renderer.pending_ibl_request = request;
        try std.testing.expectEqualSlices([4]f32, &hdri_a, request.sky.hdri_pixels.?);
    }
    // With an unlimited budget each job finishes in its frame, so no request outlives it.
    renderer.cancelIblJob();
    renderer.pending_ibl_request.?.deinit(allocator);
    renderer.pending_ibl_request = null;
    var unlimited = try renderer.makeIblRequest(.{ 0.33, 0.40, -0.85 }, .{ 1, 1, 1 }, 5.0, ptr_a, hash_a, true);
    try std.testing.expectEqualSlices([4]f32, &hdri_a, unlimited.sky.hdri_pixels.?);
    unlimited.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), counter.copies);

    // A different HDRI still gets its own snapshot, while a request that holds the old one keeps it alive.
    var holder = try renderer.makeIblRequest(.{ 0.34, 0.40, -0.85 }, .{ 1, 1, 1 }, 5.0, ptr_a, hash_a, true);
    defer holder.deinit(allocator);
    renderer.frame_data.sky.hdri_pixels = &hdri_b;
    var other = try renderer.makeIblRequest(.{ 0.34, 0.40, -0.85 }, .{ 1, 1, 1 }, 5.0, @intFromPtr(&hdri_b), util.hdriSampleHash(&hdri_b), true);
    defer other.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), counter.copies);
    try std.testing.expectEqualSlices([4]f32, &hdri_b, other.sky.hdri_pixels.?);
    try std.testing.expectEqualSlices([4]f32, &hdri_a, holder.sky.hdri_pixels.?);
}
