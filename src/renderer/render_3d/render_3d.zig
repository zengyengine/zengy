//! Optional 3D Renderer Foundation Package (`official.render.3d`).
//!
//! Provides Phase E 3D foundation:
//! - `Transform3D`, `Camera3D`, `MeshRef` ECS components
//! - `math3d` (column-major `Mat4`, `Vec3`, `lookAt`, `[0..1]` `perspective`, 6-plane `Frustum`)
//! - `gltf` (minimal glTF 2.0 JSON + base64/binary mesh importer + procedural cube)
//! - `Render3DService` (`engine.render.3d/1`) extracting visible meshes with frustum culling
//!   and precomputed `mvp_matrix` during `.render_extract`.

const std = @import("std");
const log = std.log.scoped(.render_3d);
const engine = @import("engine");
const camera = @import("camera");
const scene = @import("scene");
const assets = @import("assets");
pub const animation = @import("animation");
pub const math3d = @import("math3d.zig");
/// Bounded GPU-driven sphere-culling workload and its deterministic CPU reference.
pub const gpu_culling = @import("gpu_culling.zig");
/// Production per-camera GPU culling contracts, batch binning, transparent policy,
/// shadow-caster tracking, and compute-to-render barrier validation.
pub const culling_contracts = @import("culling_contracts.zig");
pub const brdf_math = @import("brdf_math.zig");
pub const gltf = @import("gltf.zig");
pub const gltf_asset_loader = @import("gltf_asset_loader.zig");
pub const GltfMeshAsset = gltf_asset_loader.GltfMeshAsset;
pub const GltfRuntimeBridge = gltf_asset_loader.GltfRuntimeBridge;
pub const MeshBounds = gltf_asset_loader.MeshBounds;
pub const BRIDGE_ID_NAMESPACE_BIT = gltf_asset_loader.BRIDGE_ID_NAMESPACE_BIT;
pub const ColorSpace = gltf_asset_loader.ColorSpace;
pub const GpuResourceHooks = gltf_asset_loader.GpuResourceHooks;
pub const RendererResourceBackend = gltf_asset_loader.RendererResourceBackend;
pub const registerGltfLoaders = gltf_asset_loader.registerGltfLoaders;
pub const pbr = @import("pbr.zig");
/// Public custom shader and material contracts for 3D rendering.
pub const materials = @import("materials.zig");
/// Material binding layout generation from named parameters and texture slots (CPU only).
pub const material_layout = @import("material_layout.zig");
pub const shaders = @import("shaders.zig");
pub const shader_buffer = @import("shader_buffer.zig");
pub const pipeline_cache = @import("pipeline_cache.zig");
pub const wesl_library = @import("wesl_library.zig");
pub const ibl = @import("ibl.zig");
pub const cluster = @import("cluster.zig");
/// Plans which instance bytes a backend write must transmit.
pub const instance_upload = @import("instance_upload.zig");

/// Owner ID used when registering 3D rendering services and components.
pub const MODULE_OWNER_ID: u64 = 2009;

const ModuleOwnership = struct {
    owns_render_service: bool,
    owns_material_registry: bool,
    owns_gltf_bridge: bool,
    owns_ambient_light: bool,
    owns_sky_environment: bool,
    owns_fog_settings: bool,
};

/// 3D spatial transform component.
pub const Transform3D = struct {
    /// Translation in world units.
    position: [3]f32 = .{ 0, 0, 0 },
    /// Euler rotation angles in radians, composed in Y * X * Z order.
    rotation_euler: [3]f32 = .{ 0, 0, 0 },
    /// Per-axis scale; negative values mirror the mesh.
    scale: [3]f32 = .{ 1, 1, 1 },

    /// Converts local position, Euler rotation (`Y * X * Z` order), and scale into a 4x4 model matrix.
    pub fn toModelMatrix(self: Transform3D) math3d.Mat4 {
        const t = math3d.Mat4.translation(self.position[0], self.position[1], self.position[2]);
        const ry = math3d.Mat4.rotationY(self.rotation_euler[1]);
        const rx = math3d.Mat4.rotationX(self.rotation_euler[0]);
        const rz = math3d.Mat4.rotationZ(self.rotation_euler[2]);
        const s = math3d.Mat4.scale(self.scale[0], self.scale[1], self.scale[2]);
        return math3d.Mat4.mul(t, math3d.Mat4.mul(ry, math3d.Mat4.mul(rx, math3d.Mat4.mul(rz, s))));
    }
};

/// World transform an entity renders with, resolved from the transform components it carries.
pub const RenderTransform = struct {
    /// Component that supplied the transform.
    pub const Source = enum { presentation, global, transform_3d };

    /// Column-major world matrix.
    model: math3d.Mat4,
    /// World-space position, the translation of `model`.
    position: [3]f32,
    /// Largest per-axis scale, used to grow bounding radii.
    max_scale: f32,
    source: Source,

    /// Picks an active `PresentationTransform3D`, else `GlobalTransform3D`, else `Transform3D`. Returns `null` when
    /// none applies; such an entity is not rendered.
    pub fn resolve(
        presentation: ?*const scene.incremental.PresentationTransform3D,
        global: ?*const scene.incremental.GlobalTransform3D,
        transform: ?*const Transform3D,
    ) ?RenderTransform {
        if (presentation) |p| if (p.active) return fromMatrix(p.m, .presentation);
        if (global) |g| return fromMatrix(g.m, .global);
        const t = transform orelse return null;
        return .{
            .model = t.toModelMatrix(),
            .position = t.position,
            .max_scale = @max(@abs(t.scale[0]), @max(@abs(t.scale[1]), @abs(t.scale[2]))),
            .source = .transform_3d,
        };
    }

    /// Resolves the transform `entity` renders with from its components in `world`.
    pub fn ofEntity(world: *const engine.World, entity: engine.EntityHandle) ?RenderTransform {
        return resolve(
            world.getConst(entity, scene.incremental.PresentationTransform3D),
            world.getConst(entity, scene.incremental.GlobalTransform3D),
            world.getConst(entity, Transform3D),
        );
    }

    fn fromMatrix(m: [16]f32, source: Source) RenderTransform {
        const sx = @sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
        const sy = @sqrt(m[4] * m[4] + m[5] * m[5] + m[6] * m[6]);
        const sz = @sqrt(m[8] * m[8] + m[9] * m[9] + m[10] * m[10]);
        return .{
            .model = .{ .m = m },
            .position = .{ m[12], m[13], m[14] },
            .max_scale = @max(sx, @max(sy, sz)),
            .source = source,
        };
    }
};

/// Reference to a mesh asset handle, material ID, tint color, and local bounding sphere (> 0 enables frustum culling).
pub const MeshRef = struct {
    mesh_asset: u64,
    material_id: u32 = 0,
    material_handle: ?pbr.MaterialHandle = null,
    bounds_radius: f32 = 0.0,
    bounds_offset: [3]f32 = .{ 0.0, 0.0, 0.0 },
    bounds_override: bool = false,
    color: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    vertex_layout_hash: u64 = 0,
};

/// Points a mesh entity at the entity whose `animation.MorphWeights` drive its morph targets.
///
/// `spawnGltfScene` adds it to the primitive entities of multi-primitive glTF meshes, whose node entity owns the
/// weights. Extraction reads `MorphWeights` from the draw entity itself first, then from `source`, then from the
/// `scene.skin.SkinBinding` skeleton.
pub const MorphWeightsBinding = struct {
    /// Entity carrying the `animation.MorphWeights` component.
    source: engine.EntityHandle,
};

/// Maximum number of pre-authored lower-detail meshes attached to one `MeshRef`.
pub const MAX_MESH_LOD_LEVELS: usize = 4;

/// One replacement mesh selected after `switch_distance` world units from the camera.
pub const MeshLodLevel = struct {
    /// Logical glTF mesh ID or live renderer mesh handle for this detail level.
    mesh_asset: u64 = 0,
    /// Distance boundary that enters this level when moving away from the camera.
    switch_distance: f32 = 0,
    /// Optional model-space culling sphere; zero uses bounds published by the glTF asset bridge.
    bounds_radius: f32 = 0,
    /// Model-space center of the optional culling sphere.
    bounds_offset: [3]f32 = .{ 0, 0, 0 },
};

/// Pre-authored mesh levels for a static `MeshRef`; level zero is the mesh in `MeshRef` itself.
/// Distances and hysteresis use world units; hysteresis prevents rapid level changes near a boundary.
pub const MeshLod = struct {
    /// Replacement meshes in increasing distance order; level zero remains the base `MeshRef`.
    levels: [MAX_MESH_LOD_LEVELS]MeshLodLevel = @splat(.{}),
    /// Number of active replacement entries in `levels`.
    level_count: u8 = 0,
    /// Distance margin, in world units, applied on both sides of each switch boundary.
    hysteresis: f32 = 1,

    /// Rejects empty asset IDs, non-finite distances, unsorted thresholds, and overlapping hysteresis bands.
    pub fn validate(self: MeshLod) !void {
        if (@as(usize, self.level_count) > MAX_MESH_LOD_LEVELS or !std.math.isFinite(self.hysteresis) or self.hysteresis < 0) {
            return error.InvalidMeshLodConfiguration;
        }
        var previous_distance: f32 = 0;
        for (self.levels[0..@as(usize, self.level_count)]) |level| {
            if (level.mesh_asset == 0 or !std.math.isFinite(level.switch_distance) or level.switch_distance <= previous_distance) {
                return error.InvalidMeshLodConfiguration;
            }
            if (!std.math.isFinite(level.bounds_radius) or level.bounds_radius < 0) return error.InvalidMeshLodConfiguration;
            for (level.bounds_offset) |offset| {
                if (!std.math.isFinite(offset)) return error.InvalidMeshLodConfiguration;
            }
            if (self.hysteresis * 2 >= level.switch_distance - previous_distance) return error.InvalidMeshLodConfiguration;
            previous_distance = level.switch_distance;
        }
    }

    /// Selects the current level index, where zero keeps the `MeshRef` mesh and higher values select `levels`.
    pub fn selectLevel(self: MeshLod, distance_world: f32, previous_level: u8) !u8 {
        try self.validate();
        if (!std.math.isFinite(distance_world) or distance_world < 0) return error.InvalidMeshLodDistance;
        var selected = @min(previous_level, self.level_count);
        while (selected < self.level_count and distance_world > self.levels[selected].switch_distance + self.hysteresis) : (selected += 1) {}
        while (selected > 0 and distance_world < self.levels[selected - 1].switch_distance - self.hysteresis) : (selected -= 1) {}
        return selected;
    }
};

/// Extracted 3D draw item prepared during `.render_extract`.
pub const ExtractedMeshDraw = struct {
    entity: engine.EntityHandle,
    position: [3]f32,
    model_matrix: math3d.Mat4,
    mvp_matrix: math3d.Mat4,
    color: [4]f32,
    mesh_asset: u64,
    material_id: u32,
    material_handle: ?pbr.MaterialHandle,
    material_type_id: u64 = 0,
    spec_key_hash: u64 = 0,
    pipeline_state: materials.MaterialPipelineState = .{},
    bounds_expansion: f32 = 0.0,
    custom_uniforms: ?[]const u8 = null,
    custom_vs_wgsl: ?[]const u8 = null,
    custom_fs_wgsl: ?[]const u8 = null,
    vertex_entry: []const u8 = "main",
    fragment_entry: []const u8 = "main",
    custom_prepass_vs_wgsl: ?[]const u8 = null,
    custom_prepass_fs_wgsl: ?[]const u8 = null,
    prepass_vertex_entry: []const u8 = "main",
    prepass_fragment_entry: []const u8 = "main",
    custom_shadow_vs_wgsl: ?[]const u8 = null,
    custom_shadow_fs_wgsl: ?[]const u8 = null,
    shadow_vertex_entry: []const u8 = "main",
    shadow_fragment_entry: []const u8 = "main",
    custom_bindings: []const materials.BindingDesc = &.{},
    custom_resources: []const materials.CustomResourceBinding = &.{},
    is_skinned: bool = false,
    sample_count: u8 = 1,
    vertex_layout_hash: u64 = 0,
    resolved_material: ?pbr.StandardMaterial = null,
    bounds_radius: f32 = 0.0,
    layers: u32 = pbr.DEFAULT_LAYER,
    joint_matrices: ?[]const [16]f32 = null,
    /// Copy of the morph target weights driving this draw (see `MorphWeightsBinding`), or null without weights.
    morph_weights: ?animation.MorphWeights = null,
};

/// Lightweight shadow-caster draw item for meshes outside the main camera frustum.
pub const ShadowCasterDraw = struct {
    mesh_asset: u64,
    model_matrix: math3d.Mat4,
    material_handle: ?pbr.MaterialHandle = null,
    material_type_id: u64 = 0,
    material_revision: u32 = 0,
    spec_key_hash: u64 = 0,
    pipeline_state: materials.MaterialPipelineState = .{},
    bounds_expansion: f32 = 0.0,
    custom_uniforms: ?[]const u8 = null,
    custom_vs_wgsl: ?[]const u8 = null,
    custom_fs_wgsl: ?[]const u8 = null,
    custom_shadow_vs_wgsl: ?[]const u8 = null,
    custom_shadow_fs_wgsl: ?[]const u8 = null,
    shadow_vertex_entry: []const u8 = "main",
    shadow_fragment_entry: []const u8 = "main",
    custom_bindings: []const materials.BindingDesc = &.{},
    custom_resources: []const materials.CustomResourceBinding = &.{},
    is_skinned: bool = false,
    sample_count: u8 = 1,
    vertex_layout_hash: u64 = 0,
    resolved_material: ?pbr.StandardMaterial = null,
    layers: u32 = pbr.DEFAULT_LAYER,
    joint_matrices: ?[]const [16]f32 = null,
    /// Copy of the morph target weights driving this caster, or null without weights.
    morph_weights: ?animation.MorphWeights = null,
};

