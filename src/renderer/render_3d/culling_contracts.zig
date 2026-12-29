//! Production GPU-driven culling contracts for `render_3d` (A07).
//!
//! Defines the backend-neutral, camera-scoped data contracts required to move
//! beyond the standalone sphere-culling reference workload in `gpu_culling.zig`:
//! - Camera-owned candidate draw buffers (`CameraCullingBuffer`, `CameraCullingPool`)
//!   with stable draw IDs (`StableDrawId`) isolated per camera.
//! - Exact pipeline/material/mesh/skinning compatibility keys (`BatchKey`) and
//!   per-bin indexed indirect commands (`IndirectBin`, `DrawIndexedIndirectArgs`)
//!   supporting adapters both with and without `IndirectFirstInstance`.
//! - Transparent draw exclusion from opaque indirect compaction with deterministic
//!   back-to-front ordering (`TransparentDrawRecord`).
//! - Independent shadow-caster visibility tracking (`ShadowCasterCandidate`) that
//!   retains off-camera shadow casters for per-light shadow passes.
//! - Explicit compute-to-render synchronization barrier contract
//!   (`ComputeToRenderBarrier`) and feature-gated fallback to deterministic CPU
//!   culling (`CullingConfig`, `AdapterCullingCapabilities`, `CullingExecutionMode`).
//!
//! All contracts and CPU oracle paths run deterministically in headless builds
//! without a window or GPU device.

const std = @import("std");
const math3d = @import("math3d.zig");
const pbr = @import("pbr.zig");
const materials = @import("materials.zig");

/// Default maximum candidate draws accepted per camera in one frame.
pub const default_max_candidates_per_camera: u32 = 65_536;

/// Default maximum indirect batch bins accepted per camera in one frame.
pub const default_max_bins_per_camera: u32 = 4_096;

/// ABI layout consumed by `drawIndexedIndirect`: five 32-bit index-draw arguments (20 bytes).
///
/// Mirrors `gpu.DrawIndexedIndirectArgs` and the WebGPU `DrawIndexedIndirect` buffer layout
/// without introducing a reverse dependency from `render_3d` to GPU backend modules.
pub const DrawIndexedIndirectArgs = extern struct {
    index_count: u32 = 0,
    instance_count: u32 = 0,
    first_index: u32 = 0,
    base_vertex: i32 = 0,
    first_instance: u32 = 0,
};

comptime {
    if (@sizeOf(DrawIndexedIndirectArgs) != 20) {
        @compileError("DrawIndexedIndirectArgs ABI must be exactly 20 bytes");
    }
}

/// Indexed mesh sub-range used to initialize a bin's `DrawIndexedIndirectArgs`.
pub const MeshIndexRange = struct {
    index_count: u32 = 0,
    first_index: u32 = 0,
    base_vertex: i32 = 0,
};

/// Skinning classification for a candidate draw.
///
/// Skinned meshes with only static mesh bounds (`skinned_static_bounds`) cannot
/// safely use GPU frustum culling because skeletal deformation may extend beyond
/// the rest-pose sphere; they route to CPU fallback until conservative animated
/// bounds (`skinned_animated_bounds`) are provided.
pub const SkinningMode = enum(u8) {
    none = 0,
    skinned_static_bounds = 1,
    skinned_animated_bounds = 2,
};

/// Routing policy assigned to each extracted candidate draw.
pub const DrawRouting = enum(u8) {
    /// Eligible for opaque or alpha-mask indirect batch compaction.
    gpu_indirect_bin = 0,
    /// Transparent draw; excluded from opaque indirect compaction and sorted back-to-front.
    transparent_sorted = 1,
    /// Routed to the deterministic CPU fallback submission path.
    cpu_fallback = 2,
};

/// Feature-gate and capacity configuration for production GPU culling.
///
/// `enabled` defaults to `false` so existing CPU-culled PBR paths remain unchanged
/// until explicitly opted in and validated on target adapters.
pub const CullingConfig = struct {
    /// Master feature gate. When `false`, execution always resolves to `.cpu_fallback`.
    enabled: bool = false,
    /// Builds the per-camera plan on the CPU even while `enabled` is `false`, for tools and tests that read it.
    /// Without either flag extraction records no candidates, because nothing consumes them.
    plan_when_disabled: bool = false,
    /// Maximum candidate draws per camera before falling back to CPU culling.
    max_candidates_per_camera: u32 = default_max_candidates_per_camera,
    /// Maximum indirect bins per camera before falling back to CPU culling.
    max_bins_per_camera: u32 = default_max_bins_per_camera,
    /// Allows skinned candidates with `skinned_animated_bounds` into GPU indirect bins.
    allow_skinned_gpu_culling: bool = false,
    /// Allows custom material pipelines into GPU indirect bins when a backend supports them.
    allow_custom_material_gpu_culling: bool = false,
    /// True when an active screen-space transport pass requires non-batched CPU submission.
    screen_transport_active: bool = false,

    /// Returns whether extraction must record candidates and shadow casters and build a plan for each camera.
    pub fn needsPlan(self: CullingConfig) bool {
        return self.enabled or self.plan_when_disabled;
    }
};

/// Adapter capabilities queried from the active GPU device (or zeroed in headless builds).
pub const AdapterCullingCapabilities = struct {
    /// True when the adapter supports compute shader dispatches.
    compute_shaders: bool = false,
    /// True when the adapter supports `drawIndexedIndirect`.
    indirect_draw: bool = false,
    /// True when the adapter supports non-zero `DrawIndexedIndirectArgs.first_instance`.
    indirect_first_instance: bool = false,
    /// Maximum storage buffer binding size in bytes reported by the adapter (`0` = unsupported).
    max_storage_buffer_binding_size: u64 = 0,
};

/// Selected culling execution strategy for a camera in the current frame.
pub const CullingExecutionMode = enum(u8) {
    /// Deterministic CPU frustum culling and standard submission fallback.
    cpu_fallback = 0,
    /// GPU compute culling emitting per-bin `DrawIndexedIndirectArgs` with `first_instance = visible_id_offset`.
    gpu_indirect_first_instance = 1,
    /// GPU compute culling for adapters without `IndirectFirstInstance`: `first_instance` is always `0`
    /// and the vertex shader indexes `visible_ids[bin.visible_id_offset + instance_index]`.
    gpu_indirect_base_offset_uniform = 2,
};

/// Diagnostic reason recorded whenever culling resolves to `.cpu_fallback`.
pub const FallbackReason = enum(u8) {
    none = 0,
    feature_disabled = 1,
    missing_compute_support = 2,
    missing_indirect_draw_support = 3,
    storage_buffer_limit_exceeded = 4,
    candidate_capacity_overflow = 5,
    bin_capacity_overflow = 6,
    /// The plan resolved to a GPU mode, but the recorder still submits CPU draws.
    recorder_uses_cpu_draws = 7,
    /// A GPU visible set disagreed with the CPU oracle, so the frame fell back.
    visible_set_mismatch = 8,
};

/// Result of resolving the culling execution mode against config, adapter limits, and workload size.
pub const ExecutionResolution = struct {
    mode: CullingExecutionMode,
    fallback_reason: FallbackReason,
};