/// Extracts visible 3D meshes, lights, environment, and post-processing state for GPU submission.
pub const Render3DService = struct {
    const LodHistory = struct {
        level: u8,
        last_seen_frame: u64,
    };

    allocator: std.mem.Allocator,
    shader_lib: shaders.ShaderLibrary,
    shader_reload_cache: shaders.ShaderReloadCache,
    shader_validator: ?shaders.ShaderReloadCache.Validator = null,
    shader_validator_context: ?*anyopaque = null,
    shader_buffers: shader_buffer.ShaderBufferRegistry,
    pipeline_cache: pipeline_cache.PipelineCache,
    compute_dispatches: std.ArrayList(materials.ComputeDispatchDesc) = .empty,
    shader_uri_ids: std.StringHashMapUnmanaged(u64) = .empty,
    extracted_draws: std.ArrayList(ExtractedMeshDraw),
    shadow_casters: std.ArrayList(ShadowCasterDraw) = .empty,
    directional_lights: std.ArrayList(pbr.ExtractedDirectionalLight) = .empty,
    point_lights: std.ArrayList(pbr.ExtractedPointLight) = .empty,
    spot_lights: std.ArrayList(pbr.ExtractedSpotLight) = .empty,
    rect_lights: std.ArrayList(pbr.ExtractedRectLight) = .empty,
    extracted_decal: ?pbr.ExtractedDecal = null,
    reflection_probes: std.ArrayList(pbr.ExtractedReflectionProbe) = .empty,
    pbr_frame: pbr.ExtractedPbrFrame = .{},
    pbr_backend: ?pbr.PbrBackendVTable = null,
    gltf_bridge: ?*const GltfRuntimeBridge = null,
    pending_asset_events: std.ArrayList(assets.AssetEvent) = .empty,
    asset_event_sub_id: ?u64 = null,
    active_cameras: usize,
    culled_count: usize,
    sample_count: u8 = 1,
    lod_frame_index: u64 = 0,
    lod_history: std.AutoHashMapUnmanaged(u128, LodHistory) = .empty,
    /// Entries removed from `lod_history` since its last tombstone purge (see `putLodHistory`).
    lod_history_tombstones: usize = 0,
    stale_lod_keys: std.ArrayList(u128) = .empty,
    /// Feature-gate and capacity configuration for production per-camera GPU culling contracts.
    culling_config: culling_contracts.CullingConfig = .{},
    /// Active adapter culling capabilities (defaults to headless/CPU-only fallback).
    culling_capabilities: culling_contracts.AdapterCullingCapabilities = .{},
    /// Camera-owned candidate buffers, indirect bins, transparent queues, and shadow-caster lists.
    camera_culling_pool: culling_contracts.CameraCullingPool,
    view_proj: math3d.Mat4,
    viewport_aspect: f32,

    /// Initializes a `Render3DService` with built-in WESL modules, shader reload cache,
    /// storage buffer registry, pipeline specialization cache, and a default 16:9 viewport aspect ratio.
    pub fn init(allocator: std.mem.Allocator) !Render3DService {
        var shader_lib = shaders.ShaderLibrary.init(allocator);
        errdefer shader_lib.deinit();
        try wesl_library.registerBuiltinModules(&shader_lib);

        var reload_cache = shaders.ShaderReloadCache.init(allocator);
        errdefer reload_cache.deinit();
        try wesl_library.registerBuiltinModules(&reload_cache.library);

        return .{
            .allocator = allocator,
            .shader_lib = shader_lib,
            .shader_reload_cache = reload_cache,
            .shader_buffers = shader_buffer.ShaderBufferRegistry.init(allocator),
            .pipeline_cache = pipeline_cache.PipelineCache.init(allocator, null),
            .extracted_draws = .empty,
            .camera_culling_pool = culling_contracts.CameraCullingPool.init(allocator),
            .active_cameras = 0,
            .culled_count = 0,
            .view_proj = math3d.Mat4.identity(),
            .viewport_aspect = 16.0 / 9.0,
        };
    }

    /// Releases extracted draw/light lists, shader caches, pipeline cache, and queued asset events.
    pub fn deinit(self: *Render3DService) void {
        self.clearComputeDispatches();
        self.compute_dispatches.deinit(self.allocator);
        var uri_it = self.shader_uri_ids.keyIterator();
        while (uri_it.next()) |k| self.allocator.free(k.*);
        self.shader_uri_ids.deinit(self.allocator);
        self.pipeline_cache.deinit(null);
        self.shader_buffers.deinit();
        self.shader_reload_cache.deinit();
        self.shader_lib.deinit();
        self.extracted_draws.deinit(self.allocator);
        self.shadow_casters.deinit(self.allocator);
        self.directional_lights.deinit(self.allocator);
        self.point_lights.deinit(self.allocator);
        self.spot_lights.deinit(self.allocator);
        self.rect_lights.deinit(self.allocator);
        self.reflection_probes.deinit(self.allocator);
        self.lod_history.deinit(self.allocator);
        self.stale_lod_keys.deinit(self.allocator);
        self.camera_culling_pool.deinit();
        for (self.pending_asset_events.items) |ev| {
            self.allocator.free(ev.uri);
            if (ev.error_name) |err| self.allocator.free(err);
        }
        self.pending_asset_events.deinit(self.allocator);
    }

    fn cloneComputeDispatch(self: *Render3DService, desc: materials.ComputeDispatchDesc) !materials.ComputeDispatchDesc {
        return desc.clone(self.allocator);
    }

    fn freeComputeDispatch(self: *Render3DService, desc: materials.ComputeDispatchDesc) void {
        desc.deinitOwned(self.allocator);
    }

    /// Frees any owned slices on queued compute dispatches and clears the queue.
    pub fn clearComputeDispatches(self: *Render3DService) void {
        for (self.compute_dispatches.items) |desc| {
            self.freeComputeDispatch(desc);
        }
        self.compute_dispatches.clearRetainingCapacity();
    }

    /// Queues a compute dispatch to be submitted during `.render_extract`, cloning any owned binding/resource slices.
    pub fn dispatchCompute(self: *Render3DService, desc: materials.ComputeDispatchDesc) !void {
        const owned = try self.cloneComputeDispatch(desc);
        errdefer self.freeComputeDispatch(owned);
        try self.compute_dispatches.append(self.allocator, owned);
    }

    /// Sets the active MSAA sample count used for forward pass pipeline specialization.
    pub fn setSampleCount(self: *Render3DService, count: u8) void {
        if (count > 0) self.sample_count = count;
    }

    /// Associates a shader asset URI with a numeric `ShaderHandle.id` for hot-reload propagation.
    pub fn registerShaderUri(self: *Render3DService, uri: []const u8, shader_id: u64) !void {
        if (self.shader_uri_ids.getEntry(uri)) |existing| {
            existing.value_ptr.* = shader_id;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, uri);
        errdefer self.allocator.free(key_copy);
        try self.shader_uri_ids.put(self.allocator, key_copy, shader_id);
    }

    /// Computes a deterministic fallback `ShaderHandle.id` from a shader URI.
    pub fn shaderIdFromUri(uri: []const u8) u64 {
        return std.hash.Wyhash.hash(0x5348414445525552, uri);
    }

    /// Discovers unique WESL/WGSL import URIs referenced by `source` relative to `uri`.
    pub fn discoverShaderDependencies(allocator: std.mem.Allocator, uri: []const u8, source: []const u8) ![][]u8 {
        var deps: std.ArrayList([]u8) = .empty;
        errdefer {
            for (deps.items) |d| allocator.free(d);
            deps.deinit(allocator);
        }
        var lines = std.mem.splitScalar(u8, source, '\n');
        while (lines.next()) |line| {
            const parsed = shaders.parseImportLine(allocator, uri, line) catch continue;
            if (parsed) |dep_uri| {
                var duplicate = false;
                for (deps.items) |existing| {
                    if (std.mem.eql(u8, existing, dep_uri)) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) {
                    allocator.free(dep_uri);
                } else {
                    try deps.append(allocator, dep_uri);
                }
            }
        }
        return deps.toOwnedSlice(allocator);
    }

    /// Frees a dependency URI slice returned by `discoverShaderDependencies`.
    pub fn freeShaderDependencies(allocator: std.mem.Allocator, deps: [][]u8) void {
        for (deps) |d| allocator.free(d);
        allocator.free(deps);
    }

    /// Registers a shader URI and source into `shader_reload_cache` so its WESL imports
    /// are tracked for hot-reload propagation.
    pub fn registerShaderWithImports(
        self: *Render3DService,
        uri: []const u8,
        source: []const u8,
        shader_id: u64,
        features: shaders.ShaderFeatureSet,
    ) !usize {
        try self.registerShaderUri(uri, shader_id);
        try self.shader_reload_cache.library.register(uri, source);
        return self.shader_reload_cache.add(uri, features);
    }

    fn onAssetEvent(user_data: ?*anyopaque, env: engine.EventEnvelope) void {
        const svc: *Render3DService = @ptrCast(@alignCast(user_data orelse return));
        var it = std.mem.splitScalar(u8, env.payload, '|');
        const kind_str = it.next() orelse return;
        const ver_str = it.next() orelse return;
        const uri_slice = it.next() orelse return;
        const err_slice = it.next();

        const kind = std.meta.stringToEnum(assets.AssetEventKind, kind_str) orelse return;
        const version = std.fmt.parseInt(u32, ver_str, 10) catch return;
        const uri_copy = svc.allocator.dupe(u8, uri_slice) catch return;
        const err_copy: ?[]const u8 = if (err_slice) |e|
            svc.allocator.dupe(u8, e) catch {
                svc.allocator.free(uri_copy);
                return;
            }
        else
            null;

        svc.pending_asset_events.append(svc.allocator, .{
            .kind = kind,
            .handle = @bitCast(env.entity_handle),
            .uri = uri_copy,
            .version = version,
            .error_name = err_copy,
        }) catch {
            svc.allocator.free(uri_copy);
            if (err_copy) |e| svc.allocator.free(e);
        };
    }

    /// Registers an optional PBR rendering backend (`PbrBackendVTable`).
    pub fn setPbrBackend(self: *Render3DService, backend: ?pbr.PbrBackendVTable) void {
        self.pbr_backend = backend;
    }

    /// Registers an optional `GltfRuntimeBridge` used by `extract3DSystem` to resolve
    /// logical mesh IDs to GPU handles and read live bounding spheres.
    pub fn setGltfBridge(self: *Render3DService, bridge: ?*const GltfRuntimeBridge) void {
        self.gltf_bridge = bridge;
    }

    /// Updates the viewport aspect ratio when both `width` and `height` are positive.
    pub fn setViewportSize(self: *Render3DService, width: f32, height: f32) void {
        if (width > 0.0 and height > 0.0) {
            self.viewport_aspect = width / height;
        }
    }

    /// Returns the number of extracted 3D mesh draws recorded for the current frame.
    pub fn drawCount(self: *const Render3DService) usize {
        return self.extracted_draws.items.len;
    }

    /// Configures the feature gate and capacity limits for production per-camera culling contracts. Takes effect at
    /// the next extraction; plans are only built when `CullingConfig.needsPlan` returns `true`.
    pub fn setCullingConfig(self: *Render3DService, config: culling_contracts.CullingConfig) void {
        self.culling_config = config;
    }

    /// Reports the active GPU adapter's culling capabilities (defaults to headless CPU fallback).
    pub fn setCullingCapabilities(self: *Render3DService, caps: culling_contracts.AdapterCullingCapabilities) void {
        self.culling_capabilities = caps;
    }

    /// Returns the isolated culling buffer owned by `camera_key`, or `null` if that camera has not extracted yet.
    /// Its candidates, shadow casters, bins and draw lists stay empty unless `setCullingConfig` asked for a plan with
    /// `enabled` or `plan_when_disabled`; the execution mode, fallback reason and `culled_camera_count` are always set.
    pub fn cameraCullingBuffer(self: *const Render3DService, camera_key: u64) ?*const culling_contracts.CameraCullingBuffer {
        return self.camera_culling_pool.getConst(camera_key);
    }

    fn pruneLodHistory(self: *Render3DService) !void {
        self.stale_lod_keys.clearRetainingCapacity();
        try self.stale_lod_keys.ensureTotalCapacity(self.allocator, self.lod_history.count());
        var it = self.lod_history.iterator();
        while (it.next()) |entry| {
            if (self.lod_frame_index -% entry.value_ptr.last_seen_frame > 120) {
                self.stale_lod_keys.appendAssumeCapacity(entry.key_ptr.*);
            }
        }
        for (self.stale_lod_keys.items) |key| {
            if (self.lod_history.remove(key)) self.lod_history_tombstones += 1;
        }
        try self.camera_culling_pool.pruneStale(self.lod_frame_index, 120);
    }

    /// Records the LOD level selected for a camera/entity pair. Keys embed the entity generation, so a pruned key
    /// never comes back, and Zig's hash map keeps a tombstone per removal without regrowing. LOD entity churn would
    /// turn every free slot into a tombstone and every lookup of a new entity would probe the whole table, so the
    /// map is rehashed in place (no allocation, same capacity) once tombstones reach half of the slots without a
    /// live entry; the amortized cost per removal stays O(1).
    fn putLodHistory(self: *Render3DService, key: u128, entry: LodHistory) !void {
        try self.lod_history.ensureUnusedCapacity(self.allocator, 1);
        if (self.lod_history_tombstones != 0 and
            self.lod_history_tombstones * 2 >= self.lod_history.capacity() - self.lod_history.count())
        {
            self.lod_history.rehash(std.hash_map.AutoContext(u128){});
            self.lod_history_tombstones = 0;
        }
        self.lod_history.putAssumeCapacity(key, entry);
    }
};