/// Deterministically resolves whether GPU indirect culling can run for a camera or must fall back to CPU.
pub fn resolveExecutionMode(
    config: CullingConfig,
    caps: AdapterCullingCapabilities,
    candidate_count: usize,
    bin_count: usize,
) ExecutionResolution {
    if (!config.enabled) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .feature_disabled };
    }
    if (!caps.compute_shaders) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .missing_compute_support };
    }
    if (!caps.indirect_draw) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .missing_indirect_draw_support };
    }
    if (candidate_count > config.max_candidates_per_camera) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .candidate_capacity_overflow };
    }
    if (bin_count > config.max_bins_per_camera) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .bin_capacity_overflow };
    }

    const indirect_bytes: u64 = @as(u64, @intCast(bin_count)) * @sizeOf(DrawIndexedIndirectArgs);
    const visible_id_bytes: u64 = @as(u64, @intCast(candidate_count)) * @sizeOf(u32);
    const required_storage_bytes = @max(indirect_bytes, visible_id_bytes);
    if (caps.max_storage_buffer_binding_size == 0 or required_storage_bytes > caps.max_storage_buffer_binding_size) {
        return .{ .mode = .cpu_fallback, .fallback_reason = .storage_buffer_limit_exceeded };
    }

    if (caps.indirect_first_instance) {
        return .{ .mode = .gpu_indirect_first_instance, .fallback_reason = .none };
    }
    return .{ .mode = .gpu_indirect_base_offset_uniform, .fallback_reason = .none };
}

/// Stable draw identifier derived from owning camera, ECS entity handle, and submesh index.
///
/// Unlike transient query iteration order or compacted buffer indices, `StableDrawId`
/// remains stable across frames and isolated across multiple cameras rendering the same scene.
pub const StableDrawId = struct {
    /// Owning camera entity key (`@bitCast(camera_entity)`).
    camera_key: u64,
    /// Stable ECS entity handle bits (`@bitCast(entity)`).
    entity_key: u64,
    /// Submesh or primitive index within the entity (`0` for single-mesh entities).
    submesh_index: u32 = 0,

    /// Deterministic 64-bit hash of the camera, entity, and submesh tuple.
    pub fn hash(self: StableDrawId) u64 {
        var hasher = std.hash.Wyhash.init(0xA07D_57AB_1E00_0001);
        hasher.update(std.mem.asBytes(&self.camera_key));
        hasher.update(std.mem.asBytes(&self.entity_key));
        hasher.update(std.mem.asBytes(&self.submesh_index));
        return hasher.final();
    }

    /// Returns `true` when both identifiers refer to the exact same camera, entity, and submesh.
    pub fn eql(a: StableDrawId, b: StableDrawId) bool {
        return a.camera_key == b.camera_key and
            a.entity_key == b.entity_key and
            a.submesh_index == b.submesh_index;
    }
};

/// Computes a deterministic hash of a `StandardMaterial` and per-draw tint color.
pub fn hashMaterialAndTint(material: ?pbr.StandardMaterial, tint: [4]f32) u64 {
    var hasher = std.hash.Wyhash.init(0xA07B_A7C4_0000_0002);
    const has_mat: u8 = if (material != null) 1 else 0;
    hasher.update(&.{has_mat});
    if (material) |mat| {
        inline for (@typeInfo(pbr.StandardMaterial).@"struct".field_names) |field_name| {
            const value = @field(mat, field_name);
            hasher.update(std.mem.asBytes(&value));
        }
    }
    hasher.update(std.mem.asBytes(&tint));
    return hasher.final();
}

/// Exact compatibility key used to group draws into shared indirect bins.
///
/// Two draws may share an `IndirectBin` if and only if their `BatchKey` values compare equal
/// via `BatchKey.eql`, guaranteeing compatible mesh, material, pipeline state, skinning mode,
/// alpha mode, and render layers.
pub const BatchKey = struct {
    mesh_asset: u64,
    material_handle_bits: u64 = 0,
    material_id: u32 = 0,
    material_type_id: u64 = 0,
    spec_key_hash: u64 = 0,
    alpha_mode: pbr.AlphaMode = .opaque_,
    pipeline_state: materials.MaterialPipelineState = .{},
    skinning_mode: SkinningMode = .none,
    layers: u32 = pbr.DEFAULT_LAYER,
    double_sided: bool = false,
    material_params_hash: u64 = 0,

    /// Deterministic 64-bit hash used for bin ordering and fast pre-checks.
    pub fn hash(self: BatchKey) u64 {
        var hasher = std.hash.Wyhash.init(0xA07B_A7C4_0000_0001);
        hasher.update(std.mem.asBytes(&self.mesh_asset));
        hasher.update(std.mem.asBytes(&self.material_handle_bits));
        hasher.update(std.mem.asBytes(&self.material_id));
        hasher.update(std.mem.asBytes(&self.material_type_id));
        hasher.update(std.mem.asBytes(&self.spec_key_hash));
        const alpha_byte: u8 = @backingInt(self.alpha_mode);
        hasher.update(&.{alpha_byte});
        const phase_byte: u8 = @backingInt(self.pipeline_state.phase);
        const blend_byte: u8 = @backingInt(self.pipeline_state.blend);
        const cull_byte: u8 = @backingInt(self.pipeline_state.cull);
        const flags: u8 = (@as(u8, @intFromBool(self.pipeline_state.depth_write)) << 0) |
            (@as(u8, @intFromBool(self.pipeline_state.casts_shadows)) << 1) |
            (@as(u8, @intFromBool(self.pipeline_state.needs_scene_color)) << 2) |
            (@as(u8, @intFromBool(self.pipeline_state.needs_scene_depth)) << 3) |
            (@as(u8, @intFromBool(self.double_sided)) << 4);
        hasher.update(&.{ phase_byte, blend_byte, cull_byte, flags });
        hasher.update(std.mem.asBytes(&self.pipeline_state.bounds_expansion));
        const skin_byte: u8 = @backingInt(self.skinning_mode);
        hasher.update(&.{skin_byte});
        hasher.update(std.mem.asBytes(&self.layers));
        hasher.update(std.mem.asBytes(&self.material_params_hash));
        return hasher.final();
    }

    /// Exact structural equality check to prevent hash-collision bin merges.
    pub fn eql(a: BatchKey, b: BatchKey) bool {
        return a.mesh_asset == b.mesh_asset and
            a.material_handle_bits == b.material_handle_bits and
            a.material_id == b.material_id and
            a.material_type_id == b.material_type_id and
            a.spec_key_hash == b.spec_key_hash and
            a.alpha_mode == b.alpha_mode and
            std.meta.eql(a.pipeline_state, b.pipeline_state) and
            a.skinning_mode == b.skinning_mode and
            a.layers == b.layers and
            a.double_sided == b.double_sided and
            a.material_params_hash == b.material_params_hash;
    }
};

/// Returns `true` when the draw requires alpha-blended transparent ordering.
pub fn isTransparentDraw(alpha_mode: pbr.AlphaMode, pipeline_state: materials.MaterialPipelineState) bool {
    return alpha_mode == .blend or
        pipeline_state.phase == .transparent or
        pipeline_state.blend != .none;
}

/// Parameters describing draw capabilities used by `classifyDrawRouting`.
pub const DrawClassificationInput = struct {
    alpha_mode: pbr.AlphaMode = .opaque_,
    pipeline_state: materials.MaterialPipelineState = .{},
    skinning_mode: SkinningMode = .none,
    has_bounds: bool = false,
    is_custom_material: bool = false,
};

/// Assigns a draw to opaque/alpha-mask GPU binning, back-to-front transparent sorting, or CPU fallback.
pub fn classifyDrawRouting(config: CullingConfig, input: DrawClassificationInput) DrawRouting {
    if (isTransparentDraw(input.alpha_mode, input.pipeline_state)) {
        return .transparent_sorted;
    }
    if (!input.has_bounds) {
        return .cpu_fallback;
    }
    if (config.screen_transport_active or input.pipeline_state.needs_scene_color or input.pipeline_state.needs_scene_depth) {
        return .cpu_fallback;
    }
    if (input.is_custom_material and !config.allow_custom_material_gpu_culling) {
        return .cpu_fallback;
    }
    switch (input.skinning_mode) {
        .none => {},
        .skinned_static_bounds => return .cpu_fallback,
        .skinned_animated_bounds => {
            if (!config.allow_skinned_gpu_culling) return .cpu_fallback;
        },
    }
    return .gpu_indirect_bin;
}

/// Per-camera candidate draw record captured during 3D extraction.
pub const CandidateDraw = struct {
    stable_id: StableDrawId,
    /// Conservative world-space bounding sphere center.
    world_bound_center: [3]f32 = .{ 0, 0, 0 },
    /// Conservative world-space bounding sphere radius (including scale and `bounds_expansion`).
    world_bound_radius: f32 = 0,
    /// True when `(world_bound_center, world_bound_radius)` is a valid finite culling bound.
    has_bounds: bool = false,
    /// Indexed draw range for this candidate's resolved mesh / LOD.
    mesh_range: MeshIndexRange = .{},
    /// Compatibility key governing indirect bin grouping.
    batch_key: BatchKey,
    /// Routing policy computed for this candidate.
    routing: DrawRouting = .cpu_fallback,
    /// Squared distance from the owning camera, used for transparent back-to-front sorting.
    camera_distance_sq: f32 = 0,
    /// Render layer bitmask.
    layers: u32 = pbr.DEFAULT_LAYER,
    /// Material alpha mode.
    alpha_mode: pbr.AlphaMode = .opaque_,
    /// True when the draw can cast shadows into light shadow maps.
    casts_shadows: bool = true,
    /// Optional offset into per-instance tint/transform storage.
    tint_offset: u32 = 0,
    /// Optional offset into custom material uniform storage.
    custom_uniform_offset: u32 = 0,
    /// Optional offset into skinning joint palette storage.
    skin_palette_offset: u32 = 0,
    /// Selected LOD level resolved during CPU extraction.
    selected_lod: u8 = 0,
};

/// One indirect draw bin grouping compatible opaque or alpha-mask candidates.
pub const IndirectBin = struct {
    bin_index: u32,
    batch_key: BatchKey,
    batch_key_hash: u64,
    /// First index into `CameraCullingBuffer.bin_candidate_indices`.
    candidate_start: u32,
    /// Total candidates assigned to this bin before frustum culling.
    candidate_count: u32,
    /// Base element offset in `CameraCullingBuffer.visible_draw_ids` reserved for this bin.
    visible_id_offset: u32,
    /// Indexed indirect arguments for this bin (`instance_count` is populated by culling).
    indirect_args: DrawIndexedIndirectArgs,
};

/// Transparent draw retained outside opaque indirect compaction in back-to-front order.
pub const TransparentDrawRecord = struct {
    stable_id: StableDrawId,
    /// Index into `CameraCullingBuffer.candidates`.
    candidate_index: u32,
    /// Squared distance from the camera; larger values sort earlier (back-to-front).
    camera_distance_sq: f32,
    batch_key: BatchKey,
};

/// Shadow-caster candidate tracked independently from camera frustum visibility.
pub const ShadowCasterCandidate = struct {
    stable_id: StableDrawId,
    mesh_asset: u64,
    model_matrix: math3d.Mat4,
    world_bound_center: [3]f32 = .{ 0, 0, 0 },
    world_bound_radius: f32 = 0,
    has_bounds: bool = false,
    material_handle: ?pbr.MaterialHandle = null,
    material_type_id: u64 = 0,
    material_revision: u32 = 0,
    resolved_material: ?pbr.StandardMaterial = null,
    alpha_mode: pbr.AlphaMode = .opaque_,
    layers: u32 = pbr.DEFAULT_LAYER,
    skinning_mode: SkinningMode = .none,
    /// True when the caster also passed the owning camera's frustum test; `false` for off-camera casters.
    visible_to_main_camera: bool = true,
};

/// Errors returned when validating the compute-to-render synchronization barrier contract.
pub const BarrierError = error{
    /// Compute pass was not recorded/dispatched for a GPU indirect plan before render consumption.
    MissingComputeDispatch,
    /// Render pass ID is not strictly after the culling compute pass ID.
    InvalidPassOrder,
    /// Barrier contract requires the compute pass to end before the render pass begins.
    UnsynchronizedComputePass,
    /// Barrier belongs to a different camera than the consuming render pass.
    CameraMismatch,
};

/// Explicit synchronization barrier contract between the culling compute pass and render pass.
///
/// In WebGPU/wgpu, a compute pass writing indirect argument and visible-ID storage buffers must
/// end before the render pass that consumes those buffers as indirect arguments or read-only
/// storage begins. This struct records the required ordering, buffer byte ranges, and dispatch
/// state so backends can validate synchronization deterministically.
pub const ComputeToRenderBarrier = struct {
    camera_key: u64 = 0,
    frame_index: u64 = 0,
    execution_mode: CullingExecutionMode = .cpu_fallback,
    /// Monotonic pass index of the culling compute pass (`0` when not dispatched).
    compute_pass_id: u32 = 0,
    /// Monotonic pass index of the consuming render pass (`0` until validated).
    render_pass_id: u32 = 0,
    /// Always `true` for GPU indirect modes: compute pass must complete before render pass begins.
    requires_compute_pass_end_before_render_pass: bool = true,
    /// Byte size of the indirect argument buffer written by compute (`bins.len * 20`).
    indirect_args_size_bytes: u64 = 0,
    /// Byte size of the compacted visible-ID buffer written by compute (`binned_candidates * 4`).
    visible_ids_size_bytes: u64 = 0,
    /// True once the backend has recorded the compute culling dispatch for this frame.
    compute_dispatched: bool = false,
    /// True once `validateForRenderPass` succeeded for this frame.
    barrier_validated: bool = false,

    /// Marks the compute culling pass as dispatched with pass index `compute_pass_id`.
    pub fn markComputeDispatched(self: *ComputeToRenderBarrier, compute_pass_id: u32) void {
        self.compute_pass_id = compute_pass_id;
        self.compute_dispatched = true;
    }

    /// Validates that the compute-to-render barrier is satisfied before starting `render_pass_id`.
    ///
    /// In `.cpu_fallback` mode, no compute pass is required and validation succeeds immediately
    /// after verifying `camera_key`.
    pub fn validateForRenderPass(
        self: *ComputeToRenderBarrier,
        camera_key: u64,
        render_pass_id: u32,
    ) BarrierError!void {
        if (self.camera_key != camera_key) return error.CameraMismatch;
        if (self.execution_mode == .cpu_fallback) {
            self.render_pass_id = render_pass_id;
            self.barrier_validated = true;
            return;
        }
        if (!self.requires_compute_pass_end_before_render_pass) {
            return error.UnsynchronizedComputePass;
        }
        if (!self.compute_dispatched) {
            return error.MissingComputeDispatch;
        }
        if (render_pass_id <= self.compute_pass_id) {
            return error.InvalidPassOrder;
        }
        self.render_pass_id = render_pass_id;
        self.barrier_validated = true;
    }
};

/// Returns `true` when sphere `(center, radius)` intersects or lies inside all 6 frustum planes.
pub fn frustumContainsSphere(planes: [6][4]f32, center: [3]f32, radius: f32) bool {
    for (planes) |p| {
        const dist = p[0] * center[0] + p[1] * center[1] + p[2] * center[2] + p[3];
        if (dist < -radius) return false;
    }
    return true;
}

/// Validates that a world-space bounding sphere has finite center coordinates and a finite non-negative radius.
pub fn isValidBound(center: [3]f32, radius: f32) bool {
    return std.math.isFinite(center[0]) and
        std.math.isFinite(center[1]) and
        std.math.isFinite(center[2]) and
        std.math.isFinite(radius) and
        radius >= 0.0;
}

/// Maps a squared camera distance to a sort key that is never NaN. NaN (from a non-finite transform) sorts as
/// infinitely far; otherwise it compares unordered with every value and breaks the sort's strict weak ordering.
fn depthSortKey(distance_sq: f32) f32 {
    return if (std.math.isNan(distance_sq)) std.math.inf(f32) else distance_sq;
}