fn rotateDir(
    local_dir: [3]f32,
    gt_opt: ?*const scene.incremental.GlobalTransform3D,
    t_opt: ?*const Transform3D,
) [3]f32 {
    const m = if (gt_opt) |gt|
        gt.m
    else if (t_opt) |t|
        t.toModelMatrix().m
    else
        return local_dir;
    const rx = m[0] * local_dir[0] + m[4] * local_dir[1] + m[8] * local_dir[2];
    const ry = m[1] * local_dir[0] + m[5] * local_dir[1] + m[9] * local_dir[2];
    const rz = m[2] * local_dir[0] + m[6] * local_dir[1] + m[10] * local_dir[2];
    const len = @sqrt(rx * rx + ry * ry + rz * rz);
    if (len < 1e-6) return local_dir;
    return .{ rx / len, ry / len, rz / len };
}

/// Resolves logical bridge texture IDs on a `StandardMaterial` copy to their
/// backend GPU texture handles via `bridge`, leaving `MaterialRegistry` untouched.
pub fn resolveMaterialTextures(mat: pbr.StandardMaterial, bridge: ?*const GltfRuntimeBridge) pbr.StandardMaterial {
    const b = bridge orelse return mat;
    var resolved = mat;
    if (resolved.base_color_tex != 0) {
        resolved.base_color_tex = b.getGpuTextureHandle(resolved.base_color_tex) orelse resolved.base_color_tex;
    }
    if (resolved.normal_tex != 0) {
        resolved.normal_tex = b.getGpuTextureHandle(resolved.normal_tex) orelse resolved.normal_tex;
    }
    if (resolved.metallic_roughness_tex != 0) {
        resolved.metallic_roughness_tex = b.getGpuTextureHandle(resolved.metallic_roughness_tex) orelse resolved.metallic_roughness_tex;
    }
    if (resolved.ao_tex != 0) {
        resolved.ao_tex = b.getGpuTextureHandle(resolved.ao_tex) orelse resolved.ao_tex;
    }
    if (resolved.emissive_tex != 0) {
        resolved.emissive_tex = b.getGpuTextureHandle(resolved.emissive_tex) orelse resolved.emissive_tex;
    }
    if (resolved.specular_tex != 0) {
        resolved.specular_tex = b.getGpuTextureHandle(resolved.specular_tex) orelse resolved.specular_tex;
    }
    if (resolved.specular_color_tex != 0) {
        resolved.specular_color_tex = b.getGpuTextureHandle(resolved.specular_color_tex) orelse resolved.specular_color_tex;
    }
    if (resolved.height_tex != 0) {
        resolved.height_tex = b.getGpuTextureHandle(resolved.height_tex) orelse resolved.height_tex;
    }
    if (resolved.transmission_tex != 0) {
        resolved.transmission_tex = b.getGpuTextureHandle(resolved.transmission_tex) orelse resolved.transmission_tex;
    }
    if (resolved.anisotropy_tex != 0) {
        resolved.anisotropy_tex = b.getGpuTextureHandle(resolved.anisotropy_tex) orelse resolved.anisotropy_tex;
    }
    return resolved;
}

fn resolveLightTexture(bridge: ?*const GltfRuntimeBridge, logical: u64) u64 {
    if (logical == 0) return 0;
    const b = bridge orelse return logical;
    return b.getGpuTextureHandle(logical) orelse logical;
}