fn transparentDrawLess(_: void, a: TransparentDrawRecord, b: TransparentDrawRecord) bool {
    // Back-to-front: larger squared distance from camera draws first.
    const da = depthSortKey(a.camera_distance_sq);
    const db = depthSortKey(b.camera_distance_sq);
    if (da != db) return da > db;
    // Deterministic tie-break on stable draw ID hash.
    const ha = a.stable_id.hash();
    const hb = b.stable_id.hash();
    if (ha != hb) return ha < hb;
    return a.candidate_index < b.candidate_index;
}

/// Camera-owned candidate draw buffer, indirect bin plan, transparent queue, and shadow-caster store.
///
/// Each active camera owns an isolated `CameraCullingBuffer` so multi-camera scenes never
/// share transient candidate lists, indirect commands, or visibility results across views.
pub const CameraCullingBuffer = struct {
    allocator: std.mem.Allocator,
    /// Owning camera entity key.
    camera_key: u64,
    /// Frame index of the most recent `resetForFrame` call.
    frame_index: u64 = 0,
    /// Six normalized frustum planes `[nx, ny, nz, d]` for the owning camera.
    frustum_planes: [6][4]f32 = @splat(.{ 0, 0, 1, 1000 }),
    /// Resolved execution mode from the most recent `buildPlan`. This is the plan's capability result.
    execution_mode: CullingExecutionMode = .cpu_fallback,
    /// Fallback diagnostic reason from the most recent `buildPlan`.
    fallback_reason: FallbackReason = .feature_disabled,
    /// Mode the recorder actually used. Stays `.cpu_fallback` until `acceptGpuVisibleSet` matches the CPU oracle.
    effective_execution_mode: CullingExecutionMode = .cpu_fallback,
    /// Why `effective_execution_mode` is `.cpu_fallback`.
    effective_fallback_reason: FallbackReason = .feature_disabled,
    /// Compute-to-render synchronization contract for this camera and frame.
    barrier: ComputeToRenderBarrier = .{},
    /// All candidate draws extracted for this camera before culling.
    candidates: std.ArrayList(CandidateDraw) = .empty,
    /// Opaque / alpha-mask indirect bins grouped by exact `BatchKey` compatibility.
    bins: std.ArrayList(IndirectBin) = .empty,
    /// Candidate indices grouped contiguously per bin (`bin.candidate_start..+candidate_count`).
    bin_candidate_indices: std.ArrayList(u32) = .empty,
    /// Visible candidate indices compacted per bin (`bin.visible_id_offset..+indirect_args.instance_count`).
    visible_draw_ids: std.ArrayList(u32) = .empty,
    /// Stable draw IDs corresponding 1:1 with `visible_draw_ids`.
    visible_stable_ids: std.ArrayList(StableDrawId) = .empty,
    /// Visible transparent draws sorted back-to-front; excluded from opaque indirect compaction.
    transparent_draws: std.ArrayList(TransparentDrawRecord) = .empty,
    /// Visible candidate indices routed to CPU fallback submission.
    cpu_fallback_draws: std.ArrayList(u32) = .empty,
    /// Shadow-casting candidates tracked independently of main-camera frustum visibility.
    shadow_casters: std.ArrayList(ShadowCasterCandidate) = .empty,
    /// Number of candidates culled by the owning camera's frustum during `buildPlan`.
    culled_camera_count: usize = 0,
    /// `buildPlan` scratch, retained across frames: bin index by exact `BatchKey`.
    plan_bin_of: std.HashMapUnmanaged(BatchKey, u32, BatchKeyContext, std.hash_map.default_max_load_percentage) = .empty,
    /// `buildPlan` scratch: bins in first-seen order with their member counts.
    plan_bins: std.ArrayList(PlanBin) = .empty,
    /// `buildPlan` scratch: bin of each candidate, or `no_plan_bin` when it is not binned.
    plan_candidate_bins: std.ArrayList(u32) = .empty,

    const no_plan_bin = std.math.maxInt(u32);
    const PlanBin = struct {
        key: BatchKey,
        mesh_range: MeshIndexRange,
        count: u32 = 0,
        start: u32 = 0,
        filled: u32 = 0,
    };
    const BatchKeyContext = struct {
        pub fn hash(_: @This(), key: BatchKey) u64 {
            return key.hash();
        }
        pub fn eql(_: @This(), a: BatchKey, b: BatchKey) bool {
            return BatchKey.eql(a, b);
        }
    };

    /// Initializes an empty camera-owned culling buffer.
    pub fn init(allocator: std.mem.Allocator, camera_key: u64) CameraCullingBuffer {
        return .{
            .allocator = allocator,
            .camera_key = camera_key,
            .barrier = .{ .camera_key = camera_key },
        };
    }

    /// Releases all owned buffers.
    pub fn deinit(self: *CameraCullingBuffer) void {
        self.candidates.deinit(self.allocator);
        self.bins.deinit(self.allocator);
        self.bin_candidate_indices.deinit(self.allocator);
        self.visible_draw_ids.deinit(self.allocator);
        self.visible_stable_ids.deinit(self.allocator);
        self.transparent_draws.deinit(self.allocator);
        self.cpu_fallback_draws.deinit(self.allocator);
        self.shadow_casters.deinit(self.allocator);
        self.plan_bin_of.deinit(self.allocator);
        self.plan_bins.deinit(self.allocator);
        self.plan_candidate_bins.deinit(self.allocator);
    }

    /// Resets per-frame queues while retaining backing allocations for frame-safe reuse.
    pub fn resetForFrame(self: *CameraCullingBuffer, frame_index: u64, frustum_planes: [6][4]f32) void {
        self.frame_index = frame_index;
        self.frustum_planes = frustum_planes;
        self.execution_mode = .cpu_fallback;
        self.fallback_reason = .feature_disabled;
        self.effective_execution_mode = .cpu_fallback;
        self.effective_fallback_reason = .feature_disabled;
        self.barrier = .{
            .camera_key = self.camera_key,
            .frame_index = frame_index,
        };
        self.candidates.clearRetainingCapacity();
        self.bins.clearRetainingCapacity();
        self.bin_candidate_indices.clearRetainingCapacity();
        self.visible_draw_ids.clearRetainingCapacity();
        self.visible_stable_ids.clearRetainingCapacity();
        self.transparent_draws.clearRetainingCapacity();
        self.cpu_fallback_draws.clearRetainingCapacity();
        self.shadow_casters.clearRetainingCapacity();
        self.culled_camera_count = 0;
    }

    /// Appends a candidate draw to this camera's buffer after verifying camera ownership and bounds validity.
    pub fn addCandidate(self: *CameraCullingBuffer, candidate: CandidateDraw) !u32 {
        if (candidate.stable_id.camera_key != self.camera_key) {
            return error.CameraOwnershipMismatch;
        }
        if (candidate.has_bounds and !isValidBound(candidate.world_bound_center, candidate.world_bound_radius)) {
            return error.InvalidBounds;
        }
        const index: u32 = @intCast(self.candidates.items.len);
        try self.candidates.append(self.allocator, candidate);
        return index;
    }

    /// Appends a shadow-caster candidate to this camera's independent shadow-caster list.
    pub fn addShadowCaster(self: *CameraCullingBuffer, caster: ShadowCasterCandidate) !void {
        if (caster.stable_id.camera_key != self.camera_key) {
            return error.CameraOwnershipMismatch;
        }
        if (caster.has_bounds and !isValidBound(caster.world_bound_center, caster.world_bound_radius)) {
            return error.InvalidBounds;
        }
        try self.shadow_casters.append(self.allocator, caster);
    }

    /// Builds indirect bins, sorts transparent draws back-to-front, resolves GPU vs CPU fallback,
    /// populates the deterministic CPU visibility oracle, and configures the compute-to-render barrier.
    pub fn buildPlan(
        self: *CameraCullingBuffer,
        config: CullingConfig,
        caps: AdapterCullingCapabilities,
    ) !void {
        self.bins.clearRetainingCapacity();
        self.bin_candidate_indices.clearRetainingCapacity();
        self.visible_draw_ids.clearRetainingCapacity();
        self.visible_stable_ids.clearRetainingCapacity();
        self.transparent_draws.clearRetainingCapacity();
        self.cpu_fallback_draws.clearRetainingCapacity();
        self.culled_camera_count = 0;

        // Group gpu_indirect_bin candidates by exact BatchKey. Bins keep their first-seen order and list their
        // members in candidate order; the scratch buffers are retained so a frame does not allocate per bin.
        self.plan_bin_of.clearRetainingCapacity();
        self.plan_bins.clearRetainingCapacity();
        self.plan_candidate_bins.clearRetainingCapacity();
        try self.plan_candidate_bins.ensureTotalCapacity(self.allocator, self.candidates.items.len);

        for (self.candidates.items, 0..) |cand, i| {
            const idx: u32 = @intCast(i);
            const effective_routing = if (isTransparentDraw(cand.alpha_mode, cand.batch_key.pipeline_state))
                DrawRouting.transparent_sorted
            else
                cand.routing;

            var plan_bin: u32 = no_plan_bin;
            switch (effective_routing) {
                .transparent_sorted => {
                    const visible = !cand.has_bounds or frustumContainsSphere(
                        self.frustum_planes,
                        cand.world_bound_center,
                        cand.world_bound_radius,
                    );
                    if (visible) {
                        try self.transparent_draws.append(self.allocator, .{
                            .stable_id = cand.stable_id,
                            .candidate_index = idx,
                            .camera_distance_sq = cand.camera_distance_sq,
                            .batch_key = cand.batch_key,
                        });
                    } else {
                        self.culled_camera_count += 1;
                    }
                },
                .cpu_fallback => {
                    const visible = !cand.has_bounds or frustumContainsSphere(
                        self.frustum_planes,
                        cand.world_bound_center,
                        cand.world_bound_radius,
                    );
                    if (visible) {
                        try self.cpu_fallback_draws.append(self.allocator, idx);
                    } else {
                        self.culled_camera_count += 1;
                    }
                },
                .gpu_indirect_bin => {
                    const found = try self.plan_bin_of.getOrPut(self.allocator, cand.batch_key);
                    if (!found.found_existing) {
                        errdefer _ = self.plan_bin_of.remove(cand.batch_key);
                        found.value_ptr.* = @intCast(self.plan_bins.items.len);
                        try self.plan_bins.append(self.allocator, .{ .key = cand.batch_key, .mesh_range = cand.mesh_range });
                    }
                    plan_bin = found.value_ptr.*;
                    self.plan_bins.items[plan_bin].count += 1;
                },
            }
            self.plan_candidate_bins.appendAssumeCapacity(plan_bin);
        }

        // Sort transparent draws strictly back-to-front.
        std.mem.sort(TransparentDrawRecord, self.transparent_draws.items, {}, transparentDrawLess);

        // Resolve GPU vs CPU execution mode now that bin count is known.
        const resolution = resolveExecutionMode(config, caps, self.candidates.items.len, self.plan_bins.items.len);
        self.execution_mode = resolution.mode;
        self.fallback_reason = resolution.fallback_reason;
        // Production recording still submits the CPU-visible draws. The plan mode is kept separately
        // so a later GPU submission can adopt it only after the visible set matches this oracle.
        self.effective_execution_mode = .cpu_fallback;
        self.effective_fallback_reason = if (resolution.mode == .cpu_fallback)
            resolution.fallback_reason
        else
            .recorder_uses_cpu_draws;

        // Lay the bins out contiguously in `bin_candidate_indices`, members in candidate order.
        var total_binned_candidates: u32 = 0;
        for (self.plan_bins.items) |*b| {
            b.start = total_binned_candidates;
            total_binned_candidates += b.count;
        }
        try self.bin_candidate_indices.resize(self.allocator, total_binned_candidates);
        for (self.plan_candidate_bins.items, 0..) |plan_bin, cand_idx| {
            if (plan_bin == no_plan_bin) continue;
            const b = &self.plan_bins.items[plan_bin];
            self.bin_candidate_indices.items[b.start + b.filled] = @intCast(cand_idx);
            b.filled += 1;
        }

        // Run the deterministic CPU visibility oracle per bin.
        for (self.plan_bins.items, 0..) |b, bi| {
            const visible_offset: u32 = @intCast(self.visible_draw_ids.items.len);
            var visible_count: u32 = 0;

            for (self.bin_candidate_indices.items[b.start..][0..b.count]) |cand_idx| {
                const cand = self.candidates.items[cand_idx];
                const visible = !cand.has_bounds or frustumContainsSphere(
                    self.frustum_planes,
                    cand.world_bound_center,
                    cand.world_bound_radius,
                );
                if (visible) {
                    try self.visible_draw_ids.append(self.allocator, cand_idx);
                    try self.visible_stable_ids.append(self.allocator, cand.stable_id);
                    visible_count += 1;
                    if (self.execution_mode == .cpu_fallback) {
                        try self.cpu_fallback_draws.append(self.allocator, cand_idx);
                    }
                } else {
                    self.culled_camera_count += 1;
                }
            }

            const first_instance: u32 = if (self.execution_mode == .gpu_indirect_first_instance)
                visible_offset
            else
                0;

            try self.bins.append(self.allocator, .{
                .bin_index = @intCast(bi),
                .batch_key = b.key,
                .batch_key_hash = b.key.hash(),
                .candidate_start = b.start,
                .candidate_count = b.count,
                .visible_id_offset = visible_offset,
                .indirect_args = .{
                    .index_count = b.mesh_range.index_count,
                    .instance_count = visible_count,
                    .first_index = b.mesh_range.first_index,
                    .base_vertex = b.mesh_range.base_vertex,
                    .first_instance = first_instance,
                },
            });
        }

        self.barrier = .{
            .camera_key = self.camera_key,
            .frame_index = self.frame_index,
            .execution_mode = self.execution_mode,
            .requires_compute_pass_end_before_render_pass = self.execution_mode != .cpu_fallback,
            .indirect_args_size_bytes = @as(u64, self.bins.items.len) * @sizeOf(DrawIndexedIndirectArgs),
            .visible_ids_size_bytes = @as(u64, total_binned_candidates) * @sizeOf(u32),
        };
    }

    /// Adopts `gpu_visible` as the submitted set only when it matches the CPU oracle exactly.
    /// A mismatch forces `.cpu_fallback` with `.visible_set_mismatch`. Returns whether the GPU set was accepted.
    pub fn acceptGpuVisibleSet(self: *CameraCullingBuffer, gpu_visible: []const StableDrawId) bool {
        if (self.execution_mode == .cpu_fallback) {
            self.effective_execution_mode = .cpu_fallback;
            self.effective_fallback_reason = self.fallback_reason;
            return false;
        }
        if (gpu_visible.len != self.visible_stable_ids.items.len) {
            self.effective_execution_mode = .cpu_fallback;
            self.effective_fallback_reason = .visible_set_mismatch;
            return false;
        }
        for (gpu_visible, self.visible_stable_ids.items) |gpu_id, cpu_id| {
            if (!std.meta.eql(gpu_id, cpu_id)) {
                self.effective_execution_mode = .cpu_fallback;
                self.effective_fallback_reason = .visible_set_mismatch;
                return false;
            }
        }
        self.effective_execution_mode = self.execution_mode;
        self.effective_fallback_reason = .none;
        return true;
    }

    /// Production recording decision. A missing GPU set keeps `.cpu_fallback` with an identifiable reason.
    /// A present set is adopted only when `acceptGpuVisibleSet` matches the CPU oracle.
    pub fn recordProductionVisibleSet(self: *CameraCullingBuffer, gpu_visible: ?[]const StableDrawId) CullingExecutionMode {
        if (gpu_visible) |ids| {
            _ = self.acceptGpuVisibleSet(ids);
            return self.effective_execution_mode;
        }
        if (self.execution_mode == .cpu_fallback) {
            self.effective_execution_mode = .cpu_fallback;
            self.effective_fallback_reason = self.fallback_reason;
        } else {
            self.effective_execution_mode = .cpu_fallback;
            self.effective_fallback_reason = .recorder_uses_cpu_draws;
        }
        return self.effective_execution_mode;
    }

    /// Returns the slice of visible candidate indices belonging to `bin`.
    pub fn visibleIdsForBin(self: *const CameraCullingBuffer, bin: IndirectBin) []const u32 {
        const start: usize = bin.visible_id_offset;
        const count: usize = bin.indirect_args.instance_count;
        return self.visible_draw_ids.items[start .. start + count];
    }

    /// Counts shadow casters retained specifically from outside the main camera frustum.
    pub fn offCameraShadowCasterCount(self: *const CameraCullingBuffer) usize {
        var count: usize = 0;
        for (self.shadow_casters.items) |sc| {
            if (!sc.visible_to_main_camera) count += 1;
        }
        return count;
    }

    /// Selects shadow casters matching `light_layers` and intersecting `light_frustum`,
    /// preserving off-camera casters that still illuminate the visible view.
    pub fn filterShadowCastersForLight(
        self: *const CameraCullingBuffer,
        light_frustum: [6][4]f32,
        light_layers: u32,
        out_indices: *std.ArrayList(u32),
        allocator: std.mem.Allocator,
    ) !void {
        out_indices.clearRetainingCapacity();
        for (self.shadow_casters.items, 0..) |sc, i| {
            if (!pbr.layersOverlap(light_layers, sc.layers)) continue;
            if (sc.has_bounds and !frustumContainsSphere(light_frustum, sc.world_bound_center, sc.world_bound_radius)) {
                continue;
            }
            try out_indices.append(allocator, @intCast(i));
        }
    }
};

/// Pool of camera-owned `CameraCullingBuffer` instances keyed by `camera_key`.
///
/// Guarantees per-camera isolation across split-screen, PiP, and multi-view scenes,
/// and supports pruning stale camera entries after cameras are despawned.
pub const CameraCullingPool = struct {
    allocator: std.mem.Allocator,
    buffers: std.AutoHashMapUnmanaged(u64, CameraCullingBuffer) = .empty,
    stale_keys: std.ArrayList(u64) = .empty,

    /// Initializes an empty camera culling pool.
    pub fn init(allocator: std.mem.Allocator) CameraCullingPool {
        return .{ .allocator = allocator };
    }

    /// Releases all camera buffers and pool tracking storage.
    pub fn deinit(self: *CameraCullingPool) void {
        var it = self.buffers.valueIterator();
        while (it.next()) |buf| buf.deinit();
        self.buffers.deinit(self.allocator);
        self.stale_keys.deinit(self.allocator);
    }

    /// Returns the `CameraCullingBuffer` owned by `camera_key`, creating one if absent.
    pub fn getOrCreate(self: *CameraCullingPool, camera_key: u64) !*CameraCullingBuffer {
        const gop = try self.buffers.getOrPut(self.allocator, camera_key);
        if (!gop.found_existing) {
            gop.value_ptr.* = CameraCullingBuffer.init(self.allocator, camera_key);
        }
        return gop.value_ptr;
    }

    /// Returns a mutable pointer to an existing camera buffer, or `null` if unknown.
    pub fn get(self: *CameraCullingPool, camera_key: u64) ?*CameraCullingBuffer {
        return self.buffers.getPtr(camera_key);
    }

    /// Returns a const pointer to an existing camera buffer, or `null` if unknown.
    pub fn getConst(self: *const CameraCullingPool, camera_key: u64) ?*const CameraCullingBuffer {
        return self.buffers.getPtr(camera_key);
    }

    /// Returns the number of cameras currently tracked in the pool.
    pub fn cameraCount(self: *const CameraCullingPool) usize {
        return self.buffers.count();
    }

    /// Removes camera buffers not updated within `max_age_frames` of `current_frame`.
    pub fn pruneStale(self: *CameraCullingPool, current_frame: u64, max_age_frames: u64) !void {
        self.stale_keys.clearRetainingCapacity();
        try self.stale_keys.ensureTotalCapacity(self.allocator, self.buffers.count());
        var it = self.buffers.iterator();
        while (it.next()) |entry| {
            if (current_frame -% entry.value_ptr.frame_index > max_age_frames) {
                self.stale_keys.appendAssumeCapacity(entry.key_ptr.*);
            }
        }
        for (self.stale_keys.items) |key| {
            if (self.buffers.fetchRemove(key)) |removed| {
                var buf = removed.value;
                buf.deinit();
            }
        }
    }
};