fn extract3DSystem(ctx: *engine.SystemContext) !void {
    const svc = ctx.resources.get(Render3DService) orelse return;
    svc.active_cameras = 0;
    svc.lod_frame_index +%= 1;
    const prune_lod_history = svc.lod_frame_index % 120 == 0;

    const mat_reg_opt = ctx.resources.get(pbr.MaterialRegistry);
    if (svc.pending_asset_events.items.len > 0) {
        const asset_svc_opt = ctx.resources.get(assets.AssetService);
        if (asset_svc_opt) |asset_svc| {
            for (svc.pending_asset_events.items) |event| {
                if (std.mem.endsWith(u8, event.uri, ".wesl") or std.mem.endsWith(u8, event.uri, ".wgsl")) {
                    _ = svc.shader_reload_cache.processAssetEvent(asset_svc, event, svc.shader_validator, svc.shader_validator_context) catch {};
                }
            }
        }
        if (ctx.resources.get(GltfRuntimeBridge)) |mut_bridge| {
            if (asset_svc_opt) |asset_svc| {
                if (mat_reg_opt) |mat_reg| {
                    mut_bridge.processEvents(asset_svc, mat_reg, svc.pending_asset_events.items);
                }
            }
        }
        for (svc.pending_asset_events.items) |ev| {
            svc.allocator.free(ev.uri);
            if (ev.error_name) |err| svc.allocator.free(err);
        }
        svc.pending_asset_events.clearRetainingCapacity();
    }

    const published_updates = try svc.shader_reload_cache.drainPublishedUpdates(svc.allocator);
    defer shaders.freePublishedUpdates(svc.allocator, published_updates);
    for (published_updates) |upd| {
        const shader_id = svc.shader_uri_ids.get(upd.uri) orelse Render3DService.shaderIdFromUri(upd.uri);
        const rev_u32: u32 = @truncate(upd.revision);
        svc.pipeline_cache.invalidateShader(shader_id, rev_u32);
        if (mat_reg_opt) |mat_reg| {
            _ = try mat_reg.updateShaderSourcesById(shader_id, upd.source, rev_u32);
        }
    }

    const cam_svc = ctx.resources.get(camera.CameraService) orelse {
        if (prune_lod_history) try svc.pruneLodHistory();
        return;
    };
    const active = cam_svc.sortedActiveCameras();
    svc.active_cameras = active.len;
    if (active.len == 0) {
        if (prune_lod_history) try svc.pruneLodHistory();
        return;
    }

    const bridge: ?*const GltfRuntimeBridge = svc.gltf_bridge orelse ctx.resources.getConst(GltfRuntimeBridge);

    // Each primary-window camera gets an isolated PBR submission and later an isolated GPU history.
    for (active) |primary| {
        switch (primary.target) {
            .primary_window => {},
            else => continue,
        }
        if (primary.computed.viewport_size[0] <= 0 or primary.computed.viewport_size[1] <= 0) continue;
        svc.extracted_draws.clearRetainingCapacity();
        svc.shadow_casters.clearRetainingCapacity();
        svc.directional_lights.clearRetainingCapacity();
        svc.point_lights.clearRetainingCapacity();
        svc.spot_lights.clearRetainingCapacity();
        svc.extracted_decal = null;
        svc.rect_lights.clearRetainingCapacity();
        svc.reflection_probes.clearRetainingCapacity();
        svc.culled_count = 0;
        const vp = math3d.Mat4{ .m = primary.computed.clip_from_world };
        svc.view_proj = vp;
        const frustum = primary.computed.frustum;
        const camera_key: u64 = @bitCast(primary.entity);
        const cam_culling = try svc.camera_culling_pool.getOrCreate(camera_key);
        cam_culling.resetForFrame(svc.lod_frame_index, frustum.planes);
        const record_culling_plan = svc.culling_config.needsPlan();
        const cam_world_pos = [3]f32{
            primary.computed.world_from_view[12],
            primary.computed.world_from_view[13],
            primary.computed.world_from_view[14],
        };

        var mesh_q = try ctx.query(.{
            .read = .{MeshRef},
            .optional = .{ scene.incremental.PresentationTransform3D, scene.incremental.GlobalTransform3D, Transform3D, pbr.RenderLayers, MeshLod },
        });
        defer mesh_q.deinit();
        while (mesh_q.next()) |row| {
            const m = row.read(MeshRef);
            const layers: u32 = if (row.optional(pbr.RenderLayers)) |rl| rl.mask else pbr.DEFAULT_LAYER;
            const transform = RenderTransform.resolve(
                row.optional(scene.incremental.PresentationTransform3D),
                row.optional(scene.incremental.GlobalTransform3D),
                row.optional(Transform3D),
            ) orelse continue;
            const model = transform.model;
            const pos = transform.position;
            const max_scale = transform.max_scale;

            const has_skin = ctx.world.get(row.entity, scene.skin.JointMatrices) != null or
                ctx.world.get(row.entity, scene.skin.SkinBinding) != null;
            const morph_weights = findMorphWeights(ctx.world, row.entity);
            // Lower-detail meshes carry neither the skin nor the morph targets of the base mesh.
            const lod = if (has_skin or morph_weights != null) null else row.optional(MeshLod);
            var selected_lod: u8 = 0;
            if (lod) |lod_set| {
                const dx = pos[0] - primary.computed.world_from_view[12];
                const dy = pos[1] - primary.computed.world_from_view[13];
                const dz = pos[2] - primary.computed.world_from_view[14];
                const distance = @sqrt(dx * dx + dy * dy + dz * dz);
                const history_key = (@as(u128, primary.entity.toU64()) << 64) | @as(u128, row.entity.toU64());
                const previous = if (svc.lod_history.get(history_key)) |entry| entry.level else 0;
                // A non-finite transform or an invalid `MeshLod` must not fail the whole frame's extraction (and the
                // app's tick); such a mesh keeps its base level, as if it had no LOD set.
                selected_lod = lod_set.selectLevel(distance, previous) catch 0;
            }

            var logical_mesh_asset = m.mesh_asset;
            var mesh_available = true;
            while (true) {
                logical_mesh_asset = if (selected_lod == 0) m.mesh_asset else lod.?.levels[selected_lod - 1].mesh_asset;
                if (bridge) |b| {
                    if ((logical_mesh_asset & BRIDGE_ID_NAMESPACE_BIT) != 0 and b.gpu_hooks != null and b.getGpuMeshHandle(logical_mesh_asset) == null) {
                        if (selected_lod == 0) {
                            mesh_available = false;
                            break;
                        }
                        selected_lod -= 1;
                        continue;
                    }
                }
                break;
            }
            if (!mesh_available) continue;
            if (lod != null) {
                const history_key = (@as(u128, primary.entity.toU64()) << 64) | @as(u128, row.entity.toU64());
                try svc.putLodHistory(history_key, .{ .level = selected_lod, .last_seen_frame = svc.lod_frame_index });
            }
            const resolved_mesh_asset = if (bridge) |b| (b.getGpuMeshHandle(logical_mesh_asset) orelse logical_mesh_asset) else logical_mesh_asset;
            var bounds_radius = if (selected_lod == 0) m.bounds_radius else lod.?.levels[selected_lod - 1].bounds_radius;
            var bounds_offset = if (selected_lod == 0) m.bounds_offset else lod.?.levels[selected_lod - 1].bounds_offset;
            const has_bounds_override = selected_lod == 0 and m.bounds_override;
            if (!has_bounds_override and bridge != null) {
                if (bridge.?.getMeshBounds(logical_mesh_asset)) |live_bounds| {
                    if (selected_lod == 0 or bounds_radius <= 0) {
                        bounds_radius = live_bounds.radius;
                        bounds_offset = live_bounds.center;
                    }
                }
            }

            const resolved_material: ?pbr.StandardMaterial = if (mat_reg_opt) |mr|
                if (m.material_handle) |mh|
                    if (mr.*.getConst(mh)) |mat| resolveMaterialTextures(mat.*, bridge) else null
                else
                    null
            else
                null;

            const mat_type_id: u64 = if (mat_reg_opt) |mr|
                (if (m.material_handle) |mh| mr.*.getSlotTypeId(mh) else 0)
            else
                0;
            const custom_uniforms: ?[]const u8 = if (mat_reg_opt) |mr|
                (if (m.material_handle) |mh| mr.*.getSlotPackedUniforms(mh) else null)
            else
                null;
            const slot_desc_opt = if (mat_reg_opt) |mr|
                (if (m.material_handle) |mh| mr.*.getSlotDescriptor(mh) else null)
            else
                null;
            const custom_resources: []const materials.CustomResourceBinding = if (mat_reg_opt) |mr|
                (if (m.material_handle) |mh| mr.*.getSlotCustomResources(mh) else &.{})
            else
                &.{};
            const joint_matrices: ?[]const [16]f32 = if (ctx.world.get(row.entity, scene.skin.JointMatrices)) |jm|
                jm.matrices
            else if (ctx.world.get(row.entity, scene.skin.SkinBinding)) |sb|
                (if (ctx.world.get(sb.skeleton, scene.skin.JointMatrices)) |jm| jm.matrices else null)
            else
                null;
            const is_skinned = has_skin or joint_matrices != null;
            const sample_count = svc.sample_count;
            const vertex_layout_hash: u64 = if (m.vertex_layout_hash != 0)
                m.vertex_layout_hash
            else if (is_skinned)
                0x534B494E5F565458
            else
                0x5354445F56545831;

            const fwd_pass_opt: ?materials.ResolvedPassShaders = if (slot_desc_opt) |d| d.resolvePassShaders(.forward) else null;
            const prepass_opt: ?materials.ResolvedPassShaders = if (slot_desc_opt) |d| d.resolvePassShaders(.depth_prepass) else null;
            const shadow_pass_opt: ?materials.ResolvedPassShaders = if (slot_desc_opt) |d| d.resolvePassShaders(.shadow_pass) else null;

            // Full structural specialization key (shader IDs/revisions, entries, features, bindings, PipelineState, skinning, MSAA).
            const spec_key_hash: u64 = if (slot_desc_opt) |d| blk: {
                var key = materials.MaterialSpecializationKey.fromDescriptor(d, &.{}, vertex_layout_hash, sample_count);
                key.pass_kind = .forward;
                key.is_skinned = is_skinned;
                break :blk key.hash();
            } else 0;
            const shadow_spec_key_hash: u64 = if (slot_desc_opt) |d| blk: {
                const sp = shadow_pass_opt.?;
                var key = materials.MaterialSpecializationKey.fromDescriptor(d, &.{}, vertex_layout_hash, 1);
                key.vertex_shader_id = sp.vertex.id;
                key.vertex_revision = sp.vertex.revision;
                key.fragment_shader_id = sp.fragment.id;
                key.fragment_revision = sp.fragment.revision;
                key.pass_kind = .shadow_pass;
                key.is_skinned = is_skinned;
                break :blk key.hash();
            } else 0;
            const pipeline_state: materials.MaterialPipelineState = if (slot_desc_opt) |d| d.pipeline else .{};
            const bounds_expansion: f32 = pipeline_state.bounds_expansion;
            const custom_bindings: []const materials.BindingDesc = if (slot_desc_opt) |d| d.bindings else &.{};
            const custom_vs_wgsl: ?[]const u8 = if (fwd_pass_opt) |fp| fp.vs_wgsl else null;
            const custom_fs_wgsl: ?[]const u8 = if (fwd_pass_opt) |fp| fp.fs_wgsl else null;
            const vertex_entry: []const u8 = if (fwd_pass_opt) |fp| fp.vertex_entry else "main";
            const fragment_entry: []const u8 = if (fwd_pass_opt) |fp| fp.fragment_entry else "main";
            const custom_prepass_vs_wgsl: ?[]const u8 = if (prepass_opt) |pp_s| pp_s.vs_wgsl else null;
            const custom_prepass_fs_wgsl: ?[]const u8 = if (prepass_opt) |pp_s| pp_s.fs_wgsl else null;
            const prepass_vertex_entry: []const u8 = if (prepass_opt) |pp_s| pp_s.vertex_entry else "main";
            const prepass_fragment_entry: []const u8 = if (prepass_opt) |pp_s| pp_s.fragment_entry else "main";
            const custom_shadow_vs_wgsl: ?[]const u8 = if (shadow_pass_opt) |sp| sp.vs_wgsl else null;
            const custom_shadow_fs_wgsl: ?[]const u8 = if (shadow_pass_opt) |sp| sp.fs_wgsl else null;
            const shadow_vertex_entry: []const u8 = if (shadow_pass_opt) |sp| sp.vertex_entry else "main";
            const shadow_fragment_entry: []const u8 = if (shadow_pass_opt) |sp| sp.fragment_entry else "main";

            const alpha_mode: pbr.AlphaMode = if (resolved_material) |rm| rm.alpha_mode else .opaque_;
            const double_sided: bool = (if (resolved_material) |rm| rm.double_sided else false) or pipeline_state.cull == .none;
            // Morph weights are per-entity vertex deformation like a skin: such draws cannot share an indirect bin.
            const skinning_mode: culling_contracts.SkinningMode = if (has_skin or morph_weights != null) .skinned_static_bounds else .none;
            var world_center: [3]f32 = pos;
            var world_radius: f32 = 0.0;
            var has_valid_bounds = false;
            var in_camera_frustum = true;
            if (bounds_radius > 0.0) {
                if (joint_matrices) |jms| if (jms.len > 0) {
                    const skinned = skinnedLocalBounds(bounds_offset, bounds_radius, jms);
                    bounds_offset = skinned.center;
                    bounds_radius = skinned.radius;
                };
                world_radius = bounds_radius * max_scale + @max(bounds_expansion, 0.0);
                const ox = bounds_offset[0];
                const oy = bounds_offset[1];
                const oz = bounds_offset[2];
                world_center = [3]f32{
                    model.m[0] * ox + model.m[4] * oy + model.m[8] * oz + model.m[12],
                    model.m[1] * ox + model.m[5] * oy + model.m[9] * oz + model.m[13],
                    model.m[2] * ox + model.m[6] * oy + model.m[10] * oz + model.m[14],
                };
                has_valid_bounds = culling_contracts.isValidBound(world_center, world_radius);
                in_camera_frustum = frustum.containsSphere(world_center, world_radius);
            }

            if (record_culling_plan) {
                const is_custom_material = mat_type_id != 0 or spec_key_hash != 0 or
                    custom_vs_wgsl != null or custom_fs_wgsl != null or custom_uniforms != null;
                const stable_id = culling_contracts.StableDrawId{
                    .camera_key = camera_key,
                    .entity_key = @bitCast(row.entity),
                    .submesh_index = 0,
                };
                const batch_key = culling_contracts.BatchKey{
                    .mesh_asset = resolved_mesh_asset,
                    .material_handle_bits = if (m.material_handle) |mh| @bitCast(mh) else 0,
                    .material_id = m.material_id,
                    .material_type_id = mat_type_id,
                    .spec_key_hash = spec_key_hash,
                    .alpha_mode = alpha_mode,
                    .pipeline_state = pipeline_state,
                    .skinning_mode = skinning_mode,
                    .layers = layers,
                    .double_sided = double_sided,
                    .material_params_hash = culling_contracts.hashMaterialAndTint(resolved_material, m.color),
                };
                const cdx = pos[0] - cam_world_pos[0];
                const cdy = pos[1] - cam_world_pos[1];
                const cdz = pos[2] - cam_world_pos[2];
                const cam_dist_sq = cdx * cdx + cdy * cdy + cdz * cdz;
                const routing = culling_contracts.classifyDrawRouting(svc.culling_config, .{
                    .alpha_mode = alpha_mode,
                    .pipeline_state = pipeline_state,
                    .skinning_mode = skinning_mode,
                    .has_bounds = has_valid_bounds,
                    .is_custom_material = is_custom_material,
                });
                _ = try cam_culling.addCandidate(.{
                    .stable_id = stable_id,
                    .world_bound_center = world_center,
                    .world_bound_radius = if (has_valid_bounds) world_radius else 0.0,
                    .has_bounds = has_valid_bounds,
                    .batch_key = batch_key,
                    .routing = routing,
                    .camera_distance_sq = cam_dist_sq,
                    .layers = layers,
                    .alpha_mode = alpha_mode,
                    .casts_shadows = pipeline_state.casts_shadows,
                    .selected_lod = selected_lod,
                });
                if (pipeline_state.casts_shadows and !culling_contracts.isTransparentDraw(alpha_mode, pipeline_state)) {
                    try cam_culling.addShadowCaster(.{
                        .stable_id = stable_id,
                        .mesh_asset = resolved_mesh_asset,
                        .model_matrix = model,
                        .world_bound_center = world_center,
                        .world_bound_radius = if (has_valid_bounds) world_radius else 0.0,
                        .has_bounds = has_valid_bounds,
                        .material_handle = m.material_handle,
                        .material_type_id = mat_type_id,
                        .material_revision = @truncate(shadow_spec_key_hash),
                        .resolved_material = resolved_material,
                        .alpha_mode = alpha_mode,
                        .layers = layers,
                        .skinning_mode = skinning_mode,
                        .visible_to_main_camera = in_camera_frustum,
                    });
                }
            }

            if (bounds_radius > 0.0 and !in_camera_frustum) {
                svc.culled_count += 1;
                if (pipeline_state.casts_shadows) {
                    try svc.shadow_casters.append(svc.allocator, .{
                        .mesh_asset = resolved_mesh_asset,
                        .model_matrix = model,
                        .material_handle = m.material_handle,
                        .material_type_id = mat_type_id,
                        .material_revision = @truncate(shadow_spec_key_hash),
                        .spec_key_hash = shadow_spec_key_hash,
                        .pipeline_state = pipeline_state,
                        .bounds_expansion = bounds_expansion,
                        .custom_uniforms = custom_uniforms,
                        .custom_vs_wgsl = custom_vs_wgsl,
                        .custom_fs_wgsl = custom_fs_wgsl,
                        .custom_shadow_vs_wgsl = custom_shadow_vs_wgsl,
                        .custom_shadow_fs_wgsl = custom_shadow_fs_wgsl,
                        .shadow_vertex_entry = shadow_vertex_entry,
                        .shadow_fragment_entry = shadow_fragment_entry,
                        .custom_bindings = custom_bindings,
                        .custom_resources = custom_resources,
                        .is_skinned = is_skinned,
                        .sample_count = 1,
                        .vertex_layout_hash = vertex_layout_hash,
                        .resolved_material = resolved_material,
                        .layers = layers,
                        .joint_matrices = joint_matrices,
                        .morph_weights = morph_weights,
                    });
                }
                continue;
            }
            const mvp = math3d.Mat4.mul(vp, model);
            try svc.extracted_draws.append(svc.allocator, .{
                .entity = row.entity,
                .position = pos,
                .model_matrix = model,
                .mvp_matrix = mvp,
                .color = m.color,
                .mesh_asset = resolved_mesh_asset,
                .material_id = m.material_id,
                .material_handle = m.material_handle,
                .material_type_id = mat_type_id,
                .spec_key_hash = spec_key_hash,
                .pipeline_state = pipeline_state,
                .bounds_expansion = bounds_expansion,
                .custom_uniforms = custom_uniforms,
                .custom_vs_wgsl = custom_vs_wgsl,
                .custom_fs_wgsl = custom_fs_wgsl,
                .vertex_entry = vertex_entry,
                .fragment_entry = fragment_entry,
                .custom_prepass_vs_wgsl = custom_prepass_vs_wgsl,
                .custom_prepass_fs_wgsl = custom_prepass_fs_wgsl,
                .prepass_vertex_entry = prepass_vertex_entry,
                .prepass_fragment_entry = prepass_fragment_entry,
                .custom_shadow_vs_wgsl = custom_shadow_vs_wgsl,
                .custom_shadow_fs_wgsl = custom_shadow_fs_wgsl,
                .shadow_vertex_entry = shadow_vertex_entry,
                .shadow_fragment_entry = shadow_fragment_entry,
                .custom_bindings = custom_bindings,
                .custom_resources = custom_resources,
                .is_skinned = is_skinned,
                .sample_count = sample_count,
                .vertex_layout_hash = vertex_layout_hash,
                .resolved_material = resolved_material,
                .bounds_radius = bounds_radius,
                .layers = layers,
                .joint_matrices = joint_matrices,
                .morph_weights = morph_weights,
            });
        }
        if (record_culling_plan) {
            try cam_culling.buildPlan(svc.culling_config, svc.culling_capabilities);
            // Production recording still has no GPU visible set here, so the identifiable CPU fallback stays.
            _ = cam_culling.recordProductionVisibleSet(null);
        } else {
            cam_culling.culled_camera_count = svc.culled_count;
        }

        // Extract Directional, Point, and Spot lights.
        {
            var dl_q = try ctx.query(.{
                .read = .{pbr.DirectionalLight},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer dl_q.deinit();
            while (dl_q.next()) |row| {
                const dl = row.read(pbr.DirectionalLight);
                var cfg = dl.cascades;
                cfg.cascade_count = std.math.clamp(dl.cascade_count, 1, 4);
                const ldir = rotateDir(
                    dl.direction,
                    row.optional(scene.incremental.GlobalTransform3D),
                    row.optional(Transform3D),
                );
                try svc.directional_lights.append(svc.allocator, .{
                    .direction = ldir,
                    .color = dl.color,
                    .illuminance_lux = dl.illuminance_lux,
                    .shadows_enabled = dl.shadows_enabled,
                    .shadow_depth_bias = dl.shadow_depth_bias,
                    .shadow_normal_bias = dl.shadow_normal_bias,
                    .pcss_enabled = dl.pcss_enabled,
                    .pcss_light_size = dl.pcss_light_size,
                    .layers = dl.layers,
                    .cascade_count = cfg.cascade_count,
                    .cascade_bounds = pbr.calculateCascadeBounds(cfg),
                    .overlap_proportion = cfg.overlap_proportion,
                    .minimum_distance = cfg.minimum_distance,
                });
            }
        }
        {
            var pl_q = try ctx.query(.{
                .read = .{pbr.PointLight},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer pl_q.deinit();
            while (pl_q.next()) |row| {
                const pl = row.read(pbr.PointLight);
                const lpos: [3]f32 = if (row.optional(scene.incremental.GlobalTransform3D)) |gt|
                    .{ gt.m[12], gt.m[13], gt.m[14] }
                else if (row.optional(Transform3D)) |t|
                    t.position
                else
                    .{ 0, 0, 0 };
                try svc.point_lights.append(svc.allocator, .{
                    .position = lpos,
                    .color = pl.color,
                    .intensity_lumens = pl.intensity_lumens,
                    .range = pl.range,
                    .radius = pl.radius,
                    .layers = pl.layers,
                    .specular_scale = pl.specular_scale,
                    .light_texture = resolveLightTexture(bridge, pl.light_texture),
                    .shadows_enabled = pl.shadows_enabled,
                    .shadow_depth_bias = pl.shadow_depth_bias,
                });
            }
        }
        {
            var sl_q = try ctx.query(.{
                .read = .{pbr.SpotLight},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer sl_q.deinit();
            while (sl_q.next()) |row| {
                const sl = row.read(pbr.SpotLight);
                const lpos: [3]f32 = if (row.optional(scene.incremental.GlobalTransform3D)) |gt|
                    .{ gt.m[12], gt.m[13], gt.m[14] }
                else if (row.optional(Transform3D)) |t|
                    t.position
                else
                    .{ 0, 0, 0 };
                const ldir = rotateDir(
                    sl.direction,
                    row.optional(scene.incremental.GlobalTransform3D),
                    row.optional(Transform3D),
                );
                try svc.spot_lights.append(svc.allocator, .{
                    .position = lpos,
                    .direction = ldir,
                    .color = sl.color,
                    .intensity_lumens = sl.intensity_lumens,
                    .range = sl.range,
                    .inner_angle_rad = sl.inner_angle_rad,
                    .outer_angle_rad = sl.outer_angle_rad,
                    .radius = sl.radius,
                    .layers = sl.layers,
                    .shadows_enabled = sl.shadows_enabled,
                    .shadow_depth_bias = sl.shadow_depth_bias,
                    .light_texture = resolveLightTexture(bridge, sl.light_texture),
                });
            }
        }
        {
            var rl_q = try ctx.query(.{
                .read = .{pbr.RectLight},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer rl_q.deinit();
            while (rl_q.next()) |row| {
                const rl = row.read(pbr.RectLight);
                const mat: math3d.Mat4 = if (row.optional(scene.incremental.GlobalTransform3D)) |gt|
                    .{ .m = gt.m }
                else if (row.optional(Transform3D)) |t|
                    t.toModelMatrix()
                else
                    math3d.Mat4.identity();
                const r_v = math3d.Vec3.normalize(.{ .x = mat.m[0], .y = mat.m[1], .z = mat.m[2] });
                const u_v = math3d.Vec3.normalize(.{ .x = mat.m[4], .y = mat.m[5], .z = mat.m[6] });
                const f_v = math3d.Vec3.normalize(.{ .x = -mat.m[8], .y = -mat.m[9], .z = -mat.m[10] });
                try svc.rect_lights.append(svc.allocator, .{
                    .position = .{ mat.m[12], mat.m[13], mat.m[14] },
                    .direction = .{ f_v.x, f_v.y, f_v.z },
                    .right = .{ r_v.x, r_v.y, r_v.z },
                    .up = .{ u_v.x, u_v.y, u_v.z },
                    .color = rl.color,
                    .intensity_lumens = rl.intensity_lumens,
                    .half_extents = .{ rl.width * 0.5, rl.height * 0.5 },
                    .range = rl.range,
                    .two_sided = rl.two_sided,
                    .layers = rl.layers,
                    .light_texture = resolveLightTexture(bridge, rl.light_texture),
                });
            }
        }
        {
            var decal_q = try ctx.query(.{
                .read = .{pbr.Decal},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer decal_q.deinit();
            if (decal_q.next()) |row| {
                const decal = row.read(pbr.Decal);
                const center: [3]f32 = if (row.optional(scene.incremental.GlobalTransform3D)) |gt|
                    .{ gt.m[12], gt.m[13], gt.m[14] }
                else if (row.optional(Transform3D)) |t|
                    t.position
                else
                    decal.center;
                svc.extracted_decal = .{
                    .center = center,
                    .half_extents = decal.half_extents,
                    .color = decal.color,
                    .texture = resolveLightTexture(bridge, decal.texture),
                    .layers = decal.layers,
                };
            }
        }
        {
            var rp_q = try ctx.query(.{
                .read = .{pbr.ReflectionProbe},
                .optional = .{ scene.incremental.GlobalTransform3D, Transform3D },
            });
            defer rp_q.deinit();
            while (rp_q.next()) |row| {
                const rp = row.read(pbr.ReflectionProbe);
                const ppos: [3]f32 = if (row.optional(scene.incremental.GlobalTransform3D)) |gt|
                    .{ gt.m[12], gt.m[13], gt.m[14] }
                else if (row.optional(Transform3D)) |t|
                    t.position
                else
                    .{ 0, 0, 0 };
                try svc.reflection_probes.append(svc.allocator, .{
                    .position = ppos,
                    .half_extents = rp.half_extents,
                    .blend_distance = rp.blend_distance,
                    .intensity = rp.intensity,
                    .box_projection = rp.box_projection,
                    .sky_tint = rp.sky_tint,
                    .ground_tint = rp.ground_tint,
                    .diffuse_scale = rp.diffuse_scale,
                    .environment_texture = rp.environment_texture,
                    .environment_mips = rp.environment_mips,
                });
            }
        }

        const pp = ctx.world.getConst(primary.entity, pbr.PostProcessSettings);
        const cam_pose = ctx.world.getConst(primary.entity, camera.CameraPose);
        const vw = primary.computed.view_from_world;
        const cam_fwd = math3d.Vec3.normalize(.{ .x = -vw[2], .y = -vw[6], .z = -vw[10] });
        svc.pbr_frame = .{
            .camera_key = @bitCast(primary.entity),
            .viewport_origin = .{ @intFromFloat(primary.computed.viewport_pos[0]), @intFromFloat(primary.computed.viewport_pos[1]) },
            .viewport_size = .{ @intFromFloat(primary.computed.viewport_size[0]), @intFromFloat(primary.computed.viewport_size[1]) },
            .sample_count = svc.sample_count,
            .dynamic_gi = if (ctx.resources.getConst(pbr.DynamicGiGrid)) |grid| grid.* else .{},
            .gpu_gi = if (ctx.resources.getConst(pbr.GpuGiInput)) |input| input.* else .{},
            .camera_position = if (cam_pose) |cp| cp.position else .{ 0, 0, 0 },
            .camera_forward = .{ cam_fwd.x, cam_fwd.y, cam_fwd.z },
            .view_matrix = vw,
            .view_proj = vp.m,
            .proj_matrix = primary.computed.clip_from_view,
            .ambient = if (ctx.resources.getConst(pbr.AmbientLight)) |a| a.* else .{},
            .sky = if (ctx.resources.getConst(pbr.SkyEnvironment)) |s| s.* else .{},
            .fog = if (ctx.resources.getConst(pbr.FogSettings)) |f| f.* else .{},
            .post_process = if (pp) |p| p.* else .{},
            .directional_lights = svc.directional_lights.items,
            .point_lights = svc.point_lights.items,
            .spot_lights = svc.spot_lights.items,
            .rect_lights = svc.rect_lights.items,
            .decal = svc.extracted_decal,
            .reflection_probes = svc.reflection_probes.items,
            .compute_dispatches = svc.compute_dispatches.items,
            .dt = ctx.dt,
        };

        if (svc.pbr_backend) |be| {
            if (be.noteCullingDiagnostics) |note| {
                const mode: u8 = @intFromEnum(cam_culling.effective_execution_mode);
                const reason: u8 = @intFromEnum(cam_culling.effective_fallback_reason);
                note(be.ctx, mode, reason);
            }
            const mat_reg = ctx.resources.getConst(pbr.MaterialRegistry);
            try be.beginPbrFrame(be.ctx, &svc.pbr_frame);
            if (be.dispatchCompute) |dc| {
                for (svc.compute_dispatches.items) |desc| {
                    try dc(be.ctx, desc);
                }
            }
            for (svc.extracted_draws.items) |draw| {
                const mat: pbr.StandardMaterial = draw.resolved_material orelse if (draw.material_handle) |mh|
                    if (mat_reg) |reg| (reg.getConst(mh) orelse &pbr.StandardMaterial{}).* else .{}
                else
                    .{};
                if (be.setDrawLayers) |set_layers| set_layers(be.ctx, draw.layers);
                if (draw.joint_matrices) |jm| {
                    if (be.setJointMatrices) |set_joints| set_joints(be.ctx, jm);
                }
                if (draw.morph_weights) |*mw| {
                    if (be.setMorphWeights) |set_morph| set_morph(be.ctx, mw.slice());
                }
                if (be.setCustomMaterial) |set_custom| {
                    set_custom(be.ctx, draw.material_handle, draw.material_type_id, draw.spec_key_hash, draw.pipeline_state, draw.custom_uniforms, draw.custom_vs_wgsl, draw.custom_fs_wgsl);
                    if (be.setCustomShaderEntries) |set_entries| set_entries(be.ctx, draw.vertex_entry, draw.fragment_entry);
                }
                if (be.setCustomPassShaders) |set_pass| {
                    set_pass(be.ctx, .depth_prepass, draw.prepass_vertex_entry, draw.prepass_fragment_entry, draw.custom_prepass_vs_wgsl, draw.custom_prepass_fs_wgsl);
                    if (draw.custom_shadow_vs_wgsl != null or draw.custom_shadow_fs_wgsl != null) {
                        set_pass(be.ctx, .shadow_pass, draw.shadow_vertex_entry, draw.shadow_fragment_entry, draw.custom_shadow_vs_wgsl, draw.custom_shadow_fs_wgsl);
                    }
                }
                if (be.setCustomBindings) |set_bindings| {
                    set_bindings(be.ctx, draw.custom_bindings, draw.custom_resources);
                }
                try be.submitLitMesh(be.ctx, @bitCast(draw.entity), draw.mesh_asset, draw.model_matrix.m, draw.mvp_matrix.m, mat, draw.color);
            }
            if (be.submitShadowCaster) |submit_sc| {
                for (svc.shadow_casters.items) |sc| {
                    if (be.setDrawLayers) |set_layers| set_layers(be.ctx, sc.layers);
                    if (sc.joint_matrices) |jm| {
                        if (be.setJointMatrices) |set_joints| set_joints(be.ctx, jm);
                    }
                    if (sc.morph_weights) |*mw| {
                        if (be.setMorphWeights) |set_morph| set_morph(be.ctx, mw.slice());
                    }
                    if (be.setCustomMaterial) |set_custom| {
                        set_custom(be.ctx, sc.material_handle, sc.material_type_id, sc.spec_key_hash, sc.pipeline_state, sc.custom_uniforms, sc.custom_vs_wgsl, sc.custom_fs_wgsl);
                        if (be.setCustomShaderEntries) |set_entries| set_entries(be.ctx, sc.shadow_vertex_entry, sc.shadow_fragment_entry);
                    }
                    if (be.setCustomPassShaders) |set_pass| {
                        set_pass(be.ctx, .shadow_pass, sc.shadow_vertex_entry, sc.shadow_fragment_entry, sc.custom_shadow_vs_wgsl, sc.custom_shadow_fs_wgsl);
                    }
                    if (be.setCustomBindings) |set_bindings| {
                        set_bindings(be.ctx, sc.custom_bindings, sc.custom_resources);
                    }
                    try submit_sc(be.ctx, sc.mesh_asset, sc.model_matrix.m);
                }
            }
            try be.endPbrFrame(be.ctx);
        }
    }

    svc.clearComputeDispatches();
    if (prune_lod_history) try svc.pruneLodHistory();
}

/// Morph weights driving `entity`: its own `animation.MorphWeights`, else those of its `MorphWeightsBinding`
/// source, else those of its `SkinBinding` skeleton. Empty weight sets count as none.
fn findMorphWeights(world: *engine.World, entity: engine.EntityHandle) ?animation.MorphWeights {
    const own = world.getConst(entity, animation.MorphWeights) orelse
        (if (world.getConst(entity, MorphWeightsBinding)) |b| world.getConst(b.source, animation.MorphWeights) else null) orelse
        (if (world.getConst(entity, scene.skin.SkinBinding)) |sb| world.getConst(sb.skeleton, animation.MorphWeights) else null) orelse
        return null;
    if (own.count == 0) return null;
    return own.*;
}

fn buildModule(raw_app: *anyopaque) !void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    const owns_render_service = !app.resources.contains(Render3DService);
    const owns_material_registry = !app.resources.contains(pbr.MaterialRegistry);
    const owns_gltf_bridge = !app.resources.contains(GltfRuntimeBridge);
    const owns_ambient_light = !app.resources.contains(pbr.AmbientLight);
    const owns_sky_environment = !app.resources.contains(pbr.SkyEnvironment);
    const owns_fog_settings = !app.resources.contains(pbr.FogSettings);
    var module_state_transferred = false;
    errdefer if (!module_state_transferred) {
        if (owns_fog_settings) _ = app.resources.remove(pbr.FogSettings);
        if (owns_sky_environment) _ = app.resources.remove(pbr.SkyEnvironment);
        if (owns_ambient_light) _ = app.resources.remove(pbr.AmbientLight);
        if (owns_gltf_bridge) _ = app.resources.remove(GltfRuntimeBridge);
        if (owns_material_registry) _ = app.resources.remove(pbr.MaterialRegistry);
        if (owns_render_service) _ = app.resources.remove(Render3DService);
    };

    if (owns_render_service) {
        var service = try Render3DService.init(app.allocator);
        var transferred = false;
        errdefer if (!transferred) service.deinit();
        try app.resources.insert(Render3DService, service);
        transferred = true;
    }
    const svc = app.resources.get(Render3DService).?;
    if (svc.asset_event_sub_id == null) {
        svc.asset_event_sub_id = try app.events.subscribe(MODULE_OWNER_ID, "assets.event", Render3DService.onAssetEvent, svc);
    }

    if (owns_material_registry) {
        var mat_reg = try pbr.MaterialRegistry.init(app.allocator);
        var transferred = false;
        errdefer if (!transferred) mat_reg.deinit();
        try app.resources.insert(pbr.MaterialRegistry, mat_reg);
        transferred = true;
    }
    if (owns_gltf_bridge) {
        var bridge = GltfRuntimeBridge.init(app.allocator);
        var transferred = false;
        errdefer if (!transferred) bridge.deinit();
        try app.resources.insert(GltfRuntimeBridge, bridge);
        transferred = true;
    }
    if (app.resources.get(GltfRuntimeBridge)) |bridge| {
        if (svc.gltf_bridge == null) svc.setGltfBridge(bridge);
    }
    if (!app.resources.contains(pbr.AmbientLight)) {
        try app.resources.insert(pbr.AmbientLight, .{});
    }
    if (!app.resources.contains(pbr.SkyEnvironment)) {
        try app.resources.insert(pbr.SkyEnvironment, .{});
    }
    if (!app.resources.contains(pbr.FogSettings)) {
        try app.resources.insert(pbr.FogSettings, .{});
    }

    try app.resources.insert(ModuleOwnership, .{
        .owns_render_service = owns_render_service,
        .owns_material_registry = owns_material_registry,
        .owns_gltf_bridge = owns_gltf_bridge,
        .owns_ambient_light = owns_ambient_light,
        .owns_sky_environment = owns_sky_environment,
        .owns_fog_settings = owns_fog_settings,
    });
    module_state_transferred = true;

    _ = try app.registerComponent(Transform3D);
    _ = try app.registerComponent(MeshRef);
    _ = try app.registerComponent(MeshLod);
    _ = try app.registerComponent(MorphWeightsBinding);
    _ = try app.registerComponent(pbr.DirectionalLight);
    _ = try app.registerComponent(pbr.PointLight);
    _ = try app.registerComponent(pbr.SpotLight);
    _ = try app.registerComponent(pbr.PostProcessSettings);
    try app.addSystem(.{
        .name = "render3d.extract",
        .stage = .render_extract,
        .run = extract3DSystem,
    });

    if (app.resources.get(assets.AssetService)) |asset_svc| {
        try gltf_asset_loader.registerGltfLoaders(asset_svc, MODULE_OWNER_ID);
        try shaders.ShaderAssetLoader.register(asset_svc, MODULE_OWNER_ID);
    }

    try app.services.register(.{
        .capability = "engine.render.3d",
        .major_version = 1,
        .provider_id = "official.render.3d",
        .owner_id = MODULE_OWNER_ID,
        .exclusive = true,
        .api_ptr = svc,
        .api_size = @sizeOf(Render3DService),
    });
}

fn decomposeMatrixToTrs(m: [16]f32) scene.incremental.LocalTransform3D {
    const t = [3]f32{ m[12], m[13], m[14] };
    // Basis columns of the upper 3x3; their lengths are the scale factors.
    var cols = [3][3]f32{ .{ m[0], m[1], m[2] }, .{ m[4], m[5], m[6] }, .{ m[8], m[9], m[10] } };
    var scale: [3]f32 = undefined;
    var valid: [3]bool = undefined;
    var valid_count: usize = 0;
    for (0..3) |k| {
        scale[k] = vec3Len(cols[k]);
        valid[k] = scale[k] >= 1e-6 and std.math.isFinite(scale[k]);
        if (valid[k]) {
            // Divide (rather than multiply by the reciprocal) to keep results bit-identical to earlier releases.
            cols[k] = .{ cols[k][0] / scale[k], cols[k][1] / scale[k], cols[k][2] / scale[k] };
            valid_count += 1;
        } else {
            // A collapsed axis keeps its zero scale (exporters hide nodes this way); only its rotation column is rebuilt.
            scale[k] = 0.0;
        }
    }
    switch (valid_count) {
        3 => {
            // A mirroring matrix has a negative determinant: carry the reflection in the X scale.
            if (vec3Dot(cols[0], vec3Cross(cols[1], cols[2])) < 0.0) {
                scale[0] = -scale[0];
                cols[0] = vec3Scale(cols[0], -1.0);
            }
        },
        2 => {
            const k: usize = if (!valid[0]) 0 else if (!valid[1]) 1 else 2;
            const c = vec3Cross(cols[(k + 1) % 3], cols[(k + 2) % 3]);
            const len = vec3Len(c);
            cols[k] = if (len > 1e-6) vec3Scale(c, 1.0 / len) else anyPerpendicular(cols[(k + 1) % 3]);
        },
        1 => {
            const k: usize = if (valid[0]) 0 else if (valid[1]) 1 else 2;
            const b = anyPerpendicular(cols[k]);
            cols[(k + 1) % 3] = b;
            cols[(k + 2) % 3] = vec3Cross(cols[k], b);
        },
        else => cols = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    }

    const r00 = cols[0][0];
    const r10 = cols[0][1];
    const r20 = cols[0][2];
    const r01 = cols[1][0];
    const r11 = cols[1][1];
    const r21 = cols[1][2];
    const r02 = cols[2][0];
    const r12 = cols[2][1];
    const r22 = cols[2][2];

    const trace = r00 + r11 + r22;
    var q: [4]f32 = undefined;
    if (trace > 0.0) {
        const s = @sqrt(trace + 1.0) * 2.0;
        q = .{ (r21 - r12) / s, (r02 - r20) / s, (r10 - r01) / s, 0.25 * s };
    } else if (r00 > r11 and r00 > r22) {
        const s = @sqrt(1.0 + r00 - r11 - r22) * 2.0;
        q = .{ 0.25 * s, (r01 + r10) / s, (r02 + r20) / s, (r21 - r12) / s };
    } else if (r11 > r22) {
        const s = @sqrt(1.0 + r11 - r00 - r22) * 2.0;
        q = .{ (r01 + r10) / s, 0.25 * s, (r12 + r21) / s, (r02 - r20) / s };
    } else {
        const s = @sqrt(1.0 + r22 - r00 - r11) * 2.0;
        q = .{ (r02 + r20) / s, (r12 + r21) / s, 0.25 * s, (r10 - r01) / s };
    }
    return .{ .translation = t, .rotation = q, .scale = scale };
}

fn vec3Len(v: [3]f32) f32 {
    return @sqrt(v[0] * v[0] + v[1] * v[1] + v[2] * v[2]);
}

fn vec3Scale(v: [3]f32, k: f32) [3]f32 {
    return .{ v[0] * k, v[1] * k, v[2] * k };
}

fn vec3Dot(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn vec3Cross(a: [3]f32, b: [3]f32) [3]f32 {
    return .{ a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0] };
}

/// Unit vector perpendicular to the unit vector `v`.
fn anyPerpendicular(v: [3]f32) [3]f32 {
    const helper: [3]f32 = if (@abs(v[0]) < 0.9) .{ 1, 0, 0 } else .{ 0, 1, 0 };
    const c = vec3Cross(v, helper);
    return vec3Scale(c, 1.0 / vec3Len(c));
}

/// One glTF node passed to an application metadata importer.
pub const NodeMetadataImport = struct {
    /// Zero-based glTF node index. This is diagnostic only and must not be persisted as identity.
    node_index: usize,
    /// Scene asset URI provided by the caller, if known.
    asset_uri: ?[]const u8,
    /// Explicit stable ID from `extras.zengy.stable_id`, if present.
    stable_id: ?[]const u8,
    /// Parsed engine metadata. Its strings are valid until `spawnGltfScene` returns.
    metadata: *const scene.authoring.NodeMetadata,
    /// Source node including its complete preserved application-defined extras JSON.
    node: *const gltf.GltfNode,
};

/// Application hook for mapping glTF node metadata to game-defined components.
pub const NodeMetadataImporter = struct {
    context: ?*anyopaque = null,
    import_node: *const fn (
        context: ?*anyopaque,
        world: *engine.World,
        entity: engine.EntityHandle,
        import: NodeMetadataImport,
    ) anyerror!void,
};

/// Options controlling which glTF scene root is instantiated by `spawnGltfScene`.
pub const SpawnSceneOptions = struct {
    scene_index: ?u32 = null,
    animations: bool = true,
    animation_service: ?*animation.AnimationService = null,
    /// Optional source URI surfaced to the metadata import hook.
    asset_uri: ?[]const u8 = null,
    /// Maps source extras to application-owned component data during scene instantiation.
    node_importer: ?NodeMetadataImporter = null,
};

/// Live ECS instance of a spawned glTF scene, retaining `scene_handle` and tracking
/// all spawned entities and named nodes for lookup and deterministic cleanup.
pub const SceneInstance = struct {
    allocator: std.mem.Allocator,
    scene_handle: assets.AssetHandle,
    entities: []engine.EntityHandle = &.{},
    node_entities: []?engine.EntityHandle = &.{},
    root_entity: ?engine.EntityHandle = null,
    player_entity: ?engine.EntityHandle = null,
    clips: []u64 = &.{},
    animation_service: ?*animation.AnimationService = null,
    named_nodes: std.StringHashMapUnmanaged(engine.EntityHandle) = .empty,
    stable_nodes: std.StringHashMapUnmanaged(engine.EntityHandle) = .empty,

    /// Returns the first root node entity of the spawned scene, if any.
    pub fn root(self: *const SceneInstance) ?engine.EntityHandle {
        return self.root_entity;
    }

    /// Looks up a spawned node entity by its glTF node index.
    pub fn getNodeEntity(self: *const SceneInstance, node_index: usize) ?engine.EntityHandle {
        if (node_index >= self.node_entities.len) return null;
        return self.node_entities[node_index];
    }

    /// Looks up a spawned node entity by its glTF node name.
    pub fn findNode(self: *const SceneInstance, name: []const u8) ?engine.EntityHandle {
        return self.named_nodes.get(name);
    }

    /// Reports each entity of the scene as ready, children before parents, so an observer of `scene.ready.EntityReady`
    /// finds a node with its meshes and descendants in place. See `scene.ready.announce` for the errors.
    pub fn announceReady(self: *const SceneInstance, world: *engine.World, observers: ?*engine.observers.ObserverRegistry, runtime: engine.observers.ObserverRuntimeContext) !usize {
        return scene.ready.announce(self.allocator, world, self.entities, observers, runtime);
    }

    /// Looks up a spawned node by its explicit `extras.zengy.stable_id`.
    pub fn findNodeByStableId(self: *const SceneInstance, stable_id: []const u8) ?engine.EntityHandle {
        return self.stable_nodes.get(stable_id);
    }

    /// Destroys all spawned entities in `world`, frees instance metadata, and releases `scene_handle`.
    pub fn deinit(self: *SceneInstance, world: *engine.World, svc: ?*assets.AssetService) void {
        for (self.entities) |ent| {
            _ = world.despawn(ent) catch {};
        }
        if (self.entities.len > 0) self.allocator.free(self.entities);
        if (self.node_entities.len > 0) self.allocator.free(self.node_entities);
        if (self.clips.len > 0) {
            if (self.animation_service) |asvc| {
                for (self.clips) |cid| _ = asvc.releaseClip(cid);
            }
            self.allocator.free(self.clips);
        }
        var it = self.named_nodes.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.named_nodes.deinit(self.allocator);
        var stable_it = self.stable_nodes.keyIterator();
        while (stable_it.next()) |k| self.allocator.free(k.*);
        self.stable_nodes.deinit(self.allocator);
        if (svc) |s| s.release(self.scene_handle);
        self.* = undefined;
    }
};

const SkinnedLocalBounds = struct { center: [3]f32, radius: f32 };

/// Conservative mesh-space sphere enclosing the bind-pose sphere moved by every joint matrix (and by identity,
/// which the skinning shaders use for vertices without usable weights). A linearly blended vertex lies in the
/// convex hull of its per-joint images, so it stays inside the union of the per-joint spheres.
fn skinnedLocalBounds(center: [3]f32, radius: f32, joint_matrices: []const [16]f32) SkinnedLocalBounds {
    var lo = [3]f32{ center[0] - radius, center[1] - radius, center[2] - radius };
    var hi = [3]f32{ center[0] + radius, center[1] + radius, center[2] + radius };
    for (joint_matrices) |m| {
        const c = [3]f32{
            m[0] * center[0] + m[4] * center[1] + m[8] * center[2] + m[12],
            m[1] * center[0] + m[5] * center[1] + m[9] * center[2] + m[13],
            m[2] * center[0] + m[6] * center[1] + m[10] * center[2] + m[14],
        };
        const r = radius * jointMaxScale(m);
        for (0..3) |k| {
            lo[k] = @min(lo[k], c[k] - r);
            hi[k] = @max(hi[k], c[k] + r);
        }
    }
    const out_c = [3]f32{ (lo[0] + hi[0]) * 0.5, (lo[1] + hi[1]) * 0.5, (lo[2] + hi[2]) * 0.5 };
    var out_r: f32 = radius + vecDist(out_c, center);
    for (joint_matrices) |m| {
        const c = [3]f32{
            m[0] * center[0] + m[4] * center[1] + m[8] * center[2] + m[12],
            m[1] * center[0] + m[5] * center[1] + m[9] * center[2] + m[13],
            m[2] * center[0] + m[6] * center[1] + m[10] * center[2] + m[14],
        };
        out_r = @max(out_r, radius * jointMaxScale(m) + vecDist(out_c, c));
    }
    if (!std.math.isFinite(out_r) or !std.math.isFinite(out_c[0]) or !std.math.isFinite(out_c[1]) or !std.math.isFinite(out_c[2])) {
        return .{ .center = center, .radius = 0.0 };
    }
    return .{ .center = out_c, .radius = out_r };
}

fn jointMaxScale(m: [16]f32) f32 {
    const sx = @sqrt(m[0] * m[0] + m[1] * m[1] + m[2] * m[2]);
    const sy = @sqrt(m[4] * m[4] + m[5] * m[5] + m[6] * m[6]);
    const sz = @sqrt(m[8] * m[8] + m[9] * m[9] + m[10] * m[10]);
    return @max(sx, @max(sy, sz));
}

fn vecDist(a: [3]f32, b: [3]f32) f32 {
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    const dz = a[2] - b[2];
    return @sqrt(dx * dx + dy * dy + dz * dz);
}

/// Transactionally instantiates the selected glTF scene (defaulting to `gltf_scene.default_scene`)
/// into `world`, spawning only nodes reachable from that scene's roots and retaining `scene_handle`.
/// Rolls back all spawned entities and releases `scene_handle` if any allocation or ECS step fails.
/// With animations, every node that gets an `animation.AnimationTarget` also gets an
/// `animation.AnimationRestPose` copied from its initial `LocalTransform3D`.
/// A node whose mesh has morph targets (or default mesh `weights`) gets an `animation.MorphWeights`
/// whose current and rest weights are initialized from the mesh `weights` (unanimated meshes keep these
/// defaults), and glTF `weights` animation channels become clip weights tracks that the `AnimationPlayer`
/// writes into it. Primitive entities of multi-primitive meshes get a `MorphWeightsBinding` to that node.
/// Extraction forwards the weights to the PBR backend (`PbrBackendVTable.setMorphWeights`), which deforms
/// the mesh in its vertex shaders when the mesh was uploaded with its morph targets.
pub fn spawnGltfScene(
    allocator: std.mem.Allocator,
    world: *engine.World,
    svc: *assets.AssetService,
    bridge: *GltfRuntimeBridge,
    scene_handle: assets.AssetHandle,
    opts: SpawnSceneOptions,
) !SceneInstance {
    const gscene = svc.getTyped(gltf.GltfScene, scene_handle) orelse return error.InvalidAssetHandle;
    const target_scene_idx: ?usize = if (opts.scene_index) |idx| idx else gscene.default_scene;
    if (target_scene_idx) |si| {
        if (si >= gscene.scenes.len) return error.InvalidSceneIndex;
    }

    try svc.retain(scene_handle);
    errdefer svc.release(scene_handle);

    if (target_scene_idx == null or gscene.nodes.len == 0) {
        return .{
            .allocator = allocator,
            .scene_handle = scene_handle,
        };
    }

    const scene_root = gscene.scenes[target_scene_idx.?];
    if (scene_root.nodes.len == 0) {
        return .{
            .allocator = allocator,
            .scene_handle = scene_handle,
        };
    }

    const reachable = try allocator.alloc(bool, gscene.nodes.len);
    defer allocator.free(reachable);
    @memset(reachable, false);

    var dfs_stack: std.ArrayList(usize) = .empty;
    defer dfs_stack.deinit(allocator);

    for (scene_root.nodes) |root_idx| {
        if (root_idx < gscene.nodes.len and !reachable[root_idx]) {
            reachable[root_idx] = true;
            try dfs_stack.append(allocator, root_idx);
        }
    }
    while (dfs_stack.pop()) |ni| {
        for (gscene.nodes[ni].children) |child_idx| {
            if (child_idx < gscene.nodes.len and !reachable[child_idx]) {
                reachable[child_idx] = true;
                try dfs_stack.append(allocator, child_idx);
            }
        }
    }

    // Parse metadata before exposing any entity to the application callback. Stable IDs are copied
    // into the returned SceneInstance map; game-owned extras remain raw JSON on the source node.
    const node_metadata = try allocator.alloc(?scene.authoring.NodeMetadata, gscene.nodes.len);
    @memset(node_metadata, null);
    defer {
        for (node_metadata) |*entry| if (entry.*) |*metadata| metadata.deinit();
        allocator.free(node_metadata);
    }
    for (gscene.nodes, 0..) |node, ni| {
        if (!reachable[ni] or node.extras_json == null) continue;
        node_metadata[ni] = try scene.authoring.parseNodeMetadata(allocator, node.extras_json);
    }

    const node_entities = try allocator.alloc(?engine.EntityHandle, gscene.nodes.len);
    errdefer allocator.free(node_entities);
    @memset(node_entities, null);

    var spawned_entities: std.ArrayList(engine.EntityHandle) = .empty;
    errdefer {
        for (spawned_entities.items) |ent| {
            _ = world.despawn(ent) catch {};
        }
        spawned_entities.deinit(allocator);
    }

    var named_nodes: std.StringHashMapUnmanaged(engine.EntityHandle) = .empty;
    errdefer {
        var it = named_nodes.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        named_nodes.deinit(allocator);
    }

    var stable_nodes: std.StringHashMapUnmanaged(engine.EntityHandle) = .empty;
    errdefer {
        var it = stable_nodes.keyIterator();
        while (it.next()) |k| allocator.free(k.*);
        stable_nodes.deinit(allocator);
    }

    for (gscene.nodes, 0..) |node, ni| {
        if (!reachable[ni]) continue;

        try spawned_entities.ensureUnusedCapacity(allocator, 1);
        const ent = try world.spawn();
        spawned_entities.appendAssumeCapacity(ent);
        node_entities[ni] = ent;

        const lxf: scene.incremental.LocalTransform3D = if (node.matrix) |m|
            decomposeMatrixToTrs(m)
        else
            .{ .translation = node.translation, .rotation = node.rotation, .scale = node.scale };
        try world.set(ent, scene.incremental.LocalTransform3D, lxf);
        try world.set(ent, scene.incremental.GlobalTransform3D, .{});

        if (node_metadata[ni]) |*metadata| if (metadata.stable_id) |stable_id| {
            if (stable_nodes.contains(stable_id)) return error.DuplicateStableNodeId;
            const stable_id_copy = try allocator.dupe(u8, stable_id);
            var id_owned = true;
            errdefer if (id_owned) allocator.free(stable_id_copy);
            try stable_nodes.put(allocator, stable_id_copy, ent);
            id_owned = false;
        };

        if (node.name) |n| {
            if (!named_nodes.contains(n)) {
                const name_copy = try allocator.dupe(u8, n);
                var name_owned = true;
                errdefer if (name_owned) allocator.free(name_copy);
                try named_nodes.put(allocator, name_copy, ent);
                name_owned = false;
                try world.set(ent, scene.Name, .{ .value = name_copy });
            } else {
                try world.set(ent, scene.Name, .{ .value = named_nodes.getKey(n).? });
            }
        }

        if (opts.node_importer) |importer| if (node.extras_json != null) {
            const metadata = if (node_metadata[ni]) |*value| value else return error.InvalidSceneMetadata;
            try importer.import_node(importer.context, world, ent, .{
                .node_index = ni,
                .asset_uri = opts.asset_uri,
                .stable_id = metadata.stable_id,
                .metadata = metadata,
                .node = &node,
            });
        };
    }

    var label_buf: [64]u8 = undefined;
    for (gscene.nodes, 0..) |node, ni| {
        const parent_ent = node_entities[ni] orelse continue;
        for (node.children) |child_idx| {
            if (child_idx < node_entities.len) {
                if (node_entities[child_idx]) |child_ent| {
                    try scene.graph.reparent(world, child_ent, parent_ent, .{});
                }
            }
        }

        if (node.skin) |sk_idx| {
            if (sk_idx < gscene.skins.len) {
                const gskin = gscene.skins[sk_idx];
                const joint_ents = try allocator.alloc(engine.EntityHandle, gskin.joints.len);
                defer allocator.free(joint_ents);
                for (gskin.joints, 0..) |j_node_idx, ji| {
                    joint_ents[ji] = if (j_node_idx < node_entities.len and node_entities[j_node_idx] != null)
                        node_entities[j_node_idx].?
                    else
                        parent_ent;
                }
                const ibms = try allocator.alloc([16]f32, gskin.joints.len);
                defer allocator.free(ibms);
                for (0..gskin.joints.len) |ji| {
                    ibms[ji] = if (ji < gskin.inverse_bind_matrices.len)
                        gskin.inverse_bind_matrices[ji]
                    else
                        scene.incremental.identity4;
                }
                var sm = try scene.skin.SkinnedMesh.init(allocator, joint_ents, ibms);
                var sm_owned = true;
                errdefer if (sm_owned) sm.deinit();
                var jm = try scene.skin.JointMatrices.init(allocator, gskin.joints.len);
                var jm_owned = true;
                errdefer if (jm_owned) jm.deinit();
                try world.set(parent_ent, scene.skin.SkinnedMesh, sm);
                sm_owned = false;
                try world.set(parent_ent, scene.skin.JointMatrices, jm);
                jm_owned = false;
            }
        }

        if (node.mesh) |mi| {
            if (mi < gscene.meshes.len) {
                const gmesh = gscene.meshes[mi];
                // Morph weights live on the node entity (also for multi-primitive meshes, whose primitive
                // entities are its children) so `weights` animation channels can drive them.
                var morph_count: usize = if (gmesh.weights) |w| w.len else 0;
                for (gmesh.primitives) |prim| morph_count = @max(morph_count, prim.morph_target_count);
                if (morph_count > 0) {
                    var morph = animation.MorphWeights{ .count = @min(morph_count, animation.MorphWeights.MAX_WEIGHTS) };
                    if (gmesh.weights) |w| {
                        const n = @min(w.len, morph.count);
                        @memcpy(morph.weights[0..n], w[0..n]);
                        @memcpy(morph.rest_weights[0..n], w[0..n]);
                    }
                    try world.set(parent_ent, animation.MorphWeights, morph);
                }
                for (gmesh.primitives, 0..) |prim, pi| {
                    // The renderer has no point or line pipeline; drawing these indices as triangles shows garbage.
                    if (prim.topology != .triangles) {
                        log.warn("glTF mesh {d} primitive {d} uses {s} topology, which is not rendered", .{ mi, pi, @tagName(prim.topology) });
                        continue;
                    }
                    const mesh_label = std.fmt.bufPrint(&label_buf, "Mesh{d}/Primitive{d}", .{ mi, pi }) catch continue;
                    const mesh_sub = svc.getSubAsset(scene_handle, mesh_label) orelse continue;
                    var skin_label_buf: [64]u8 = undefined;
                    const skin_sub = if (std.fmt.bufPrint(&skin_label_buf, "Mesh{d}/Primitive{d}/Skin", .{ mi, pi })) |sl|
                        svc.getSubAsset(scene_handle, sl)
                    else |_|
                        null;
                    const mesh_id = bridge.getMeshId(mesh_sub) orelse try bridge.registerMeshWithSkin(svc, mesh_sub, skin_sub);

                    var mat_h: ?pbr.MaterialHandle = null;
                    if (prim.material_index) |mat_i| {
                        const mat_label = std.fmt.bufPrint(&label_buf, "Material{d}", .{mat_i}) catch continue;
                        if (svc.getSubAsset(scene_handle, mat_label)) |mat_sub| {
                            mat_h = bridge.getMaterialHandle(mat_sub);
                        }
                    }

                    const mesh_ref = MeshRef{
                        .mesh_asset = mesh_id,
                        .material_handle = mat_h,
                        .bounds_radius = prim.mesh_data.bounds_radius,
                        .bounds_offset = prim.mesh_data.bounds_center,
                        .bounds_override = false,
                    };

                    if (gmesh.primitives.len == 1) {
                        try world.set(parent_ent, MeshRef, mesh_ref);
                    } else {
                        try spawned_entities.ensureUnusedCapacity(allocator, 1);
                        const prim_ent = try world.spawn();
                        spawned_entities.appendAssumeCapacity(prim_ent);
                        try world.set(prim_ent, scene.incremental.LocalTransform3D, .{});
                        try world.set(prim_ent, scene.incremental.GlobalTransform3D, .{});
                        try scene.graph.reparent(world, prim_ent, parent_ent, .{});
                        if (node.skin != null) {
                            try world.set(prim_ent, scene.skin.SkinBinding, .{ .skeleton = parent_ent });
                        }
                        if (morph_count > 0) {
                            try world.set(prim_ent, MorphWeightsBinding, .{ .source = parent_ent });
                        }
                        try world.set(prim_ent, MeshRef, mesh_ref);
                    }
                }
            }
        }
    }

    var root_entity: ?engine.EntityHandle = null;
    for (scene_root.nodes) |r_idx| {
        if (r_idx < node_entities.len) {
            if (node_entities[r_idx]) |re| {
                root_entity = re;
                break;
            }
        }
    }

    var player_entity: ?engine.EntityHandle = null;
    var clips_list: std.ArrayList(u64) = .empty;
    var clips_list_owned = true;
    errdefer if (clips_list_owned) {
        if (opts.animation_service) |asvc| {
            for (clips_list.items) |cid| _ = asvc.releaseClip(cid);
        }
        clips_list.deinit(allocator);
    };

    if (opts.animations and gscene.animations.len > 0) {
        if (root_entity) |re| {
            player_entity = re;
            try world.set(re, animation.AnimationPlayer, .{});

            const node_target_ids = try allocator.alloc(animation.TargetId, gscene.nodes.len);
            defer allocator.free(node_target_ids);
            @memset(node_target_ids, 0);

            const parent_idx = try allocator.alloc(?usize, gscene.nodes.len);
            defer allocator.free(parent_idx);
            @memset(parent_idx, null);
            for (gscene.nodes, 0..) |nd, p_i| {
                for (nd.children) |c_i| {
                    if (c_i < gscene.nodes.len) parent_idx[c_i] = p_i;
                }
            }

            var path_buf = std.ArrayList([]const u8).empty;
            defer path_buf.deinit(allocator);
            var fallback_bufs = try allocator.alloc([24]u8, gscene.nodes.len);
            defer allocator.free(fallback_bufs);
            // glTF node names are not unique; a name path shared by two nodes would make one clip track drive both.
            var used_target_ids: std.AutoHashMapUnmanaged(animation.TargetId, void) = .empty;
            defer used_target_ids.deinit(allocator);
            var dup_buf: [32]u8 = undefined;

            for (gscene.nodes, 0..) |_, ni| {
                if (node_entities[ni] == null) continue;
                path_buf.clearRetainingCapacity();
                var cur: ?usize = ni;
                while (cur) |idx| {
                    const seg = gscene.nodes[idx].name orelse (std.fmt.bufPrint(&fallback_bufs[idx], "node{d}", .{idx}) catch "node");
                    try path_buf.append(allocator, seg);
                    cur = parent_idx[idx];
                }
                std.mem.reverse([]const u8, path_buf.items);
                var tid = animation.targetIdFromPath(path_buf.items);
                if (used_target_ids.contains(tid)) {
                    try path_buf.append(allocator, std.fmt.bufPrint(&dup_buf, "#node{d}", .{ni}) catch unreachable);
                    tid = animation.targetIdFromPath(path_buf.items);
                }
                try used_target_ids.put(allocator, tid, {});
                node_target_ids[ni] = tid;
                try world.set(node_entities[ni].?, animation.AnimationTarget, .{ .id = node_target_ids[ni], .player = re });
                // `AnimationBlendMode.from_rest` players blend on top of the node's initial transform.
                const rest_lxf: scene.incremental.LocalTransform3D = if (world.getConst(node_entities[ni].?, scene.incremental.LocalTransform3D)) |l| l.* else .{};
                try world.set(node_entities[ni].?, animation.AnimationRestPose, .{
                    .translation = rest_lxf.translation,
                    .rotation = rest_lxf.rotation,
                    .scale = rest_lxf.scale,
                });
            }

            if (opts.animation_service) |anim_svc| {
                if (bridge.animation_service) |current| {
                    if (current != anim_svc) return error.AnimationServiceMismatch;
                } else {
                    bridge.animation_service = anim_svc;
                }
                const resolved_scene_idx: usize = opts.scene_index orelse gscene.default_scene orelse 0;
                const scene_key = gltf_asset_loader.SceneClipCacheKey{ .asset = scene_handle, .scene_index = resolved_scene_idx };
                if (bridge.scene_clips.get(scene_key)) |cached_clips| {
                    try clips_list.ensureUnusedCapacity(allocator, cached_clips.len);
                    for (cached_clips) |cid| {
                        if (!anim_svc.retainClip(cid)) {
                            bridge.invalidateSceneClips(scene_handle);
                            return error.InvalidAnimationClip;
                        }
                        clips_list.appendAssumeCapacity(cid);
                    }
                } else {
                    for (gscene.animations) |ganim| {
                        var max_t: f32 = 0.0;
                        for (ganim.samplers) |s| {
                            if (s.input_times.len > 0) {
                                max_t = @max(max_t, s.input_times[s.input_times.len - 1]);
                            }
                        }
                        var clip = try animation.AnimationClip.init(allocator, max_t, ganim.name);
                        var clip_owned = true;
                        errdefer if (clip_owned) clip.deinit();

                        for (ganim.channels) |ch| {
                            const tnode = ch.target_node orelse continue;
                            if (tnode >= gscene.nodes.len) continue;
                            if (ch.sampler_index >= ganim.samplers.len) continue;
                            const sampler = ganim.samplers[ch.sampler_index];
                            if (sampler.input_times.len == 0) continue;

                            const tid = node_target_ids[tnode];
                            const interp: animation.Interpolation = switch (sampler.interpolation) {
                                .linear => .linear,
                                .step => .step,
                                .cubicspline => .cubic_spline,
                            };
                            switch (ch.path) {
                                .translation, .scale => {
                                    const count = sampler.output_values.len / 3;
                                    if (count > 0) {
                                        const vecs = try allocator.alloc([3]f32, count);
                                        defer allocator.free(vecs);
                                        for (0..count) |vi| {
                                            vecs[vi] = .{
                                                sampler.output_values[vi * 3 + 0],
                                                sampler.output_values[vi * 3 + 1],
                                                sampler.output_values[vi * 3 + 2],
                                            };
                                        }
                                        try clip.addVec3Track(tid, if (ch.path == .translation) .translation else .scale, sampler.input_times, vecs, interp);
                                    }
                                },
                                .rotation => {
                                    const count = sampler.output_values.len / 4;
                                    if (count > 0) {
                                        const quats = try allocator.alloc([4]f32, count);
                                        defer allocator.free(quats);
                                        for (0..count) |qi| {
                                            quats[qi] = .{
                                                sampler.output_values[qi * 4 + 0],
                                                sampler.output_values[qi * 4 + 1],
                                                sampler.output_values[qi * 4 + 2],
                                                sampler.output_values[qi * 4 + 3],
                                            };
                                        }
                                        try clip.addQuatTrack(tid, sampler.input_times, quats, interp);
                                    }
                                },
                                .weights => {
                                    // glTF weights outputs hold one value per morph target per keyframe (three
                                    // per morph for CUBICSPLINE: in-tangents, values, out-tangents).
                                    const per_morph = if (interp == .cubic_spline) sampler.input_times.len * 3 else sampler.input_times.len;
                                    const stride = sampler.output_values.len / per_morph;
                                    if (stride > 0) {
                                        try clip.addWeightsTrack(tid, sampler.input_times, sampler.output_values, stride, interp);
                                    }
                                },
                            }
                        }

                        try clips_list.ensureUnusedCapacity(allocator, 1);
                        const cid = try anim_svc.registerClip(clip);
                        clip_owned = false;
                        clips_list.appendAssumeCapacity(cid);
                    }
                    if (clips_list.items.len > 0) {
                        const cached = try bridge.allocator.dupe(u64, clips_list.items);
                        errdefer bridge.allocator.free(cached);
                        try bridge.scene_clips.ensureUnusedCapacity(bridge.allocator, 1);
                        for (cached, 0..) |cid, ci| {
                            if (!anim_svc.retainClip(cid)) {
                                for (cached[0..ci]) |prev_cid| _ = anim_svc.releaseClip(prev_cid);
                                return error.InvalidAnimationClip;
                            }
                        }
                        bridge.scene_clips.putAssumeCapacity(scene_key, cached);
                    }
                }
            }
        }
    }

    const entities_slice = try spawned_entities.toOwnedSlice(allocator);
    errdefer {
        for (entities_slice) |e| _ = world.despawn(e) catch {};
        allocator.free(entities_slice);
    }
    const clips_slice = try clips_list.toOwnedSlice(allocator);
    clips_list_owned = false;
    return .{
        .allocator = allocator,
        .scene_handle = scene_handle,
        .entities = entities_slice,
        .node_entities = node_entities,
        .root_entity = root_entity,
        .player_entity = player_entity,
        .clips = clips_slice,
        .animation_service = opts.animation_service,
        .named_nodes = named_nodes,
        .stable_nodes = stable_nodes,
    };
}

fn stopModule(raw_app: *anyopaque) void {
    const app: *engine.App = @ptrCast(@alignCast(raw_app));
    if (app.resources.get(assets.AssetService)) |asset_svc| {
        _ = asset_svc.unregisterLoadersByOwner(MODULE_OWNER_ID);
        _ = asset_svc.unregisterCodecsByOwner(MODULE_OWNER_ID);
    }
    _ = app.services.unregisterByOwner(MODULE_OWNER_ID);
    if (app.resources.get(Render3DService)) |svc| {
        if (svc.asset_event_sub_id) |sub| {
            _ = app.events.unsubscribe(sub);
            svc.asset_event_sub_id = null;
        }
    }
    if (app.resources.get(ModuleOwnership)) |ownership| {
        const owns_render_service = ownership.owns_render_service;
        const owns_material_registry = ownership.owns_material_registry;
        const owns_gltf_bridge = ownership.owns_gltf_bridge;
        const owns_ambient_light = ownership.owns_ambient_light;
        const owns_sky_environment = ownership.owns_sky_environment;
        const owns_fog_settings = ownership.owns_fog_settings;
        _ = app.resources.remove(ModuleOwnership);
        if (owns_gltf_bridge) {
            if (app.resources.get(Render3DService)) |svc| svc.setGltfBridge(null);
            _ = app.resources.remove(GltfRuntimeBridge);
        }
        if (owns_render_service) _ = app.resources.remove(Render3DService);
        if (owns_material_registry) _ = app.resources.remove(pbr.MaterialRegistry);
        if (owns_ambient_light) _ = app.resources.remove(pbr.AmbientLight);
        if (owns_sky_environment) _ = app.resources.remove(pbr.SkyEnvironment);
        if (owns_fog_settings) _ = app.resources.remove(pbr.FogSettings);
    }
}

/// Returns the `official.render.3d` `engine.Module` descriptor providing `"engine.render.3d/1"`.
pub fn module() engine.Module {
    return .{
        .descriptor = .{
            .id = "official.render.3d",
            .version = "0.6.0",
            .provides_capabilities = &.{"engine.render.3d/1"},
            .required_capabilities = &.{ "engine.graphics.device/1", "engine.camera/1" },
            .optional_capabilities = &.{"engine.animation/1"},
        },
        .build = buildModule,
        .rollback = stopModule,
        .stop = stopModule,
    };
}

test "render3d module preserves pre-existing service resources on shutdown" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try app.resources.insert(Render3DService, try Render3DService.init(app.allocator));
    try app.resources.insert(pbr.MaterialRegistry, try pbr.MaterialRegistry.init(app.allocator));
    try app.resources.insert(pbr.AmbientLight, .{});
    try app.resources.insert(pbr.SkyEnvironment, .{});
    try app.resources.insert(pbr.FogSettings, .{});
    const original_service = app.resources.get(Render3DService).?;
    const original_materials = app.resources.get(pbr.MaterialRegistry).?;
    const original_ambient = app.resources.get(pbr.AmbientLight).?;
    const original_sky = app.resources.get(pbr.SkyEnvironment).?;
    const original_fog = app.resources.get(pbr.FogSettings).?;

    try buildModule(&app);
    stopModule(&app);

    try std.testing.expect(app.resources.get(Render3DService) == original_service);
    try std.testing.expect(app.resources.get(pbr.MaterialRegistry) == original_materials);
    try std.testing.expect(app.resources.get(pbr.AmbientLight) == original_ambient);
    try std.testing.expect(app.resources.get(pbr.SkyEnvironment) == original_sky);
    try std.testing.expect(app.resources.get(pbr.FogSettings) == original_fog);
}

test "render3d module releases only resources it created" {
    var app = engine.App.init(std.testing.allocator, .{});
    defer app.deinit();

    try buildModule(&app);
    try std.testing.expect(app.resources.contains(Render3DService));
    try std.testing.expect(app.resources.contains(pbr.MaterialRegistry));
    try std.testing.expect(app.resources.contains(pbr.AmbientLight));
    try std.testing.expect(app.resources.contains(pbr.SkyEnvironment));
    try std.testing.expect(app.resources.contains(pbr.FogSettings));
    stopModule(&app);

    try std.testing.expect(!app.resources.contains(Render3DService));
    try std.testing.expect(!app.resources.contains(pbr.MaterialRegistry));
    try std.testing.expect(!app.resources.contains(pbr.AmbientLight));
    try std.testing.expect(!app.resources.contains(pbr.SkyEnvironment));
    try std.testing.expect(!app.resources.contains(pbr.FogSettings));
}

test "Render3DService wires shader_lib, shader_reload_cache, pipeline_cache, shader_buffers, and compute_dispatches" {
    var svc = try Render3DService.init(std.testing.allocator);
    defer svc.deinit();

    // Built-in WESL modules must be registered in both shader_lib and shader_reload_cache.library.
    try std.testing.expect(svc.shader_lib.get("zengy://pbr/surface.wesl") != null);
    try std.testing.expect(svc.shader_lib.get("zengy://pbr/lighting.wesl") != null);
    try std.testing.expect(svc.shader_reload_cache.library.get("zengy://pbr/surface.wesl") != null);

    // Dependency discovery and registration with imports.
    const src = "import zengy::pbr::surface;\nimport zengy::pbr::surface;\nfn fs_main() -> vec4<f32> { return vec4<f32>(1.0); }\n";
    const deps = try Render3DService.discoverShaderDependencies(std.testing.allocator, "game://test_mat.wesl", src);
    defer Render3DService.freeShaderDependencies(std.testing.allocator, deps);
    try std.testing.expectEqual(@as(usize, 1), deps.len);
    try std.testing.expectEqualStrings("zengy://pbr/surface.wesl", deps[0]);

    const idx = try svc.registerShaderWithImports("game://test_mat.wesl", src, 7001, .{});
    try std.testing.expectEqual(@as(usize, 0), idx);

    // PipelineCache and ShaderBufferRegistry are functional.
    _ = try svc.pipeline_cache.request(.{ .kind = .render_3d, .spec_hash = 0x11, .shader_id = 7001, .shader_revision = 1 }, pipeline_cache.NORMAL_PRIORITY);
    const buf_h = try svc.shader_buffers.add(u32, &.{ 1, 2, 3, 4 });
    try std.testing.expectEqual(@as(usize, 16), svc.shader_buffers.get(buf_h).?.bytes().len);

    // Compute dispatch queueing and cleanup.
    try svc.dispatchCompute(.{ .workgroups = .{ 4, 1, 1 } });
    try std.testing.expectEqual(@as(usize, 1), svc.compute_dispatches.items.len);
    svc.clearComputeDispatches();
    try std.testing.expectEqual(@as(usize, 0), svc.compute_dispatches.items.len);
}

test "Render3DService.dispatchCompute clones pipeline and resource uniform_bytes" {
    var svc = try Render3DService.init(std.testing.allocator);
    defer svc.deinit();

    const name_buf = try std.testing.allocator.dupe(u8, "cull_pass");
    const entry_buf = try std.testing.allocator.dupe(u8, "cs_cull");
    const wgsl_buf = try std.testing.allocator.dupe(u8, "@compute fn cs_cull() {}");
    const flag_buf = try std.testing.allocator.dupe(u8, "USE_BOUNDS");
    const flags_arr = try std.testing.allocator.dupe([]const u8, &.{flag_buf});
    const bindings_arr = try std.testing.allocator.dupe(materials.BindingDesc, &.{
        .{ .group = 0, .binding = 3, .kind = .storage_buffer, .visibility = .{ .compute = true } },
    });
    const uniform_buf = try std.testing.allocator.dupe(u8, &.{ 10, 20, 30, 40 });
    const resources_arr = try std.testing.allocator.dupe(materials.CustomResourceBinding, &.{
        .{ .group = 0, .binding = 3, .kind = .uniform_bytes, .uniform_bytes = uniform_buf },
    });

    try svc.dispatchCompute(.{
        .workgroups = .{ 8, 2, 1 },
        .workgroup_size = .{ 32, 1, 1 },
        .pipeline = .{
            .name = name_buf,
            .shader = .{
                .shader = .{ .id = 99, .revision = 2 },
                .entry_point = entry_buf,
                .compiled_cs_wgsl = wgsl_buf,
                .workgroup_size = .{ 32, 1, 1 },
            },
            .bindings = bindings_arr,
            .feature_flags = flags_arr,
        },
        .resources = resources_arr,
    });

    // Free all caller-owned buffers immediately; Render3DService must own deep copies.
    std.testing.allocator.free(uniform_buf);
    std.testing.allocator.free(resources_arr);
    std.testing.allocator.free(bindings_arr);
    std.testing.allocator.free(flag_buf);
    std.testing.allocator.free(flags_arr);
    std.testing.allocator.free(wgsl_buf);
    std.testing.allocator.free(entry_buf);
    std.testing.allocator.free(name_buf);

    try std.testing.expectEqual(@as(usize, 1), svc.compute_dispatches.items.len);
    const stored = svc.compute_dispatches.items[0];
    try std.testing.expectEqualStrings("cull_pass", stored.pipeline.?.name);
    try std.testing.expectEqualStrings("cs_cull", stored.pipeline.?.shader.entry_point);
    try std.testing.expectEqualStrings("@compute fn cs_cull() {}", stored.pipeline.?.shader.compiled_cs_wgsl.?);
    try std.testing.expectEqualStrings("USE_BOUNDS", stored.pipeline.?.feature_flags[0]);
    try std.testing.expectEqual(@as(usize, 1), stored.pipeline.?.bindings.len);
    try std.testing.expectEqual(@as(usize, 1), stored.resources.len);
    try std.testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, stored.resources[0].uniform_bytes);
}