// ============================================================================
// Unit tests (headless, deterministic)
// ============================================================================

fn unitBoxFrustum() [6][4]f32 {
    return .{
        .{ 1, 0, 0, 1 },
        .{ -1, 0, 0, 1 },
        .{ 0, 1, 0, 1 },
        .{ 0, -1, 0, 1 },
        .{ 0, 0, 1, 1 },
        .{ 0, 0, -1, 1 },
    };
}

fn shiftedBoxFrustum(offset_x: f32) [6][4]f32 {
    // Box [offset_x - 1, offset_x + 1] x [-1, 1] x [-1, 1]
    return .{
        .{ 1, 0, 0, 1 - offset_x },
        .{ -1, 0, 0, 1 + offset_x },
        .{ 0, 1, 0, 1 },
        .{ 0, -1, 0, 1 },
        .{ 0, 0, 1, 1 },
        .{ 0, 0, -1, 1 },
    };
}

test "StableDrawId and CameraCullingPool isolate candidates across multiple cameras" {
    var pool = CameraCullingPool.init(std.testing.allocator);
    defer pool.deinit();

    const cam_a: u64 = 0x1001;
    const cam_b: u64 = 0x2002;
    const entity_shared: u64 = 0xAA01;

    const id_a = StableDrawId{ .camera_key = cam_a, .entity_key = entity_shared, .submesh_index = 0 };
    const id_b = StableDrawId{ .camera_key = cam_b, .entity_key = entity_shared, .submesh_index = 0 };
    try std.testing.expect(!StableDrawId.eql(id_a, id_b));
    try std.testing.expect(id_a.hash() != id_b.hash());
    // Recomputing with same inputs is deterministic.
    try std.testing.expectEqual(id_a.hash(), (StableDrawId{ .camera_key = cam_a, .entity_key = entity_shared, .submesh_index = 0 }).hash());

    const buf_a = try pool.getOrCreate(cam_a);
    const buf_b = try pool.getOrCreate(cam_b);
    buf_a.resetForFrame(1, unitBoxFrustum());
    buf_b.resetForFrame(1, shiftedBoxFrustum(10.0));

    // Reject cross-camera candidate insertion.
    try std.testing.expectError(error.CameraOwnershipMismatch, buf_a.addCandidate(.{
        .stable_id = id_b,
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .batch_key = .{ .mesh_asset = 1 },
        .routing = .gpu_indirect_bin,
    }));

    // Same entity at origin: visible in cam_a, culled in cam_b.
    _ = try buf_a.addCandidate(.{
        .stable_id = id_a,
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = .{ .mesh_asset = 1 },
        .routing = .gpu_indirect_bin,
    });
    _ = try buf_b.addCandidate(.{
        .stable_id = id_b,
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = .{ .mesh_asset = 1 },
        .routing = .gpu_indirect_bin,
    });

    const cfg = CullingConfig{ .enabled = true };
    const caps = AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };
    try buf_a.buildPlan(cfg, caps);
    try buf_b.buildPlan(cfg, caps);

    try std.testing.expectEqual(@as(usize, 1), buf_a.visible_draw_ids.items.len);
    try std.testing.expectEqual(@as(usize, 0), buf_a.culled_camera_count);
    try std.testing.expectEqual(@as(usize, 0), buf_b.visible_draw_ids.items.len);
    try std.testing.expectEqual(@as(usize, 1), buf_b.culled_camera_count);

    // Pruning stale cameras removes only expired entries.
    buf_a.frame_index = 200;
    try pool.pruneStale(200, 120);
    try std.testing.expectEqual(@as(usize, 1), pool.cameraCount());
    try std.testing.expect(pool.getConst(cam_a) != null);
    try std.testing.expect(pool.getConst(cam_b) == null);
}

test "BatchKey groups compatible draws and separates pipeline, material, mesh, and skinning modes" {
    var buf = CameraCullingBuffer.init(std.testing.allocator, 1);
    defer buf.deinit();
    buf.resetForFrame(1, unitBoxFrustum());

    const base_key = BatchKey{
        .mesh_asset = 10,
        .material_handle_bits = 1,
        .alpha_mode = .opaque_,
        .pipeline_state = .{},
        .skinning_mode = .none,
        .layers = pbr.DEFAULT_LAYER,
    };

    // Two compatible draws -> should merge into 1 bin.
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 1 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = base_key,
        .routing = .gpu_indirect_bin,
    });
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 2 },
        .world_bound_center = .{ 0.2, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = base_key,
        .routing = .gpu_indirect_bin,
    });

    // Different mesh -> separate bin.
    var diff_mesh = base_key;
    diff_mesh.mesh_asset = 20;
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 3 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 24 },
        .batch_key = diff_mesh,
        .routing = .gpu_indirect_bin,
    });

    // Different material -> separate bin.
    var diff_mat = base_key;
    diff_mat.material_handle_bits = 2;
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 4 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = diff_mat,
        .routing = .gpu_indirect_bin,
    });

    // Different pipeline state (alpha mask + cull none) -> separate bin.
    var diff_pipe = base_key;
    diff_pipe.alpha_mode = .mask;
    diff_pipe.pipeline_state.cull = .none;
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 5 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = diff_pipe,
        .routing = .gpu_indirect_bin,
    });

    // Different skinning mode (animated bounds opted in) -> separate bin.
    var diff_skin = base_key;
    diff_skin.skinning_mode = .skinned_animated_bounds;
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 1, .entity_key = 6 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = diff_skin,
        .routing = .gpu_indirect_bin,
    });

    const cfg = CullingConfig{ .enabled = true, .allow_skinned_gpu_culling = true };
    const caps_with_fi = AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };
    try buf.buildPlan(cfg, caps_with_fi);

    try std.testing.expectEqual(CullingExecutionMode.gpu_indirect_first_instance, buf.execution_mode);
    try std.testing.expectEqual(@as(usize, 5), buf.bins.items.len);
    try std.testing.expectEqual(@as(u32, 2), buf.bins.items[0].indirect_args.instance_count);
    try std.testing.expectEqual(@as(u32, 0), buf.bins.items[0].indirect_args.first_instance);
    try std.testing.expectEqual(@as(u32, 2), buf.bins.items[1].visible_id_offset);
    try std.testing.expectEqual(@as(u32, 2), buf.bins.items[1].indirect_args.first_instance);

    // Without IndirectFirstInstance, first_instance must be 0 while visible_id_offset is preserved.
    var caps_no_fi = caps_with_fi;
    caps_no_fi.indirect_first_instance = false;
    try buf.buildPlan(cfg, caps_no_fi);
    try std.testing.expectEqual(CullingExecutionMode.gpu_indirect_base_offset_uniform, buf.execution_mode);
    try std.testing.expectEqual(@as(u32, 2), buf.bins.items[1].visible_id_offset);
    try std.testing.expectEqual(@as(u32, 0), buf.bins.items[1].indirect_args.first_instance);
}

test "Transparent draws are excluded from opaque indirect compaction and sorted back-to-front" {
    var buf = CameraCullingBuffer.init(std.testing.allocator, 7);
    defer buf.deinit();
    buf.resetForFrame(1, unitBoxFrustum());

    // Opaque draw -> enters indirect bin.
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 7, .entity_key = 10 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.2,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = .{ .mesh_asset = 1, .alpha_mode = .opaque_ },
        .routing = .gpu_indirect_bin,
        .alpha_mode = .opaque_,
        .camera_distance_sq = 4.0,
    });

    // Transparent draws added out of distance order (even if caller mistakenly passed .gpu_indirect_bin).
    const transparent_specs = [_]struct { entity: u64, dist_sq: f32, pos_x: f32 }{
        .{ .entity = 20, .dist_sq = 9.0, .pos_x = 0.0 },
        .{ .entity = 21, .dist_sq = 100.0, .pos_x = 0.0 },
        .{ .entity = 22, .dist_sq = 25.0, .pos_x = 0.0 },
        .{ .entity = 23, .dist_sq = 50.0, .pos_x = 50.0 }, // outside frustum -> culled
    };
    for (transparent_specs) |spec| {
        _ = try buf.addCandidate(.{
            .stable_id = .{ .camera_key = 7, .entity_key = spec.entity },
            .world_bound_center = .{ spec.pos_x, 0, 0 },
            .world_bound_radius = 0.2,
            .has_bounds = true,
            .batch_key = .{ .mesh_asset = 1, .alpha_mode = .blend },
            .routing = .gpu_indirect_bin, // buildPlan must still enforce transparent exclusion
            .alpha_mode = .blend,
            .camera_distance_sq = spec.dist_sq,
        });
    }

    const cfg = CullingConfig{ .enabled = true };
    const caps = AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };
    try buf.buildPlan(cfg, caps);

    // Only the opaque draw is binned.
    try std.testing.expectEqual(@as(usize, 1), buf.bins.items.len);
    try std.testing.expectEqual(@as(u32, 1), buf.bins.items[0].indirect_args.instance_count);

    // Visible transparent draws are sorted strictly back-to-front: 100 -> 25 -> 9.
    try std.testing.expectEqual(@as(usize, 3), buf.transparent_draws.items.len);
    try std.testing.expectEqual(@as(u64, 21), buf.transparent_draws.items[0].stable_id.entity_key);
    try std.testing.expectEqual(@as(u64, 22), buf.transparent_draws.items[1].stable_id.entity_key);
    try std.testing.expectEqual(@as(u64, 20), buf.transparent_draws.items[2].stable_id.entity_key);
    try std.testing.expectEqual(@as(usize, 1), buf.culled_camera_count);
}

test "Off-camera shadow casters are retained and filtered per light" {
    var buf = CameraCullingBuffer.init(std.testing.allocator, 3);
    defer buf.deinit();
    buf.resetForFrame(1, unitBoxFrustum());

    // Off-camera caster on layer 1 at x = 10 (outside main camera, inside light frustum centered at x = 10).
    try buf.addShadowCaster(.{
        .stable_id = .{ .camera_key = 3, .entity_key = 101 },
        .mesh_asset = 5,
        .model_matrix = math3d.Mat4.translation(10, 0, 0),
        .world_bound_center = .{ 10, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .layers = 0b001,
        .visible_to_main_camera = false,
    });
    // Off-camera caster on layer 2 at x = 10 (wrong light layer).
    try buf.addShadowCaster(.{
        .stable_id = .{ .camera_key = 3, .entity_key = 102 },
        .mesh_asset = 6,
        .model_matrix = math3d.Mat4.translation(10, 0, 0),
        .world_bound_center = .{ 10, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .layers = 0b010,
        .visible_to_main_camera = false,
    });
    // On-camera caster on layer 1 at origin (outside light frustum centered at x = 10).
    try buf.addShadowCaster(.{
        .stable_id = .{ .camera_key = 3, .entity_key = 103 },
        .mesh_asset = 7,
        .model_matrix = math3d.Mat4.identity(),
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .layers = 0b001,
        .visible_to_main_camera = true,
    });

    try std.testing.expectEqual(@as(usize, 3), buf.shadow_casters.items.len);
    try std.testing.expectEqual(@as(usize, 2), buf.offCameraShadowCasterCount());

    var light_casters: std.ArrayList(u32) = .empty;
    defer light_casters.deinit(std.testing.allocator);
    try buf.filterShadowCastersForLight(shiftedBoxFrustum(10.0), 0b001, &light_casters, std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), light_casters.items.len);
    try std.testing.expectEqual(@as(u64, 101), buf.shadow_casters.items[light_casters.items[0]].stable_id.entity_key);
}

test "Feature-gated fallback and compute-to-render barrier validation" {
    const full_caps = AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };

    // Disabled by default -> cpu_fallback.
    const disabled = resolveExecutionMode(.{}, full_caps, 10, 2);
    try std.testing.expectEqual(CullingExecutionMode.cpu_fallback, disabled.mode);
    try std.testing.expectEqual(FallbackReason.feature_disabled, disabled.fallback_reason);

    // Missing compute support -> cpu_fallback.
    var no_compute = full_caps;
    no_compute.compute_shaders = false;
    const res_no_compute = resolveExecutionMode(.{ .enabled = true }, no_compute, 10, 2);
    try std.testing.expectEqual(FallbackReason.missing_compute_support, res_no_compute.fallback_reason);

    // Missing indirect draw support -> cpu_fallback.
    var no_indirect = full_caps;
    no_indirect.indirect_draw = false;
    const res_no_indirect = resolveExecutionMode(.{ .enabled = true }, no_indirect, 10, 2);
    try std.testing.expectEqual(FallbackReason.missing_indirect_draw_support, res_no_indirect.fallback_reason);

    // Storage limit exceeded -> cpu_fallback.
    var tiny_storage = full_caps;
    tiny_storage.max_storage_buffer_binding_size = 16;
    const res_tiny = resolveExecutionMode(.{ .enabled = true }, tiny_storage, 10, 2);
    try std.testing.expectEqual(FallbackReason.storage_buffer_limit_exceeded, res_tiny.fallback_reason);

    // Candidate overflow -> cpu_fallback.
    const res_overflow = resolveExecutionMode(.{ .enabled = true, .max_candidates_per_camera = 4 }, full_caps, 5, 1);
    try std.testing.expectEqual(FallbackReason.candidate_capacity_overflow, res_overflow.fallback_reason);

    // Skinned static bounds and custom materials route to cpu_fallback by default.
    try std.testing.expectEqual(DrawRouting.cpu_fallback, classifyDrawRouting(.{ .enabled = true }, .{
        .has_bounds = true,
        .skinning_mode = .skinned_static_bounds,
    }));
    try std.testing.expectEqual(DrawRouting.cpu_fallback, classifyDrawRouting(.{ .enabled = true }, .{
        .has_bounds = true,
        .is_custom_material = true,
    }));

    // Compute-to-render barrier enforcement.
    var buf = CameraCullingBuffer.init(std.testing.allocator, 99);
    defer buf.deinit();
    buf.resetForFrame(5, unitBoxFrustum());
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 99, .entity_key = 1 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 0.5,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 36 },
        .batch_key = .{ .mesh_asset = 1 },
        .routing = .gpu_indirect_bin,
    });
    try buf.buildPlan(.{ .enabled = true }, full_caps);

    try std.testing.expectError(error.CameraMismatch, buf.barrier.validateForRenderPass(100, 2));
    try std.testing.expectError(error.MissingComputeDispatch, buf.barrier.validateForRenderPass(99, 2));
    buf.barrier.markComputeDispatched(2);
    try std.testing.expectError(error.InvalidPassOrder, buf.barrier.validateForRenderPass(99, 2));
    try buf.barrier.validateForRenderPass(99, 3);
    try std.testing.expect(buf.barrier.barrier_validated);

    // Invalid bounds are rejected deterministically.
    try std.testing.expectError(error.InvalidBounds, buf.addCandidate(.{
        .stable_id = .{ .camera_key = 99, .entity_key = 2 },
        .world_bound_center = .{ std.math.nan(f32), 0, 0 },
        .world_bound_radius = 1.0,
        .has_bounds = true,
        .batch_key = .{ .mesh_asset = 1 },
    }));
}

test "Transparent depth sort keeps finite draws back-to-front around a NaN camera distance" {
    var buf = CameraCullingBuffer.init(std.testing.allocator, 7);
    defer buf.deinit();
    buf.resetForFrame(1, unitBoxFrustum());

    // A non-finite transform yields no valid bounds and a NaN distance; it must not break the ordering.
    const specs = [_]struct { entity: u64, dist_sq: f32 }{
        .{ .entity = 20, .dist_sq = 9.0 },
        .{ .entity = 30, .dist_sq = std.math.nan(f32) },
        .{ .entity = 21, .dist_sq = 100.0 },
        .{ .entity = 22, .dist_sq = 25.0 },
    };
    for (specs) |spec| {
        const finite = !std.math.isNan(spec.dist_sq);
        _ = try buf.addCandidate(.{
            .stable_id = .{ .camera_key = 7, .entity_key = spec.entity },
            .world_bound_center = .{ 0, 0, 0 },
            .world_bound_radius = 0.2,
            .has_bounds = finite,
            .batch_key = .{ .mesh_asset = 1, .alpha_mode = .blend },
            .routing = .cpu_fallback,
            .alpha_mode = .blend,
            .camera_distance_sq = spec.dist_sq,
        });
    }
    try buf.buildPlan(.{ .enabled = true }, .{});

    // NaN sorts as infinitely far (drawn first); finite draws stay strictly back-to-front.
    const expected = [_]u64{ 30, 21, 22, 20 };
    try std.testing.expectEqual(expected.len, buf.transparent_draws.items.len);
    for (expected, buf.transparent_draws.items) |entity, draw| {
        try std.testing.expectEqual(entity, draw.stable_id.entity_key);
    }
}

test "GPU culling keeps the CPU visible set and records the effective fallback" {
    var buf = CameraCullingBuffer.init(std.testing.allocator, 3);
    defer buf.deinit();
    buf.resetForFrame(1, .{
        .{ 1, 0, 0, 10 },
        .{ -1, 0, 0, 10 },
        .{ 0, 1, 0, 10 },
        .{ 0, -1, 0, 10 },
        .{ 0, 0, 1, 10 },
        .{ 0, 0, -1, 10 },
    });
    _ = try buf.addCandidate(.{
        .stable_id = .{ .camera_key = 3, .entity_key = 1 },
        .world_bound_center = .{ 0, 0, 0 },
        .world_bound_radius = 1,
        .has_bounds = true,
        .mesh_range = .{ .index_count = 3 },
        .batch_key = .{ .mesh_asset = 1 },
        .routing = .gpu_indirect_bin,
    });
    const caps = AdapterCullingCapabilities{
        .compute_shaders = true,
        .indirect_draw = true,
        .indirect_first_instance = true,
        .max_storage_buffer_binding_size = 1024 * 1024,
    };
    try buf.buildPlan(.{ .enabled = true }, caps);
    try std.testing.expectEqual(CullingExecutionMode.gpu_indirect_first_instance, buf.execution_mode);
    try std.testing.expectEqual(CullingExecutionMode.cpu_fallback, buf.effective_execution_mode);
    try std.testing.expectEqual(FallbackReason.recorder_uses_cpu_draws, buf.effective_fallback_reason);

    const wrong = [_]StableDrawId{.{ .camera_key = 3, .entity_key = 99 }};
    try std.testing.expect(!buf.acceptGpuVisibleSet(&wrong));
    try std.testing.expectEqual(FallbackReason.visible_set_mismatch, buf.effective_fallback_reason);

    try std.testing.expect(buf.acceptGpuVisibleSet(buf.visible_stable_ids.items));
    try std.testing.expectEqual(CullingExecutionMode.gpu_indirect_first_instance, buf.effective_execution_mode);
    try std.testing.expectEqual(FallbackReason.none, buf.effective_fallback_reason);
}
