//! glTF 2.0 & GLB Scene Importer & Procedural 3D Primitives (`src/renderer/render_3d/gltf.zig`).
//!
//! Provides:
//! - `Vertex3D`, `MeshData`, `createCubeMesh`, and `loadGltfFromMemory` (single-primitive fast path).
//! - Full GLB 2.0 + glTF 2.0 scene importer (`loadGltfSceneFromMemory` -> `GltfScene`)
//!   supporting multi-buffer (GLB BIN, base64 data URIs, external buffers), multi-mesh,
//!   multi-primitive (with morph target `POSITION`/`NORMAL` displacements, `JOINTS_0`, `WEIGHTS_0`; `TRIANGLE_STRIP` and
//!   `TRIANGLE_FAN` primitives are expanded to triangle lists), PBR materials,
//!   textures/images, node hierarchy and extras metadata, scenes, skins
//!   (`inverseBindMatrices`), and animations (float or normalized integer sampler outputs).
//! - A third-party extension registry: unknown required extensions are rejected, unknown optional
//!   extensions are ignored, and a registered fictional name is accepted as supported.

const std = @import("std");
const pbr = @import("pbr.zig");

pub const GLB_MAGIC: u32 = 0x46546C67; // "glTF"
pub const GLB_CHUNK_JSON: u32 = 0x4E4F534A; // "JSON"
pub const GLB_CHUNK_BIN: u32 = 0x004E4942; // "BIN\0"

pub const Vertex3D = extern struct {
    x: f32,
    y: f32,
    z: f32,
    nx: f32,
    ny: f32,
    nz: f32,
    u: f32,
    v: f32,
};

pub const MeshData = struct {
    allocator: std.mem.Allocator,
    vertices: []Vertex3D,
    indices: []u32,
    bounds_center: [3]f32,
    bounds_radius: f32,
    /// `TEXCOORD_1`, one pair per vertex. Null when the primitive has no second UV set.
    uv1: ?[][2]f32 = null,

    pub fn deinit(self: *MeshData) void {
        self.allocator.free(self.vertices);
        self.allocator.free(self.indices);
        if (self.uv1) |uv| self.allocator.free(uv);
    }

    /// Deep-copies vertex and index buffers into `allocator`.
    pub fn clone(self: *const MeshData, allocator: std.mem.Allocator) !MeshData {
        const verts = try allocator.dupe(Vertex3D, self.vertices);
        errdefer allocator.free(verts);
        const inds = try allocator.dupe(u32, self.indices);
        errdefer allocator.free(inds);
        const uv1 = if (self.uv1) |uv| try allocator.dupe([2]f32, uv) else null;
        return .{
            .allocator = allocator,
            .vertices = verts,
            .indices = inds,
            .bounds_center = self.bounds_center,
            .bounds_radius = self.bounds_radius,
            .uv1 = uv1,
        };
    }
};

/// External buffer slice matched by glTF buffer `uri`.
pub const ExternalBuffer = struct {
    uri: []const u8,
    bytes: []const u8,
};

/// Extracted GLB container chunks (or raw JSON if not a GLB container).
pub const GlbChunks = struct {
    json_bytes: []const u8,
    bin_bytes: ?[]const u8,
};

/// What a primitive's indices describe. Strips and fans are expanded to `.triangles` at import.
pub const PrimitiveTopology = enum {
    /// glTF mode 0 (POINTS). Not drawn by the 3D renderer.
    points,
    /// glTF modes 1-3 (LINES, LINE_LOOP, LINE_STRIP), indices kept as authored. Not drawn by the 3D renderer.
    lines,
    /// glTF modes 4-6, as a triangle list.
    triangles,
};

/// Maximum number of morph targets imported per primitive. Equal to `animation.MorphWeights.MAX_WEIGHTS`,
/// so every imported target has a weight slot; further targets are dropped at import with a warning.
pub const MAX_MORPH_TARGETS: usize = 64;

/// Per-vertex morph target displacements of one primitive (glTF `primitive.targets`).
///
/// Both arrays are target-major and dense: the displacement of vertex `v` in target `t` is at
/// `[t * vertex_count + v]`. A target without a `POSITION` (or `NORMAL`) accessor contributes zeros.
/// `TANGENT` displacements are not imported because `Vertex3D` has no tangent. Owned by the allocator
/// passed to `deinit`/`clone`.
pub const MorphTargets = struct {
    /// Number of imported targets (at most `MAX_MORPH_TARGETS`).
    target_count: usize = 0,
    /// Number of vertices of the primitive; every target holds exactly this many displacements.
    vertex_count: usize = 0,
    /// `target_count * vertex_count` position displacements in model units.
    positions: [][3]f32 = &.{},
    /// `target_count * vertex_count` normal displacements (added before renormalization).
    normals: [][3]f32 = &.{},

    /// Number of `[4]f32` slots of the GPU displacement buffer written by `packGpuDisplacements`.
    pub fn gpuDisplacementLen(self: *const MorphTargets) usize {
        return 1 + self.target_count * self.vertex_count * 2;
    }

    /// Writes the storage buffer layout read by the built-in WGSL morph path into `out`
    /// (`out.len == gpuDisplacementLen()`): slot 0 is a header whose first two lanes hold the
    /// bit patterns of `target_count` and `vertex_count` as `u32`; then, target-major, each vertex
    /// takes two `vec4<f32>` slots, position displacement then normal displacement (`w = 0`), at
    /// `1 + (t * vertex_count + v) * 2`.
    pub fn packGpuDisplacements(self: *const MorphTargets, out: [][4]f32) void {
        std.debug.assert(out.len == self.gpuDisplacementLen());
        out[0] = .{
            @bitCast(@as(u32, @intCast(self.target_count))),
            @bitCast(@as(u32, @intCast(self.vertex_count))),
            0,
            0,
        };
        for (self.positions, self.normals, 0..) |dp, dn, i| {
            out[1 + i * 2] = .{ dp[0], dp[1], dp[2], 0 };
            out[2 + i * 2] = .{ dn[0], dn[1], dn[2], 0 };
        }
    }

    /// Largest position displacement length of each target summed over all targets: the radius
    /// growth that keeps a bounding sphere conservative for any weights in `[-1, 1]`.
    pub fn maxDisplacementSum(self: *const MorphTargets) f32 {
        var total: f32 = 0;
        for (0..self.target_count) |t| {
            var max_len: f32 = 0;
            for (self.positions[t * self.vertex_count ..][0..self.vertex_count]) |d| {
                max_len = @max(max_len, @sqrt(d[0] * d[0] + d[1] * d[1] + d[2] * d[2]));
            }
            total += max_len;
        }
        return total;
    }

    /// Deep-copies both displacement arrays into `allocator`.
    pub fn clone(self: *const MorphTargets, allocator: std.mem.Allocator) !MorphTargets {
        const positions = try allocator.dupe([3]f32, self.positions);
        errdefer allocator.free(positions);
        const normals = try allocator.dupe([3]f32, self.normals);
        return .{ .target_count = self.target_count, .vertex_count = self.vertex_count, .positions = positions, .normals = normals };
    }

    /// Frees both displacement arrays.
    pub fn deinit(self: *MorphTargets, allocator: std.mem.Allocator) void {
        allocator.free(self.positions);
        allocator.free(self.normals);
        self.* = .{};
    }
};

/// CPU reference of the GPU morph path: writes `base` deformed by `targets` and `weights` into `out`.
///
/// `position += sum(w_t * dpos_t)` and `normal = normalize(normal + sum(w_t * dnormal_t))` (a zero-length
/// result keeps the base normal), with `t < min(weights.len, targets.target_count)`. UVs are copied.
/// The built-in vertex shaders apply the same sums before skinning; they renormalize after skinning,
/// which is the same direction for the rigid (or identity) transforms used here.
pub fn applyMorphTargetsCpu(base: []const Vertex3D, targets: *const MorphTargets, weights: []const f32, out: []Vertex3D) void {
    std.debug.assert(out.len == base.len);
    const count = @min(weights.len, targets.target_count);
    for (base, 0..) |vtx, v| {
        var p = [3]f32{ vtx.x, vtx.y, vtx.z };
        var n = [3]f32{ vtx.nx, vtx.ny, vtx.nz };
        if (v < targets.vertex_count) {
            for (0..count) |t| {
                const w = weights[t];
                const i = t * targets.vertex_count + v;
                for (0..3) |c| {
                    p[c] += w * targets.positions[i][c];
                    n[c] += w * targets.normals[i][c];
                }
            }
        }
        const len = @sqrt(n[0] * n[0] + n[1] * n[1] + n[2] * n[2]);
        if (len > 1e-12) {
            n = .{ n[0] / len, n[1] / len, n[2] / len };
        } else {
            n = .{ vtx.nx, vtx.ny, vtx.nz };
        }
        out[v] = .{ .x = p[0], .y = p[1], .z = p[2], .nx = n[0], .ny = n[1], .nz = n[2], .u = vtx.u, .v = vtx.v };
    }
}

/// A single renderable primitive within a `GltfMesh`.
pub const GltfPrimitive = struct {
    name: ?[]u8 = null,
    mesh_data: MeshData,
    /// Topology of `mesh_data.indices`; `spawnGltfScene` only draws `.triangles`.
    topology: PrimitiveTopology = .triangles,
    material_index: ?usize = null,
    /// Number of morph targets authored in `primitive.targets` (may exceed `MAX_MORPH_TARGETS`).
    morph_target_count: usize = 0,
    /// Imported displacements of the first `MAX_MORPH_TARGETS` targets, or `null` without targets. Owned.
    /// When present, `mesh_data.bounds_radius` already includes `MorphTargets.maxDisplacementSum()`.
    morph_targets: ?MorphTargets = null,
    joint_indices: ?[][4]u16 = null,
    joint_weights: ?[][4]f32 = null,

    pub fn deinit(self: *GltfPrimitive, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        self.mesh_data.deinit();
        if (self.morph_targets) |*mt| mt.deinit(allocator);
        if (self.joint_indices) |ji| allocator.free(ji);
        if (self.joint_weights) |jw| allocator.free(jw);
    }
};

/// A glTF mesh containing one or more primitives.
pub const GltfMesh = struct {
    name: ?[]u8 = null,
    primitives: []GltfPrimitive = &.{},
    /// Default morph target weights from the mesh `weights` property, or `null` when absent. Owned.
    weights: ?[]f32 = null,

    pub fn deinit(self: *GltfMesh, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.weights) |w| allocator.free(w);
        for (self.primitives) |*prim| prim.deinit(allocator);
        if (self.primitives.len > 0) allocator.free(self.primitives);
    }
};

/// Parsed glTF 2.0 PBR metallic-roughness material.
pub const GltfMaterial = struct {
    name: ?[]u8 = null,
    base_color_factor: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    metallic_factor: f32 = 1.0,
    roughness_factor: f32 = 1.0,
    emissive_factor: [3]f32 = .{ 0.0, 0.0, 0.0 },
    alpha_mode: pbr.AlphaMode = .opaque_,
    alpha_cutoff: f32 = 0.5,
    double_sided: bool = false,
    base_color_tex: ?usize = null,
    metallic_roughness_tex: ?usize = null,
    normal_tex: ?usize = null,
    occlusion_tex: ?usize = null,
    emissive_tex: ?usize = null,
    /// Scalar multiplier applied to sampled tangent-space normal XY components (`normalTexture.scale`).
    normal_scale: f32 = 1.0,
    /// Scalar multiplier controlling ambient occlusion influence (`occlusionTexture.strength`).
    occlusion_strength: f32 = 1.0,
    /// `KHR_texture_transform` of `baseColorTexture`. Identity when that map has no transform.
    /// Other sampled maps keep their own transforms below, so a metallic-roughness transform
    /// does not move the base-color UV.
    uv_offset: [2]f32 = .{ 0, 0 },
    uv_scale: [2]f32 = .{ 1, 1 },
    uv_rotation: f32 = 0,
    tex_coord: u32 = 0,
    /// Per-map `KHR_texture_transform` for the other sampled maps. Identity when that map has none.
    metallic_roughness_uv: pbr.UvTransform = .{},
    normal_uv: pbr.UvTransform = .{},
    occlusion_uv: pbr.UvTransform = .{},
    emissive_uv: pbr.UvTransform = .{},
    specular_uv: pbr.UvTransform = .{},
    specular_color_uv: pbr.UvTransform = .{},
    transmission_uv: pbr.UvTransform = .{},
    anisotropy_uv: pbr.UvTransform = .{},
    transmission: f32 = 0,
    /// `KHR_materials_transmission.transmissionTexture` index. Null when absent.
    /// The lit path multiplies `transmission` by the red channel of this map.
    transmission_tex: ?usize = null,
    /// `KHR_materials_ior`. 1.5 when the extension is absent.
    ior: f32 = 1.5,
    /// `KHR_materials_volume.thicknessFactor`. 0 when the extension is absent.
    thickness: f32 = 0,
    specular_factor: f32 = 1,
    /// `KHR_materials_specular.specularTexture` index. Null when absent.
    /// The lit path reads the specular factor from that texture's alpha channel.
    specular_tex: ?usize = null,
    /// `KHR_materials_specular.specularColorFactor`. White when the extension omits it.
    specular_color: [3]f32 = .{ 1, 1, 1 },
    /// `KHR_materials_specular.specularColorTexture` index. Null when absent.
    specular_color_tex: ?usize = null,
    /// `KHR_materials_anisotropy.anisotropyStrength`. 0 when the extension is absent.
    anisotropy: f32 = 0,
    /// `KHR_materials_anisotropy.anisotropyRotation` in radians. 0 when the extension omits it.
    anisotropy_rotation: f32 = 0,
    /// `KHR_materials_anisotropy.anisotropyTexture` index. Null when absent.
    /// The lit path reads direction from RG and scales strength by B.
    anisotropy_tex: ?usize = null,

    pub fn deinit(self: *GltfMaterial, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
    }

    pub fn clone(self: *const GltfMaterial, allocator: std.mem.Allocator) !GltfMaterial {
        var copy = self.*;
        copy.name = if (self.name) |n| try allocator.dupe(u8, n) else null;
        return copy;
    }
};

/// Parsed glTF 2.0 image descriptor and optional embedded byte payload.
pub const GltfImage = struct {
    name: ?[]u8 = null,
    uri: ?[]u8 = null,
    mime_type: ?[]u8 = null,
    buffer_view: ?usize = null,
    data: ?[]u8 = null,

    pub fn deinit(self: *GltfImage, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.uri) |u| allocator.free(u);
        if (self.mime_type) |m| allocator.free(m);
        if (self.data) |d| allocator.free(d);
    }
};

/// Parsed glTF 2.0 texture referencing an image index and optional sampler index.
pub const GltfTexture = struct {
    name: ?[]u8 = null,
    source: ?usize = null,
    sampler: ?usize = null,

    pub fn deinit(self: *GltfTexture, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
    }

    pub fn clone(self: *const GltfTexture, allocator: std.mem.Allocator) !GltfTexture {
        var copy = self.*;
        copy.name = if (self.name) |n| try allocator.dupe(u8, n) else null;
        return copy;
    }
};

/// Parsed glTF 2.0 scene graph node.
pub const GltfNode = struct {
    name: ?[]u8 = null,
    mesh: ?usize = null,
    skin: ?usize = null,
    children: []usize = &.{},
    translation: [3]f32 = .{ 0.0, 0.0, 0.0 },
    rotation: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    scale: [3]f32 = .{ 1.0, 1.0, 1.0 },
    matrix: ?[16]f32 = null,
    /// Compact JSON serialization of the source node's glTF `extras`, if present.
    /// The node owns this string. The importer preserves application-defined data but does not
    /// interpret its schema or convert it into engine components.
    extras_json: ?[]u8 = null,

    pub fn deinit(self: *GltfNode, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.children.len > 0) allocator.free(self.children);
        if (self.extras_json) |extras| allocator.free(extras);
    }
};

/// Parsed glTF 2.0 scene root listing top-level node indices.
pub const GltfSceneRoot = struct {
    name: ?[]u8 = null,
    nodes: []usize = &.{},

    pub fn deinit(self: *GltfSceneRoot, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.nodes.len > 0) allocator.free(self.nodes);
    }

    pub fn clone(self: *const GltfSceneRoot, allocator: std.mem.Allocator) !GltfSceneRoot {
        const name_copy = if (self.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);
        const nodes_copy: []usize = if (self.nodes.len > 0) try allocator.dupe(usize, self.nodes) else &.{};
        return .{ .name = name_copy, .nodes = nodes_copy };
    }
};

/// Parsed glTF 2.0 skin (skeleton) with joint node indices and inverse bind matrices.
pub const GltfSkin = struct {
    name: ?[]u8 = null,
    skeleton_root: ?usize = null,
    joints: []usize = &.{},
    inverse_bind_matrices: [][16]f32 = &.{},

    pub fn deinit(self: *GltfSkin, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        if (self.joints.len > 0) allocator.free(self.joints);
        if (self.inverse_bind_matrices.len > 0) allocator.free(self.inverse_bind_matrices);
    }

    pub fn clone(self: *const GltfSkin, allocator: std.mem.Allocator) !GltfSkin {
        const name_copy = if (self.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);
        const joints_copy: []usize = if (self.joints.len > 0) try allocator.dupe(usize, self.joints) else &.{};
        errdefer if (joints_copy.len > 0) allocator.free(joints_copy);
        const ibm_copy: [][16]f32 = if (self.inverse_bind_matrices.len > 0) try allocator.dupe([16]f32, self.inverse_bind_matrices) else &.{};
        return .{
            .name = name_copy,
            .skeleton_root = self.skeleton_root,
            .joints = joints_copy,
            .inverse_bind_matrices = ibm_copy,
        };
    }
};

/// Keyframe interpolation mode for glTF 2.0 animations.
pub const GltfAnimationInterpolation = enum {
    linear,
    step,
    cubicspline,
};

/// Animated node property target path.
pub const GltfAnimationPath = enum {
    translation,
    rotation,
    scale,
    weights,
};

/// Keyframe sampler holding input timestamps and flattened output values.
pub const GltfAnimationSampler = struct {
    input_times: []f32 = &.{},
    output_values: []f32 = &.{},
    interpolation: GltfAnimationInterpolation = .linear,

    pub fn deinit(self: *GltfAnimationSampler, allocator: std.mem.Allocator) void {
        if (self.input_times.len > 0) allocator.free(self.input_times);
        if (self.output_values.len > 0) allocator.free(self.output_values);
    }

    pub fn clone(self: *const GltfAnimationSampler, allocator: std.mem.Allocator) !GltfAnimationSampler {
        const times_copy: []f32 = if (self.input_times.len > 0) try allocator.dupe(f32, self.input_times) else &.{};
        errdefer if (times_copy.len > 0) allocator.free(times_copy);
        const vals_copy: []f32 = if (self.output_values.len > 0) try allocator.dupe(f32, self.output_values) else &.{};
        return .{
            .input_times = times_copy,
            .output_values = vals_copy,
            .interpolation = self.interpolation,
        };
    }
};

/// Animation channel binding a sampler to a target node and property path.
pub const GltfAnimationChannel = struct {
    sampler_index: usize,
    target_node: ?usize = null,
    path: GltfAnimationPath,
};

/// Parsed glTF 2.0 animation clip.
pub const GltfAnimation = struct {
    name: ?[]u8 = null,
    samplers: []GltfAnimationSampler = &.{},
    channels: []GltfAnimationChannel = &.{},

    pub fn deinit(self: *GltfAnimation, allocator: std.mem.Allocator) void {
        if (self.name) |n| allocator.free(n);
        for (self.samplers) |*s| s.deinit(allocator);
        if (self.samplers.len > 0) allocator.free(self.samplers);
        if (self.channels.len > 0) allocator.free(self.channels);
    }

    pub fn clone(self: *const GltfAnimation, allocator: std.mem.Allocator) !GltfAnimation {
        const name_copy = if (self.name) |n| try allocator.dupe(u8, n) else null;
        errdefer if (name_copy) |n| allocator.free(n);

        const samplers_copy: []GltfAnimationSampler = if (self.samplers.len > 0) try allocator.alloc(GltfAnimationSampler, self.samplers.len) else &.{};
        var cloned_samplers: usize = 0;
        errdefer {
            for (samplers_copy[0..cloned_samplers]) |*s| s.deinit(allocator);
            if (samplers_copy.len > 0) allocator.free(samplers_copy);
        }
        for (self.samplers, 0..) |s, i| {
            samplers_copy[i] = try s.clone(allocator);
            cloned_samplers += 1;
        }

        const channels_copy: []GltfAnimationChannel = if (self.channels.len > 0) try allocator.dupe(GltfAnimationChannel, self.channels) else &.{};
        return .{
            .name = name_copy,
            .samplers = samplers_copy,
            .channels = channels_copy,
        };
    }
};

/// Complete parsed glTF 2.0 / GLB scene container.
pub const GltfScene = struct {
    allocator: std.mem.Allocator,
    meshes: []GltfMesh = &.{},
    materials: []GltfMaterial = &.{},
    images: []GltfImage = &.{},
    textures: []GltfTexture = &.{},
    nodes: []GltfNode = &.{},
    scenes: []GltfSceneRoot = &.{},
    default_scene: ?usize = null,
    skins: []GltfSkin = &.{},
    animations: []GltfAnimation = &.{},

    pub fn deinit(self: *GltfScene) void {
        for (self.meshes) |*m| m.deinit(self.allocator);
        if (self.meshes.len > 0) self.allocator.free(self.meshes);

        for (self.materials) |*m| m.deinit(self.allocator);
        if (self.materials.len > 0) self.allocator.free(self.materials);

        for (self.images) |*img| img.deinit(self.allocator);
        if (self.images.len > 0) self.allocator.free(self.images);

        for (self.textures) |*t| t.deinit(self.allocator);
        if (self.textures.len > 0) self.allocator.free(self.textures);

        for (self.nodes) |*n| n.deinit(self.allocator);
        if (self.nodes.len > 0) self.allocator.free(self.nodes);

        for (self.scenes) |*s| s.deinit(self.allocator);
        if (self.scenes.len > 0) self.allocator.free(self.scenes);

        for (self.skins) |*sk| sk.deinit(self.allocator);
        if (self.skins.len > 0) self.allocator.free(self.skins);

        for (self.animations) |*a| a.deinit(self.allocator);
        if (self.animations.len > 0) self.allocator.free(self.animations);
    }
};

fn computeBounds(vertices: []const Vertex3D) struct { center: [3]f32, radius: f32 } {
    if (vertices.len == 0) return .{ .center = .{ 0, 0, 0 }, .radius = 0.0 };
    var min_p = [3]f32{ vertices[0].x, vertices[0].y, vertices[0].z };
    var max_p = min_p;
    for (vertices) |v| {
        min_p[0] = @min(min_p[0], v.x);
        min_p[1] = @min(min_p[1], v.y);
        min_p[2] = @min(min_p[2], v.z);
        max_p[0] = @max(max_p[0], v.x);
        max_p[1] = @max(max_p[1], v.y);
        max_p[2] = @max(max_p[2], v.z);
    }
    const cx = (min_p[0] + max_p[0]) * 0.5;
    const cy = (min_p[1] + max_p[1]) * 0.5;
    const cz = (min_p[2] + max_p[2]) * 0.5;
    var max_r2: f32 = 0.0;
    for (vertices) |v| {
        const dx = v.x - cx;
        const dy = v.y - cy;
        const dz = v.z - cz;
        max_r2 = @max(max_r2, dx * dx + dy * dy + dz * dz);
    }
    return .{ .center = .{ cx, cy, cz }, .radius = @sqrt(max_r2) };
}

fn readF32(bytes: []const u8, offset: usize) f32 {
    const bits = std.mem.readInt(u32, bytes[offset..][0..4], .little);
    return @bitCast(bits);
}

fn decodeBase64DataUri(allocator: std.mem.Allocator, uri: []const u8) ![]u8 {
    const marker = ";base64,";
    const pos = std.mem.indexOf(u8, uri, marker) orelse return error.UnsupportedBufferUri;
    const b64 = uri[pos + marker.len ..];
    const decoded_len = try std.base64.standard.Decoder.calcSizeForSlice(b64);
    const buf = try allocator.alloc(u8, decoded_len);
    errdefer allocator.free(buf);
    try std.base64.standard.Decoder.decode(buf, b64);
    return buf;
}

/// Extracts the JSON and optional BIN chunks from a GLB 2.0 binary, or returns raw JSON
/// when `bytes` does not begin with the GLB magic header.
pub fn extractGlbChunks(bytes: []const u8) !GlbChunks {
    if (bytes.len >= 4 and std.mem.readInt(u32, bytes[0..4], .little) == GLB_MAGIC) {
        if (bytes.len < 12) return error.InvalidGlb;
        const version = std.mem.readInt(u32, bytes[4..8], .little);
        if (version != 2) return error.UnsupportedGlbVersion;
        const total_len = std.mem.readInt(u32, bytes[8..12], .little);
        if (total_len < 12 or total_len > bytes.len) return error.InvalidGlb;

        var offset: usize = 12;
        var json_bytes: ?[]const u8 = null;
        var bin_bytes: ?[]const u8 = null;

        while (true) {
            const hdr_end = std.math.add(usize, offset, 8) catch return error.InvalidGlb;
            if (hdr_end > total_len) break;
            const chunk_len = std.mem.readInt(u32, bytes[offset..][0..4], .little);
            const chunk_type = std.mem.readInt(u32, bytes[offset + 4 ..][0..4], .little);
            offset = hdr_end;
            const chunk_end = std.math.add(usize, offset, chunk_len) catch return error.InvalidGlb;
            if (chunk_end > total_len) return error.InvalidGlb;
            const payload = bytes[offset..chunk_end];
            offset = chunk_end;

            if (chunk_type == GLB_CHUNK_JSON) {
                if (json_bytes == null) json_bytes = payload;
            } else if (chunk_type == GLB_CHUNK_BIN) {
                if (bin_bytes == null) bin_bytes = payload;
            }
        }
        return .{
            .json_bytes = json_bytes orelse return error.InvalidGlb,
            .bin_bytes = bin_bytes,
        };
    }

    return .{
        .json_bytes = bytes,
        .bin_bytes = null,
    };
}

pub fn jsonObject(val: std.json.Value) !std.json.ObjectMap {
    return switch (val) {
        .object => |o| o,
        else => error.InvalidGltf,
    };
}

pub fn jsonArray(val: std.json.Value) ![]const std.json.Value {
    return switch (val) {
        .array => |a| a.items,
        else => error.InvalidGltf,
    };
}

pub fn jsonInt(val: std.json.Value) !i64 {
    return switch (val) {
        .integer => |i| i,
        else => error.InvalidGltf,
    };
}

pub fn jsonUsize(val: std.json.Value) !usize {
    return switch (val) {
        .integer => |i| std.math.cast(usize, i) orelse return error.InvalidGltf,
        else => error.InvalidGltf,
    };
}

pub fn jsonFloat(val: std.json.Value) !f32 {
    return switch (val) {
        .float => |f| @floatCast(f),
        .integer => |i| @floatFromInt(i),
        else => error.InvalidGltf,
    };
}

pub fn jsonString(val: std.json.Value) ![]const u8 {
    return switch (val) {
        .string => |s| s,
        else => error.InvalidGltf,
    };
}

pub fn jsonBool(val: std.json.Value) !bool {
    return switch (val) {
        .bool => |b| b,
        else => error.InvalidGltf,
    };
}

fn optName(allocator: std.mem.Allocator, obj: std.json.ObjectMap) !?[]u8 {
    if (obj.get("name")) |nv| {
        const s = try jsonString(nv);
        return try allocator.dupe(u8, s);
    }
    return null;
}

/// Image of a texture. The core `source` wins, because it is a PNG or JPEG that always decodes. A texture without one
/// uses the KTX2 or DDS image of its extension.
fn textureSource(texture: std.json.ObjectMap) !?usize {
    if (texture.get("source")) |s| return try jsonUsize(s);
    const extensions = try jsonObject(texture.get("extensions") orelse return null);
    for ([_][]const u8{ "KHR_texture_basisu", "MSFT_texture_dds" }) |name| {
        const extension = try jsonObject(extensions.get(name) orelse continue);
        if (extension.get("source")) |s| return try jsonUsize(s);
    }
    return null;
}

const AccessorView = struct {
    bytes: []const u8,
    offset: usize,
    count: usize,
    stride: usize,
    component_type: i64,
    type_str: []const u8,
};

fn componentCountForType(type_str: []const u8) !usize {
    if (std.mem.eql(u8, type_str, "SCALAR")) return 1;
    if (std.mem.eql(u8, type_str, "VEC2")) return 2;
    if (std.mem.eql(u8, type_str, "VEC3")) return 3;
    if (std.mem.eql(u8, type_str, "VEC4")) return 4;
    if (std.mem.eql(u8, type_str, "MAT2")) return 4;
    if (std.mem.eql(u8, type_str, "MAT3")) return 9;
    if (std.mem.eql(u8, type_str, "MAT4")) return 16;
    return error.InvalidGltf;
}

fn componentByteSize(comp_type: i64) !usize {
    return switch (comp_type) {
        5120, 5121 => 1,
        5122, 5123 => 2,
        5125, 5126 => 4,
        else => error.InvalidGltf,
    };
}

/// Owner for accessor data that has to be materialized (sparse accessors) while a document is parsed.
const AccessorScratch = struct {
    allocator: std.mem.Allocator,
    buffers: *std.ArrayList([]u8),
};

/// Upper bound for one materialized sparse accessor, so a tiny document cannot request a huge zero buffer.
const max_sparse_accessor_bytes: usize = 1 << 30;

fn bufferViewSlice(
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    bv_idx: usize,
) ![]const u8 {
    if (bv_idx >= buffer_views.len) return error.InvalidGltf;
    const bv = try jsonObject(buffer_views[bv_idx]);
    const buf_idx: usize = if (bv.get("buffer")) |b| try jsonUsize(b) else 0;
    if (buf_idx >= resolved_buffers.len) return error.InvalidGltf;
    const off: usize = if (bv.get("byteOffset")) |o| try jsonUsize(o) else 0;
    const len = try jsonUsize(bv.get("byteLength") orelse return error.InvalidGltf);
    const end = std.math.add(usize, off, len) catch return error.InvalidGltf;
    const buf = resolved_buffers[buf_idx];
    if (end > buf.len) return error.InvalidGltf;
    return buf[off..end];
}

/// Returns `byte_len` bytes of a sparse `indices`/`values` object (`bufferView` + optional `byteOffset`).
fn sparseRegion(
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    region_val: std.json.Value,
    byte_len: usize,
) ![]const u8 {
    const region = try jsonObject(region_val);
    const view = try bufferViewSlice(buffer_views, resolved_buffers, try jsonUsize(region.get("bufferView") orelse return error.InvalidGltf));
    const off: usize = if (region.get("byteOffset")) |o| try jsonUsize(o) else 0;
    const end = std.math.add(usize, off, byte_len) catch return error.InvalidGltf;
    if (end > view.len) return error.InvalidGltf;
    return view[off..end];
}

/// Resolves an accessor to a readable view. Dense accessors view the source buffer directly;
/// sparse accessors are materialized (base data or zeros, then sparse substitutions) into a
/// tightly packed buffer owned by `scratch`.
fn resolveAccessorView(
    scratch: AccessorScratch,
    accessors: []const std.json.Value,
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    acc_idx: usize,
) !AccessorView {
    if (acc_idx >= accessors.len) return error.InvalidGltf;
    const acc = try jsonObject(accessors[acc_idx]);
    const sparse_val = acc.get("sparse") orelse
        return resolveDenseAccessorView(accessors, buffer_views, resolved_buffers, acc_idx);

    const count = try jsonUsize(acc.get("count") orelse return error.InvalidGltf);
    const comp_type = try jsonInt(acc.get("componentType") orelse return error.InvalidGltf);
    const type_str = try jsonString(acc.get("type") orelse return error.InvalidGltf);
    const comp_count = try componentCountForType(type_str);
    const comp_size = try componentByteSize(comp_type);
    const elem_size = std.math.mul(usize, comp_count, comp_size) catch return error.InvalidGltf;
    const total = std.math.mul(usize, count, elem_size) catch return error.InvalidGltf;
    if (total > max_sparse_accessor_bytes) return error.InvalidGltf;

    const sparse = try jsonObject(sparse_val);
    const sparse_count = try jsonUsize(sparse.get("count") orelse return error.InvalidGltf);
    if (sparse_count == 0 or sparse_count > count) return error.InvalidGltf;
    const indices_val = sparse.get("indices") orelse return error.InvalidGltf;
    const index_type = try jsonInt((try jsonObject(indices_val)).get("componentType") orelse return error.InvalidGltf);
    const index_size: usize = switch (index_type) {
        5121 => 1,
        5123 => 2,
        5125 => 4,
        else => return error.InvalidGltf,
    };
    const index_bytes = try sparseRegion(buffer_views, resolved_buffers, indices_val, sparse_count * index_size);
    const value_len = std.math.mul(usize, sparse_count, elem_size) catch return error.InvalidGltf;
    const value_bytes = try sparseRegion(buffer_views, resolved_buffers, sparse.get("values") orelse return error.InvalidGltf, value_len);

    const data = try scratch.allocator.alloc(u8, total);
    var data_owned = true;
    errdefer if (data_owned) scratch.allocator.free(data);

    if (acc.get("bufferView") != null) {
        const base = try resolveDenseAccessorView(accessors, buffer_views, resolved_buffers, acc_idx);
        for (0..count) |i| {
            @memcpy(data[i * elem_size ..][0..elem_size], base.bytes[base.offset + i * base.stride ..][0..elem_size]);
        }
    } else {
        @memset(data, 0);
    }

    for (0..sparse_count) |si| {
        const target: usize = switch (index_size) {
            1 => index_bytes[si],
            2 => std.mem.readInt(u16, index_bytes[si * 2 ..][0..2], .little),
            else => std.mem.readInt(u32, index_bytes[si * 4 ..][0..4], .little),
        };
        if (target >= count) return error.InvalidGltf;
        @memcpy(data[target * elem_size ..][0..elem_size], value_bytes[si * elem_size ..][0..elem_size]);
    }

    try scratch.buffers.append(scratch.allocator, data);
    data_owned = false;
    return .{
        .bytes = data,
        .offset = 0,
        .count = count,
        .stride = elem_size,
        .component_type = comp_type,
        .type_str = type_str,
    };
}

fn resolveDenseAccessorView(
    accessors: []const std.json.Value,
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    acc_idx: usize,
) !AccessorView {
    if (acc_idx >= accessors.len) return error.InvalidGltf;
    const acc = try jsonObject(accessors[acc_idx]);
    const count = try jsonUsize(acc.get("count") orelse return error.InvalidGltf);
    const comp_type = try jsonInt(acc.get("componentType") orelse return error.InvalidGltf);
    const type_str = try jsonString(acc.get("type") orelse return error.InvalidGltf);
    const bv_idx = try jsonUsize(acc.get("bufferView") orelse return error.InvalidGltf);
    if (bv_idx >= buffer_views.len) return error.InvalidGltf;
    const bv = try jsonObject(buffer_views[bv_idx]);
    const buf_idx: usize = if (bv.get("buffer")) |b| try jsonUsize(b) else 0;
    if (buf_idx >= resolved_buffers.len) return error.InvalidGltf;
    const bv_off: usize = if (bv.get("byteOffset")) |o| try jsonUsize(o) else 0;
    const acc_off: usize = if (acc.get("byteOffset")) |o| try jsonUsize(o) else 0;
    const comp_count = try componentCountForType(type_str);
    const comp_size = try componentByteSize(comp_type);
    const elem_size = std.math.mul(usize, comp_count, comp_size) catch return error.InvalidGltf;
    const stride: usize = if (bv.get("byteStride")) |s| blk: {
        const st = try jsonUsize(s);
        if (st < elem_size) return error.InvalidGltf;
        break :blk st;
    } else elem_size;
    const buf = resolved_buffers[buf_idx];
    if (bv.get("byteLength")) |bvl_val| {
        const bv_len = try jsonUsize(bvl_val);
        const bv_end = std.math.add(usize, bv_off, bv_len) catch return error.InvalidGltf;
        if (bv_end > buf.len) return error.InvalidGltf;
        if (count > 0) {
            const rel_step = std.math.mul(usize, count - 1, stride) catch return error.InvalidGltf;
            const rel_start = std.math.add(usize, acc_off, rel_step) catch return error.InvalidGltf;
            const rel_end = std.math.add(usize, rel_start, elem_size) catch return error.InvalidGltf;
            if (rel_end > bv_len) return error.InvalidGltf;
        } else {
            if (acc_off > bv_len) return error.InvalidGltf;
        }
    }
    const start_off = std.math.add(usize, bv_off, acc_off) catch return error.InvalidGltf;
    if (count > 0) {
        const step = std.math.mul(usize, count - 1, stride) catch return error.InvalidGltf;
        const last_start = std.math.add(usize, start_off, step) catch return error.InvalidGltf;
        const last_end = std.math.add(usize, last_start, elem_size) catch return error.InvalidGltf;
        if (last_end > buf.len) return error.InvalidGltf;
    } else {
        if (start_off > buf.len) return error.InvalidGltf;
    }
    return .{
        .bytes = buf,
        .offset = start_off,
        .count = count,
        .stride = stride,
        .component_type = comp_type,
        .type_str = type_str,
    };
}

fn readNormalizedComponentF32(bytes: []const u8, offset: usize, comp_type: i64) !f32 {
    return switch (comp_type) {
        5126 => readF32(bytes, offset),
        // Signed normalized values map to [-1, 1]; the most negative code clamps to -1 (glTF 2.0, 3.11).
        5120 => @max(@as(f32, @floatFromInt(@as(i8, @bitCast(bytes[offset])))) / 127.0, -1.0),
        5122 => @max(@as(f32, @floatFromInt(std.mem.readInt(i16, bytes[offset..][0..2], .little))) / 32767.0, -1.0),
        5121 => @as(f32, @floatFromInt(bytes[offset])) / 255.0,
        5123 => @as(f32, @floatFromInt(std.mem.readInt(u16, bytes[offset..][0..2], .little))) / 65535.0,
        else => error.InvalidGltf,
    };
}

/// Reads one VEC3 morph target displacement accessor into `dst` (`dst.len` vertices). glTF 2.0 and
/// `KHR_mesh_quantization` allow float, and signed byte/short either normalized or (for positions) raw.
fn readMorphDisplacements(
    scratch: AccessorScratch,
    accessors: []const std.json.Value,
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    acc_idx: usize,
    allow_raw_integers: bool,
    dst: [][3]f32,
) !void {
    const view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, acc_idx);
    if (!std.mem.eql(u8, view.type_str, "VEC3") or view.count != dst.len) return error.InvalidGltf;
    const normalized = if ((try jsonObject(accessors[acc_idx])).get("normalized")) |nv| try jsonBool(nv) else false;
    switch (view.component_type) {
        5126 => {},
        5120, 5122 => if (!normalized and !allow_raw_integers) return error.InvalidGltf,
        else => return error.InvalidGltf,
    }
    const csz = try componentByteSize(view.component_type);
    for (dst, 0..) |*d, vi| {
        const base = view.offset + vi * view.stride;
        for (0..3) |c| {
            const off = base + c * csz;
            d[c] = if (view.component_type == 5126 or normalized)
                try readNormalizedComponentF32(view.bytes, off, view.component_type)
            else switch (view.component_type) {
                5120 => @floatFromInt(@as(i8, @bitCast(view.bytes[off]))),
                else => @floatFromInt(std.mem.readInt(i16, view.bytes[off..][0..2], .little)),
            };
            if (!std.math.isFinite(d[c])) return error.InvalidGltf;
        }
    }
}

/// Imports `POSITION` and `NORMAL` displacements of `primitive.targets`. Targets past `MAX_MORPH_TARGETS`
/// are dropped with a warning (their weights could not be stored in `animation.MorphWeights` either).
fn parseMorphTargets(
    allocator: std.mem.Allocator,
    scratch: AccessorScratch,
    target_items: []const std.json.Value,
    accessors: []const std.json.Value,
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
    vert_count: usize,
) !?MorphTargets {
    if (target_items.len == 0) return null;
    const target_count = @min(target_items.len, MAX_MORPH_TARGETS);
    if (target_items.len > MAX_MORPH_TARGETS) {
        std.log.warn("glTF primitive has {d} morph targets; only the first {d} are imported", .{ target_items.len, MAX_MORPH_TARGETS });
    }
    const total = std.math.mul(usize, target_count, vert_count) catch return error.InvalidGltf;
    const positions = try allocator.alloc([3]f32, total);
    errdefer allocator.free(positions);
    const normals = try allocator.alloc([3]f32, total);
    errdefer allocator.free(normals);
    @memset(positions, .{ 0, 0, 0 });
    @memset(normals, .{ 0, 0, 0 });
    for (target_items[0..target_count], 0..) |t_val, t| {
        const t_obj = try jsonObject(t_val);
        const dst_p = positions[t * vert_count ..][0..vert_count];
        const dst_n = normals[t * vert_count ..][0..vert_count];
        if (t_obj.get("POSITION")) |pv| try readMorphDisplacements(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(pv), true, dst_p);
        if (t_obj.get("NORMAL")) |nv| try readMorphDisplacements(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(nv), false, dst_n);
    }
    return .{ .target_count = target_count, .vertex_count = vert_count, .positions = positions, .normals = normals };
}

fn parsePrimitive(
    allocator: std.mem.Allocator,
    scratch: AccessorScratch,
    prim: std.json.ObjectMap,
    accessors: []const std.json.Value,
    buffer_views: []const std.json.Value,
    resolved_buffers: []const []const u8,
) !GltfPrimitive {
    const attrs = try jsonObject(prim.get("attributes") orelse return error.InvalidGltf);
    const pos_acc_idx = try jsonUsize(attrs.get("POSITION") orelse return error.MissingPositionAttribute);
    const pos_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, pos_acc_idx);
    if (!std.mem.eql(u8, pos_view.type_str, "VEC3") or pos_view.component_type != 5126) return error.InvalidGltf;
    const vert_count = pos_view.count;

    const norm_view: ?AccessorView = if (attrs.get("NORMAL")) |nv| blk: {
        const v = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(nv));
        if (!std.mem.eql(u8, v.type_str, "VEC3") or v.component_type != 5126 or v.count != vert_count) return error.InvalidGltf;
        break :blk v;
    } else null;

    const uv_view: ?AccessorView = if (attrs.get("TEXCOORD_0")) |tv| blk: {
        const v = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(tv));
        if (!std.mem.eql(u8, v.type_str, "VEC2") or v.count != vert_count) return error.InvalidGltf;
        if (v.component_type != 5126 and v.component_type != 5121 and v.component_type != 5123) return error.InvalidGltf;
        break :blk v;
    } else null;

    const uv1_view: ?AccessorView = if (attrs.get("TEXCOORD_1")) |tv| blk: {
        const v = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(tv));
        if (!std.mem.eql(u8, v.type_str, "VEC2") or v.count != vert_count) return error.InvalidGltf;
        if (v.component_type != 5126 and v.component_type != 5121 and v.component_type != 5123) return error.InvalidGltf;
        break :blk v;
    } else null;

    const vertices = try allocator.alloc(Vertex3D, vert_count);
    errdefer allocator.free(vertices);

    for (0..vert_count) |vi| {
        const p_base = pos_view.offset + vi * pos_view.stride;
        var v = Vertex3D{
            .x = readF32(pos_view.bytes, p_base + 0),
            .y = readF32(pos_view.bytes, p_base + 4),
            .z = readF32(pos_view.bytes, p_base + 8),
            .nx = 0,
            .ny = 1,
            .nz = 0,
            .u = 0,
            .v = 0,
        };
        if (norm_view) |nv| {
            const base = nv.offset + vi * nv.stride;
            v.nx = readF32(nv.bytes, base + 0);
            v.ny = readF32(nv.bytes, base + 4);
            v.nz = readF32(nv.bytes, base + 8);
        }
        if (uv_view) |tv| {
            const base = tv.offset + vi * tv.stride;
            const csz = try componentByteSize(tv.component_type);
            v.u = try readNormalizedComponentF32(tv.bytes, base + 0, tv.component_type);
            v.v = try readNormalizedComponentF32(tv.bytes, base + csz, tv.component_type);
        }
        vertices[vi] = v;
    }

    var uv1: ?[][2]f32 = null;
    errdefer if (uv1) |coords| allocator.free(coords);
    if (uv1_view) |tv| {
        const coords = try allocator.alloc([2]f32, vert_count);
        uv1 = coords;
        for (0..vert_count) |vi| {
            const base = tv.offset + vi * tv.stride;
            const csz = try componentByteSize(tv.component_type);
            coords[vi] = .{
                try readNormalizedComponentF32(tv.bytes, base + 0, tv.component_type),
                try readNormalizedComponentF32(tv.bytes, base + csz, tv.component_type),
            };
        }
    }

    var indices: []u32 = undefined;
    if (prim.get("indices")) |idx_val| {
        const idx_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(idx_val));
        if (!std.mem.eql(u8, idx_view.type_str, "SCALAR")) return error.InvalidGltf;
        if (idx_view.component_type != 5121 and idx_view.component_type != 5123 and idx_view.component_type != 5125) {
            return error.UnsupportedIndexType;
        }
        indices = try allocator.alloc(u32, idx_view.count);
        errdefer allocator.free(indices);
        for (0..idx_view.count) |ii| {
            const off = idx_view.offset + ii * idx_view.stride;
            const idx: u32 = switch (idx_view.component_type) {
                5123 => std.mem.readInt(u16, idx_view.bytes[off..][0..2], .little),
                5125 => std.mem.readInt(u32, idx_view.bytes[off..][0..4], .little),
                5121 => idx_view.bytes[off],
                else => return error.UnsupportedIndexType,
            };
            if (idx >= vert_count) return error.InvalidGltf;
            indices[ii] = idx;
        }
    } else {
        indices = try allocator.alloc(u32, vert_count);
        for (0..vert_count) |ii| indices[ii] = @intCast(ii);
    }
    errdefer allocator.free(indices);

    // The renderer draws triangle lists; strips and fans are expanded here (glTF 2.0, 3.7.2.1).
    // POINTS and LINES* (0-3) keep their indices and are tagged so they are not drawn as triangles.
    const mode: i64 = if (prim.get("mode")) |mv| try jsonInt(mv) else 4;
    const topology: PrimitiveTopology = switch (mode) {
        0 => .points,
        1, 2, 3 => .lines,
        else => .triangles,
    };
    switch (mode) {
        0...4 => {},
        5, 6 => {
            const tri_count = if (indices.len >= 3) indices.len - 2 else 0;
            const list = try allocator.alloc(u32, tri_count * 3);
            for (0..tri_count) |i| {
                const tri: [3]u32 = if (mode == 5)
                    (if (i % 2 == 0) .{ indices[i], indices[i + 1], indices[i + 2] } else .{ indices[i], indices[i + 2], indices[i + 1] })
                else
                    .{ indices[i + 1], indices[i + 2], indices[0] };
                list[i * 3 ..][0..3].* = tri;
            }
            allocator.free(indices);
            indices = list;
        },
        else => return error.InvalidGltf,
    }

    var joint_indices: ?[][4]u16 = null;
    errdefer if (joint_indices) |ji| allocator.free(ji);
    if (attrs.get("JOINTS_0")) |jv| {
        const j_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(jv));
        if (!std.mem.eql(u8, j_view.type_str, "VEC4") or j_view.count != vert_count) return error.InvalidGltf;
        if (j_view.component_type != 5121 and j_view.component_type != 5123) return error.InvalidGltf;
        const ji = try allocator.alloc([4]u16, j_view.count);
        errdefer allocator.free(ji);
        for (0..j_view.count) |vi| {
            const base = j_view.offset + vi * j_view.stride;
            switch (j_view.component_type) {
                5121 => {
                    ji[vi] = .{
                        j_view.bytes[base + 0],
                        j_view.bytes[base + 1],
                        j_view.bytes[base + 2],
                        j_view.bytes[base + 3],
                    };
                },
                5123 => {
                    ji[vi] = .{
                        std.mem.readInt(u16, j_view.bytes[base + 0 ..][0..2], .little),
                        std.mem.readInt(u16, j_view.bytes[base + 2 ..][0..2], .little),
                        std.mem.readInt(u16, j_view.bytes[base + 4 ..][0..2], .little),
                        std.mem.readInt(u16, j_view.bytes[base + 6 ..][0..2], .little),
                    };
                },
                else => return error.InvalidGltf,
            }
        }
        joint_indices = ji;
    }

    var joint_weights: ?[][4]f32 = null;
    errdefer if (joint_weights) |jw| allocator.free(jw);
    if (attrs.get("WEIGHTS_0")) |wv| {
        const w_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers, try jsonUsize(wv));
        if (!std.mem.eql(u8, w_view.type_str, "VEC4") or w_view.count != vert_count) return error.InvalidGltf;
        if (w_view.component_type != 5126 and w_view.component_type != 5121 and w_view.component_type != 5123) return error.InvalidGltf;
        const csz = try componentByteSize(w_view.component_type);
        const jw = try allocator.alloc([4]f32, w_view.count);
        errdefer allocator.free(jw);
        for (0..w_view.count) |vi| {
            const base = w_view.offset + vi * w_view.stride;
            jw[vi] = .{
                try readNormalizedComponentF32(w_view.bytes, base + 0 * csz, w_view.component_type),
                try readNormalizedComponentF32(w_view.bytes, base + 1 * csz, w_view.component_type),
                try readNormalizedComponentF32(w_view.bytes, base + 2 * csz, w_view.component_type),
                try readNormalizedComponentF32(w_view.bytes, base + 3 * csz, w_view.component_type),
            };
        }
        joint_weights = jw;
    }

    const material_index: ?usize = if (prim.get("material")) |mv| try jsonUsize(mv) else null;
    const morph_target_count: usize = if (prim.get("targets")) |tv| (try jsonArray(tv)).len else 0;
    var morph_targets: ?MorphTargets = if (prim.get("targets")) |tv|
        try parseMorphTargets(allocator, scratch, try jsonArray(tv), accessors, buffer_views, resolved_buffers, vert_count)
    else
        null;
    errdefer if (morph_targets) |*mt| mt.deinit(allocator);
    var bounds = computeBounds(vertices);
    // Keep culling conservative for any weights in [-1, 1]: the deformed mesh stays inside this sphere.
    if (morph_targets) |*mt| bounds.radius += mt.maxDisplacementSum();

    return .{
        .name = null,
        .mesh_data = .{
            .allocator = allocator,
            .vertices = vertices,
            .indices = indices,
            .bounds_center = bounds.center,
            .bounds_radius = bounds.radius,
            .uv1 = uv1,
        },
        .topology = topology,
        .material_index = material_index,
        .morph_target_count = morph_target_count,
        .morph_targets = morph_targets,
        .joint_indices = joint_indices,
        .joint_weights = joint_weights,
    };
}

/// Extension names the importer already reads. They count as supported without a registry entry.
pub const builtin_gltf_extensions = [_][]const u8{
    "KHR_materials_transmission",
    "KHR_materials_ior",
    "KHR_materials_volume",
    "KHR_materials_specular",
    "KHR_materials_anisotropy",
    "KHR_texture_transform",
    "KHR_texture_basisu",
    "MSFT_texture_dds",
};

/// Third-party glTF extension registry.
///
/// Contract:
/// - Built-in names in `builtin_gltf_extensions` are always supported.
/// - `register` adds one third-party name. Registration does not parse that extension's payload;
///   it only marks the name as supported for the required/optional check.
/// - A name listed in `extensionsRequired` that is neither built-in nor registered is rejected
///   with `error.UnsupportedGltfExtension`.
/// - A name listed only in `extensionsUsed` (optional) and not supported is ignored: the document
///   still loads, and the unknown payload is left unread.
/// - Node `extras` are preserved independently of this registry.
pub const GltfExtensionRegistry = struct {
    allocator: std.mem.Allocator,
    names: std.ArrayList([]u8) = .empty,

    /// Creates an empty registry. Built-in importer extensions stay supported without registration.
    pub fn init(allocator: std.mem.Allocator) GltfExtensionRegistry {
        return .{ .allocator = allocator };
    }

    /// Frees registered names.
    pub fn deinit(self: *GltfExtensionRegistry) void {
        for (self.names.items) |name| self.allocator.free(name);
        self.names.deinit(self.allocator);
        self.* = undefined;
    }

    /// Marks `name` as a supported third-party extension. An empty name is rejected.
    /// Registering a built-in or already registered name is a no-op.
    pub fn register(self: *GltfExtensionRegistry, name: []const u8) !void {
        if (name.len == 0) return error.InvalidGltfExtensionName;
        if (self.supports(name)) return;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.names.append(self.allocator, owned);
    }

    /// True when `name` is built-in or was registered on this registry.
    pub fn supports(self: *const GltfExtensionRegistry, name: []const u8) bool {
        if (isBuiltinGltfExtension(name)) return true;
        for (self.names.items) |registered| {
            if (std.mem.eql(u8, registered, name)) return true;
        }
        return false;
    }
};

fn isBuiltinGltfExtension(name: []const u8) bool {
    for (builtin_gltf_extensions) |builtin| {
        if (std.mem.eql(u8, builtin, name)) return true;
    }
    return false;
}

fn extensionSupported(registry: ?*const GltfExtensionRegistry, name: []const u8) bool {
    if (registry) |reg| return reg.supports(name);
    return isBuiltinGltfExtension(name);
}

fn validateExtensionList(list_val: std.json.Value, registry: ?*const GltfExtensionRegistry, required: bool) !void {
    const items = try jsonArray(list_val);
    for (items) |item| {
        const name = try jsonString(item);
        if (required and !extensionSupported(registry, name)) return error.UnsupportedGltfExtension;
    }
}

fn validateDocumentExtensions(root: std.json.ObjectMap, registry: ?*const GltfExtensionRegistry) !void {
    if (root.get("extensionsUsed")) |used| try validateExtensionList(used, registry, false);
    if (root.get("extensionsRequired")) |required| try validateExtensionList(required, registry, true);
}

/// Loads a full glTF 2.0 or GLB 2.0 scene from memory, resolving GLB `BIN` chunks,
/// `;base64,` data URIs, and `external_buffers` by URI.
/// Unknown required extensions are rejected. Unknown optional extensions are ignored.
pub fn loadGltfSceneFromMemory(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    external_buffers: ?[]const ExternalBuffer,
) !GltfScene {
    return loadGltfSceneFromMemoryWithRegistry(allocator, bytes, external_buffers, null);
}

/// Same as `loadGltfSceneFromMemory`, using `registry` to accept additional third-party extensions.
/// A null registry supports only the built-in importer extensions.
pub fn loadGltfSceneFromMemoryWithRegistry(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    external_buffers: ?[]const ExternalBuffer,
    registry: ?*const GltfExtensionRegistry,
) !GltfScene {
    return loadGltfSceneInternal(allocator, bytes, external_buffers, null, registry);
}

const SampledTexture = struct {
    index: usize,
    uv: pbr.UvTransform,
};

fn readTexCoord(tc: usize, slot_name: []const u8, mat_name: ?[]const u8) u32 {
    // The lit path samples set 0 and set 1. A higher set falls back to set 0.
    if (tc <= 1) return @intCast(tc);
    std.log.warn(
        "glTF material \"{s}\" {s} uses texCoord={d}; the lit path samples TEXCOORD_0 or TEXCOORD_1",
        .{ mat_name orelse "<unnamed>", slot_name, tc },
    );
    return 0;
}

fn applyTextureTransform(uv: *pbr.UvTransform, info: std.json.ObjectMap, slot_name: []const u8, mat_name: ?[]const u8) !void {
    const extensions = info.get("extensions") orelse return;
    const ext_obj = try jsonObject(extensions);
    const transform_val = ext_obj.get("KHR_texture_transform") orelse return;
    const transform = try jsonObject(transform_val);
    if (transform.get("offset")) |off| {
        const arr = try jsonArray(off);
        if (arr.len != 2) return error.InvalidGltf;
        uv.offset = .{ try jsonFloat(arr[0]), try jsonFloat(arr[1]) };
    }
    if (transform.get("scale")) |sc| {
        const arr = try jsonArray(sc);
        if (arr.len != 2) return error.InvalidGltf;
        uv.scale = .{ try jsonFloat(arr[0]), try jsonFloat(arr[1]) };
    }
    if (transform.get("rotation")) |rot| uv.rotation = try jsonFloat(rot);
    if (transform.get("texCoord")) |tc| uv.tex_coord = readTexCoord(try jsonUsize(tc), slot_name, mat_name);
}

fn parseSampledTexture(obj: std.json.ObjectMap, slot_name: []const u8, mat_name: ?[]const u8) !SampledTexture {
    const idx = try jsonUsize(obj.get("index") orelse return error.InvalidGltf);
    var uv = pbr.UvTransform{};
    if (obj.get("texCoord")) |tc_val| uv.tex_coord = readTexCoord(try jsonUsize(tc_val), slot_name, mat_name);
    try applyTextureTransform(&uv, obj, slot_name, mat_name);
    return .{ .index = idx, .uv = uv };
}

fn storeBaseUv(mat: *GltfMaterial, uv: pbr.UvTransform) void {
    mat.uv_offset = uv.offset;
    mat.uv_scale = uv.scale;
    mat.uv_rotation = uv.rotation;
    mat.tex_coord = uv.tex_coord;
}

fn loadGltfSceneInternal(
    allocator: std.mem.Allocator,
    bytes: []const u8,
    external_buffers: ?[]const ExternalBuffer,
    fallback_buffer0: ?[]const u8,
    registry: ?*const GltfExtensionRegistry,
) !GltfScene {
    const chunks = try extractGlbChunks(bytes);
    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, chunks.json_bytes, .{});
    defer parsed.deinit();
    const root = try jsonObject(parsed.value);
    try validateDocumentExtensions(root, registry);

    // 1. Resolve buffers
    var owned_buffers: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_buffers.items) |b| allocator.free(b);
        owned_buffers.deinit(allocator);
    }
    var resolved_buffers: std.ArrayList([]const u8) = .empty;
    defer resolved_buffers.deinit(allocator);

    if (root.get("buffers")) |bufs_val| {
        const buf_items = try jsonArray(bufs_val);
        for (buf_items, 0..) |b_val, bi| {
            const b_obj = try jsonObject(b_val);
            if (bi == 0 and fallback_buffer0 != null) {
                try resolved_buffers.append(allocator, fallback_buffer0.?);
            } else if (b_obj.get("uri")) |uri_val| {
                const uri = try jsonString(uri_val);
                if (std.mem.startsWith(u8, uri, "data:")) {
                    const decoded = try decodeBase64DataUri(allocator, uri);
                    errdefer allocator.free(decoded);
                    try owned_buffers.append(allocator, decoded);
                    try resolved_buffers.append(allocator, decoded);
                } else if (external_buffers) |exts| {
                    var found: ?[]const u8 = null;
                    for (exts) |ext| {
                        if (std.mem.eql(u8, ext.uri, uri)) {
                            found = ext.bytes;
                            break;
                        }
                    }
                    try resolved_buffers.append(allocator, found orelse return error.MissingExternalBuffer);
                } else {
                    return error.MissingExternalBuffer;
                }
            } else if (bi == 0 and chunks.bin_bytes != null) {
                try resolved_buffers.append(allocator, chunks.bin_bytes.?);
            } else {
                return error.MissingGltfBufferUri;
            }
        }
    } else if (fallback_buffer0) |fb| {
        try resolved_buffers.append(allocator, fb);
    } else if (chunks.bin_bytes) |bin| {
        try resolved_buffers.append(allocator, bin);
    }

    const empty_vals: []const std.json.Value = &.{};
    const buffer_views = if (root.get("bufferViews")) |bv| try jsonArray(bv) else empty_vals;
    const accessors = if (root.get("accessors")) |ac| try jsonArray(ac) else empty_vals;

    // Sparse accessors are materialized into `owned_buffers`, which outlive every accessor view below.
    const scratch: AccessorScratch = .{ .allocator = allocator, .buffers = &owned_buffers };

    var scene = GltfScene{ .allocator = allocator };
    errdefer scene.deinit();

    // 2. Meshes & Primitives
    if (root.get("meshes")) |meshes_val| {
        const mesh_items = try jsonArray(meshes_val);
        const meshes = try allocator.alloc(GltfMesh, mesh_items.len);
        @memset(meshes, GltfMesh{});
        scene.meshes = meshes;

        for (mesh_items, 0..) |m_val, mi| {
            const m_obj = try jsonObject(m_val);
            meshes[mi].name = try optName(allocator, m_obj);
            if (m_obj.get("weights")) |w_val| {
                const w_items = try jsonArray(w_val);
                const weights = try allocator.alloc(f32, w_items.len);
                meshes[mi].weights = weights;
                for (w_items, 0..) |item, wi| {
                    weights[wi] = try jsonFloat(item);
                    if (!std.math.isFinite(weights[wi])) return error.InvalidGltf;
                }
            }
            const prim_items = try jsonArray(m_obj.get("primitives") orelse return error.InvalidGltf);
            const prims = try allocator.alloc(GltfPrimitive, prim_items.len);
            var prim_count: usize = 0;
            errdefer {
                for (prims[0..prim_count]) |*p| p.deinit(allocator);
                allocator.free(prims);
            }
            for (prim_items, 0..) |p_val, pi| {
                prims[pi] = try parsePrimitive(allocator, scratch, try jsonObject(p_val), accessors, buffer_views, resolved_buffers.items);
                prim_count += 1;
            }
            meshes[mi].primitives = prims;
        }
    }

    // 3. Materials
    if (root.get("materials")) |mats_val| {
        const mat_items = try jsonArray(mats_val);
        const materials = try allocator.alloc(GltfMaterial, mat_items.len);
        @memset(materials, GltfMaterial{});
        scene.materials = materials;

        for (mat_items, 0..) |m_val, mi| {
            const m_obj = try jsonObject(m_val);
            var mat = GltfMaterial{
                .name = try optName(allocator, m_obj),
            };
            errdefer mat.deinit(allocator);
            if (m_obj.get("pbrMetallicRoughness")) |pbr_val| {
                const pbr_obj = try jsonObject(pbr_val);
                if (pbr_obj.get("baseColorFactor")) |bcf| {
                    const bcf_arr = try jsonArray(bcf);
                    if (bcf_arr.len != 4) return error.InvalidGltf;
                    for (0..4) |ci| mat.base_color_factor[ci] = try jsonFloat(bcf_arr[ci]);
                }
                if (pbr_obj.get("metallicFactor")) |mf| mat.metallic_factor = try jsonFloat(mf);
                if (pbr_obj.get("roughnessFactor")) |rf| mat.roughness_factor = try jsonFloat(rf);
                if (pbr_obj.get("baseColorTexture")) |bct| {
                    const sampled = try parseSampledTexture(try jsonObject(bct), "baseColorTexture", mat.name);
                    mat.base_color_tex = sampled.index;
                    storeBaseUv(&mat, sampled.uv);
                }
                if (pbr_obj.get("metallicRoughnessTexture")) |mrt| {
                    const sampled = try parseSampledTexture(try jsonObject(mrt), "metallicRoughnessTexture", mat.name);
                    mat.metallic_roughness_tex = sampled.index;
                    mat.metallic_roughness_uv = sampled.uv;
                }
            }
            if (m_obj.get("emissiveFactor")) |ef| {
                const ef_arr = try jsonArray(ef);
                if (ef_arr.len != 3) return error.InvalidGltf;
                for (0..3) |ci| mat.emissive_factor[ci] = try jsonFloat(ef_arr[ci]);
            }
            if (m_obj.get("alphaMode")) |am| {
                const am_str = try jsonString(am);
                if (std.mem.eql(u8, am_str, "MASK"))
                    mat.alpha_mode = .mask
                else if (std.mem.eql(u8, am_str, "BLEND"))
                    mat.alpha_mode = .blend
                else if (std.mem.eql(u8, am_str, "OPAQUE"))
                    mat.alpha_mode = .opaque_
                else
                    return error.InvalidGltf;
            }
            if (m_obj.get("alphaCutoff")) |ac| mat.alpha_cutoff = try jsonFloat(ac);
            if (m_obj.get("doubleSided")) |ds| mat.double_sided = try jsonBool(ds);
            if (m_obj.get("normalTexture")) |nt| {
                const nt_obj = try jsonObject(nt);
                const sampled = try parseSampledTexture(nt_obj, "normalTexture", mat.name);
                mat.normal_tex = sampled.index;
                mat.normal_uv = sampled.uv;
                if (nt_obj.get("scale")) |sc| mat.normal_scale = try jsonFloat(sc);
            }
            if (m_obj.get("occlusionTexture")) |ot| {
                const ot_obj = try jsonObject(ot);
                const sampled = try parseSampledTexture(ot_obj, "occlusionTexture", mat.name);
                mat.occlusion_tex = sampled.index;
                mat.occlusion_uv = sampled.uv;
                if (ot_obj.get("strength")) |st| mat.occlusion_strength = try jsonFloat(st);
            }
            if (m_obj.get("emissiveTexture")) |et| {
                const sampled = try parseSampledTexture(try jsonObject(et), "emissiveTexture", mat.name);
                mat.emissive_tex = sampled.index;
                mat.emissive_uv = sampled.uv;
            }
            if (m_obj.get("extensions")) |ext_val| {
                const ext = try jsonObject(ext_val);
                if (ext.get("KHR_materials_transmission")) |transmission_val| {
                    const transmission = try jsonObject(transmission_val);
                    if (transmission.get("transmissionFactor")) |factor| mat.transmission = try jsonFloat(factor);
                    if (transmission.get("transmissionTexture")) |tex| {
                        const sampled = try parseSampledTexture(try jsonObject(tex), "transmissionTexture", mat.name);
                        mat.transmission_tex = sampled.index;
                        mat.transmission_uv = sampled.uv;
                    }
                }
                if (ext.get("KHR_materials_ior")) |ior_val| {
                    const ior = try jsonObject(ior_val);
                    if (ior.get("ior")) |factor| mat.ior = try jsonFloat(factor);
                }
                if (ext.get("KHR_materials_volume")) |volume_val| {
                    const volume = try jsonObject(volume_val);
                    if (volume.get("thicknessFactor")) |factor| mat.thickness = try jsonFloat(factor);
                }
                if (ext.get("KHR_materials_specular")) |specular_val| {
                    const specular = try jsonObject(specular_val);
                    if (specular.get("specularFactor")) |factor| mat.specular_factor = try jsonFloat(factor);
                    if (specular.get("specularTexture")) |tex| {
                        const sampled = try parseSampledTexture(try jsonObject(tex), "specularTexture", mat.name);
                        mat.specular_tex = sampled.index;
                        mat.specular_uv = sampled.uv;
                    }
                    if (specular.get("specularColorFactor")) |color_val| {
                        const color = try jsonArray(color_val);
                        if (color.len != 3) return error.InvalidGltf;
                        mat.specular_color = .{ try jsonFloat(color[0]), try jsonFloat(color[1]), try jsonFloat(color[2]) };
                    }
                    if (specular.get("specularColorTexture")) |tex| {
                        const sampled = try parseSampledTexture(try jsonObject(tex), "specularColorTexture", mat.name);
                        mat.specular_color_tex = sampled.index;
                        mat.specular_color_uv = sampled.uv;
                    }
                }
                if (ext.get("KHR_materials_anisotropy")) |anisotropy_val| {
                    const anisotropy = try jsonObject(anisotropy_val);
                    if (anisotropy.get("anisotropyStrength")) |factor| mat.anisotropy = try jsonFloat(factor);
                    if (anisotropy.get("anisotropyRotation")) |rotation| mat.anisotropy_rotation = try jsonFloat(rotation);
                    if (anisotropy.get("anisotropyTexture")) |tex| {
                        const sampled = try parseSampledTexture(try jsonObject(tex), "anisotropyTexture", mat.name);
                        mat.anisotropy_tex = sampled.index;
                        mat.anisotropy_uv = sampled.uv;
                    }
                }
            }
            materials[mi] = mat;
        }
    }

    // 4. Images
    if (root.get("images")) |imgs_val| {
        const img_items = try jsonArray(imgs_val);
        const images = try allocator.alloc(GltfImage, img_items.len);
        @memset(images, GltfImage{});
        scene.images = images;

        for (img_items, 0..) |i_val, ii| {
            const i_obj = try jsonObject(i_val);
            var img = GltfImage{
                .name = try optName(allocator, i_obj),
            };
            errdefer img.deinit(allocator);
            if (i_obj.get("mimeType")) |mt| img.mime_type = try allocator.dupe(u8, try jsonString(mt));
            if (i_obj.get("uri")) |u| {
                const u_str = try jsonString(u);
                img.uri = try allocator.dupe(u8, u_str);
                if (std.mem.startsWith(u8, u_str, "data:")) {
                    img.data = try decodeBase64DataUri(allocator, u_str);
                }
            }
            if (i_obj.get("bufferView")) |bv_val| {
                const bv_idx = try jsonUsize(bv_val);
                if (bv_idx >= buffer_views.len) return error.InvalidGltf;
                img.buffer_view = bv_idx;
                const bv = try jsonObject(buffer_views[bv_idx]);
                const buf_idx: usize = if (bv.get("buffer")) |b| try jsonUsize(b) else 0;
                if (buf_idx >= resolved_buffers.items.len) return error.InvalidGltf;
                const off: usize = if (bv.get("byteOffset")) |o| try jsonUsize(o) else 0;
                const len = try jsonUsize(bv.get("byteLength") orelse return error.InvalidGltf);
                const end = std.math.add(usize, off, len) catch return error.InvalidGltf;
                const buf = resolved_buffers.items[buf_idx];
                if (end > buf.len) return error.InvalidGltf;
                const view_data = try allocator.dupe(u8, buf[off..end]);
                // An image must not define both `uri` and `bufferView`; if a malformed file does,
                // the bufferView payload wins and the data-URI payload decoded above is released.
                if (img.data) |old_data| allocator.free(old_data);
                img.data = view_data;
            }
            images[ii] = img;
        }
    }

    // 5. Textures
    if (root.get("textures")) |texs_val| {
        const tex_items = try jsonArray(texs_val);
        const textures = try allocator.alloc(GltfTexture, tex_items.len);
        @memset(textures, GltfTexture{});
        scene.textures = textures;

        for (tex_items, 0..) |t_val, ti| {
            const t_obj = try jsonObject(t_val);
            textures[ti] = .{
                .name = try optName(allocator, t_obj),
                .source = try textureSource(t_obj),
                .sampler = if (t_obj.get("sampler")) |s| try jsonUsize(s) else null,
            };
        }
    }

    // 6. Nodes
    if (root.get("nodes")) |nodes_val| {
        const node_items = try jsonArray(nodes_val);
        const nodes = try allocator.alloc(GltfNode, node_items.len);
        @memset(nodes, GltfNode{});
        scene.nodes = nodes;

        for (node_items, 0..) |n_val, ni| {
            const n_obj = try jsonObject(n_val);
            var node = GltfNode{
                .name = try optName(allocator, n_obj),
            };
            errdefer node.deinit(allocator);
            if (n_obj.get("mesh")) |m| node.mesh = try jsonUsize(m);
            if (n_obj.get("skin")) |s| node.skin = try jsonUsize(s);
            if (n_obj.get("extras")) |extras| {
                node.extras_json = try std.json.Stringify.valueAlloc(allocator, extras, .{});
            }
            if (n_obj.get("children")) |ch_val| {
                const ch_arr = try jsonArray(ch_val);
                const ch = try allocator.alloc(usize, ch_arr.len);
                errdefer allocator.free(ch);
                for (ch_arr, 0..) |c, ci| ch[ci] = try jsonUsize(c);
                node.children = ch;
            }
            if (n_obj.get("translation")) |t_val| {
                const t_arr = try jsonArray(t_val);
                if (t_arr.len != 3) return error.InvalidGltf;
                for (0..3) |k| node.translation[k] = try jsonFloat(t_arr[k]);
            }
            if (n_obj.get("rotation")) |r_val| {
                const r_arr = try jsonArray(r_val);
                if (r_arr.len != 4) return error.InvalidGltf;
                for (0..4) |k| node.rotation[k] = try jsonFloat(r_arr[k]);
            }
            if (n_obj.get("scale")) |s_val| {
                const s_arr = try jsonArray(s_val);
                if (s_arr.len != 3) return error.InvalidGltf;
                for (0..3) |k| node.scale[k] = try jsonFloat(s_arr[k]);
            }
            if (n_obj.get("matrix")) |m_val| {
                const m_arr = try jsonArray(m_val);
                if (m_arr.len != 16) return error.InvalidGltf;
                var mat: [16]f32 = undefined;
                for (0..16) |k| mat[k] = try jsonFloat(m_arr[k]);
                node.matrix = mat;
            }
            nodes[ni] = node;
        }
        // Validate node.children indices and detect cycles using iterative 3-color DFS.
        if (nodes.len > 0) {
            const visit_state = try allocator.alloc(u8, nodes.len);
            defer allocator.free(visit_state);
            @memset(visit_state, 0);

            const DfsFrame = struct { node: usize, child_pos: usize };
            var stack: std.ArrayList(DfsFrame) = .empty;
            defer stack.deinit(allocator);

            for (0..nodes.len) |start| {
                if (visit_state[start] != 0) continue;
                visit_state[start] = 1;
                try stack.append(allocator, .{ .node = start, .child_pos = 0 });

                while (stack.items.len > 0) {
                    const top = &stack.items[stack.items.len - 1];
                    const children = nodes[top.node].children;
                    if (top.child_pos < children.len) {
                        const child_idx = children[top.child_pos];
                        top.child_pos += 1;
                        if (child_idx >= nodes.len) return error.InvalidGltf;
                        if (visit_state[child_idx] == 1) return error.InvalidGltf;
                        if (visit_state[child_idx] == 0) {
                            visit_state[child_idx] = 1;
                            try stack.append(allocator, .{ .node = child_idx, .child_pos = 0 });
                        }
                    } else {
                        visit_state[top.node] = 2;
                        _ = stack.pop();
                    }
                }
            }
        }
    }

    // 7. Scenes
    if (root.get("scene")) |ds| scene.default_scene = try jsonUsize(ds);
    if (root.get("scenes")) |scenes_val| {
        const scene_items = try jsonArray(scenes_val);
        const scenes = try allocator.alloc(GltfSceneRoot, scene_items.len);
        @memset(scenes, GltfSceneRoot{});
        scene.scenes = scenes;

        for (scene_items, 0..) |s_val, si| {
            const s_obj = try jsonObject(s_val);
            var sr = GltfSceneRoot{
                .name = try optName(allocator, s_obj),
            };
            errdefer sr.deinit(allocator);
            if (s_obj.get("nodes")) |n_val| {
                const n_arr = try jsonArray(n_val);
                const nds = try allocator.alloc(usize, n_arr.len);
                errdefer allocator.free(nds);
                for (n_arr, 0..) |nv, ni| nds[ni] = try jsonUsize(nv);
                sr.nodes = nds;
            }
            scenes[si] = sr;
        }
    }

    // 8. Skins
    if (root.get("skins")) |skins_val| {
        const skin_items = try jsonArray(skins_val);
        const skins = try allocator.alloc(GltfSkin, skin_items.len);
        @memset(skins, GltfSkin{});
        scene.skins = skins;

        for (skin_items, 0..) |sk_val, ski| {
            const sk_obj = try jsonObject(sk_val);
            var skin = GltfSkin{
                .name = try optName(allocator, sk_obj),
            };
            errdefer skin.deinit(allocator);
            if (sk_obj.get("skeleton")) |s| skin.skeleton_root = try jsonUsize(s);
            if (sk_obj.get("joints")) |j_val| {
                const j_arr = try jsonArray(j_val);
                const jts = try allocator.alloc(usize, j_arr.len);
                errdefer allocator.free(jts);
                for (j_arr, 0..) |jv, ji| jts[ji] = try jsonUsize(jv);
                skin.joints = jts;
            }
            if (skin.skeleton_root) |sr| {
                if (sr >= scene.nodes.len) return error.InvalidGltf;
            }
            for (skin.joints) |joint| {
                if (joint >= scene.nodes.len) return error.InvalidGltf;
            }
            if (sk_obj.get("inverseBindMatrices")) |ibm_val| {
                const ibm_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers.items, try jsonUsize(ibm_val));
                if (!std.mem.eql(u8, ibm_view.type_str, "MAT4") or ibm_view.component_type != 5126) return error.InvalidGltf;
                if (ibm_view.count != skin.joints.len) return error.InvalidGltf;
                const mats = try allocator.alloc([16]f32, ibm_view.count);
                errdefer allocator.free(mats);
                for (0..ibm_view.count) |mi| {
                    const base = ibm_view.offset + mi * ibm_view.stride;
                    for (0..16) |k| {
                        mats[mi][k] = readF32(ibm_view.bytes, base + k * 4);
                    }
                }
                skin.inverse_bind_matrices = mats;
            }
            skins[ski] = skin;
        }
    }

    // 9. Animations
    if (root.get("animations")) |anims_val| {
        const anim_items = try jsonArray(anims_val);
        const anims = try allocator.alloc(GltfAnimation, anim_items.len);
        @memset(anims, GltfAnimation{});
        scene.animations = anims;

        for (anim_items, 0..) |a_val, ai| {
            const a_obj = try jsonObject(a_val);
            var anim = GltfAnimation{
                .name = try optName(allocator, a_obj),
            };
            errdefer anim.deinit(allocator);

            if (a_obj.get("samplers")) |s_val| {
                const s_items = try jsonArray(s_val);
                const samplers = try allocator.alloc(GltfAnimationSampler, s_items.len);
                var s_done: usize = 0;
                errdefer {
                    for (samplers[0..s_done]) |*sp| sp.deinit(allocator);
                    allocator.free(samplers);
                }
                for (s_items, 0..) |sp_val, si| {
                    const sp_obj = try jsonObject(sp_val);
                    const in_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers.items, try jsonUsize(sp_obj.get("input") orelse return error.InvalidGltf));
                    if (!std.mem.eql(u8, in_view.type_str, "SCALAR") or in_view.component_type != 5126) return error.InvalidGltf;

                    const out_view = try resolveAccessorView(scratch, accessors, buffer_views, resolved_buffers.items, try jsonUsize(sp_obj.get("output") orelse return error.InvalidGltf));
                    if (!std.mem.eql(u8, out_view.type_str, "VEC3") and !std.mem.eql(u8, out_view.type_str, "VEC4") and !std.mem.eql(u8, out_view.type_str, "SCALAR")) {
                        return error.InvalidGltf;
                    }
                    // Rotation and morph weight outputs may be quantized as (un)signed normalized bytes or shorts.
                    switch (out_view.component_type) {
                        5126, 5120, 5121, 5122, 5123 => {},
                        else => return error.InvalidGltf,
                    }
                    const out_comps = try componentCountForType(out_view.type_str);

                    const times = try allocator.alloc(f32, in_view.count);
                    errdefer allocator.free(times);
                    for (0..in_view.count) |ti| {
                        const t = readF32(in_view.bytes, in_view.offset + ti * in_view.stride);
                        if (!std.math.isFinite(t)) return error.InvalidGltf;
                        if (ti > 0 and t < times[ti - 1]) return error.InvalidGltf;
                        times[ti] = t;
                    }

                    const total_vals = std.math.mul(usize, out_view.count, out_comps) catch return error.InvalidGltf;
                    const vals = try allocator.alloc(f32, total_vals);
                    errdefer allocator.free(vals);
                    const csz = try componentByteSize(out_view.component_type);
                    for (0..out_view.count) |oi| {
                        const base = out_view.offset + oi * out_view.stride;
                        for (0..out_comps) |ci| {
                            vals[oi * out_comps + ci] = try readNormalizedComponentF32(out_view.bytes, base + ci * csz, out_view.component_type);
                        }
                    }

                    var interp: GltfAnimationInterpolation = .linear;
                    if (sp_obj.get("interpolation")) |iv| {
                        const iv_str = try jsonString(iv);
                        if (std.mem.eql(u8, iv_str, "STEP"))
                            interp = .step
                        else if (std.mem.eql(u8, iv_str, "CUBICSPLINE"))
                            interp = .cubicspline
                        else if (!std.mem.eql(u8, iv_str, "LINEAR"))
                            return error.InvalidGltf;
                    }
                    samplers[si] = .{
                        .input_times = times,
                        .output_values = vals,
                        .interpolation = interp,
                    };
                    s_done += 1;
                }
                anim.samplers = samplers;
            }

            if (a_obj.get("channels")) |c_val| {
                const c_items = try jsonArray(c_val);
                const channels = try allocator.alloc(GltfAnimationChannel, c_items.len);
                errdefer allocator.free(channels);
                for (c_items, 0..) |ch_val, ci| {
                    const ch_obj = try jsonObject(ch_val);
                    const sampler_idx = try jsonUsize(ch_obj.get("sampler") orelse return error.InvalidGltf);
                    if (sampler_idx >= anim.samplers.len) return error.InvalidGltf;
                    const target_obj = try jsonObject(ch_obj.get("target") orelse return error.InvalidGltf);
                    const target_node: ?usize = if (target_obj.get("node")) |nv| blk: {
                        const tn = try jsonUsize(nv);
                        if (tn >= scene.nodes.len) return error.InvalidGltf;
                        break :blk tn;
                    } else null;
                    const path_str = try jsonString(target_obj.get("path") orelse return error.InvalidGltf);
                    const path: GltfAnimationPath = if (std.mem.eql(u8, path_str, "translation"))
                        .translation
                    else if (std.mem.eql(u8, path_str, "rotation"))
                        .rotation
                    else if (std.mem.eql(u8, path_str, "scale"))
                        .scale
                    else if (std.mem.eql(u8, path_str, "weights"))
                        .weights
                    else
                        return error.InvalidGltf;

                    channels[ci] = .{
                        .sampler_index = sampler_idx,
                        .target_node = target_node,
                        .path = path,
                    };
                }
                anim.channels = channels;
            }

            anims[ai] = anim;
        }
    }

    return scene;
}

/// Loads the first mesh primitive from a glTF 2.0 JSON document (or GLB binary).
/// If `external_bin` is null, buffer 0 must be an embedded `;base64,` data URI or GLB BIN chunk.
pub fn loadGltfFromMemory(
    allocator: std.mem.Allocator,
    gltf_json: []const u8,
    external_bin: ?[]const u8,
) !MeshData {
    var scene = try loadGltfSceneInternal(allocator, gltf_json, null, external_bin, null);
    defer scene.deinit();
    if (scene.meshes.len == 0 or scene.meshes[0].primitives.len == 0) return error.InvalidGltf;
    return try scene.meshes[0].primitives[0].mesh_data.clone(allocator);
}

/// Generates a unit cube mesh centered at the origin with half-extent `h`.
pub fn createCubeMesh(allocator: std.mem.Allocator, h: f32) !MeshData {
    const verts = try allocator.dupe(Vertex3D, &.{
        // Front (+Z)
        .{ .x = -h, .y = -h, .z = h, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 1 },
        .{ .x = h, .y = -h, .z = h, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 1 },
        .{ .x = h, .y = h, .z = h, .nx = 0, .ny = 0, .nz = 1, .u = 1, .v = 0 },
        .{ .x = -h, .y = h, .z = h, .nx = 0, .ny = 0, .nz = 1, .u = 0, .v = 0 },
        // Back (-Z)
        .{ .x = h, .y = -h, .z = -h, .nx = 0, .ny = 0, .nz = -1, .u = 0, .v = 1 },
        .{ .x = -h, .y = -h, .z = -h, .nx = 0, .ny = 0, .nz = -1, .u = 1, .v = 1 },
        .{ .x = -h, .y = h, .z = -h, .nx = 0, .ny = 0, .nz = -1, .u = 1, .v = 0 },
        .{ .x = h, .y = h, .z = -h, .nx = 0, .ny = 0, .nz = -1, .u = 0, .v = 0 },
        // Top (+Y)
        .{ .x = -h, .y = h, .z = h, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 1 },
        .{ .x = h, .y = h, .z = h, .nx = 0, .ny = 1, .nz = 0, .u = 1, .v = 1 },
        .{ .x = h, .y = h, .z = -h, .nx = 0, .ny = 1, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -h, .y = h, .z = -h, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 },
        // Bottom (-Y)
        .{ .x = -h, .y = -h, .z = -h, .nx = 0, .ny = -1, .nz = 0, .u = 0, .v = 1 },
        .{ .x = h, .y = -h, .z = -h, .nx = 0, .ny = -1, .nz = 0, .u = 1, .v = 1 },
        .{ .x = h, .y = -h, .z = h, .nx = 0, .ny = -1, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -h, .y = -h, .z = h, .nx = 0, .ny = -1, .nz = 0, .u = 0, .v = 0 },
        // Right (+X)
        .{ .x = h, .y = -h, .z = h, .nx = 1, .ny = 0, .nz = 0, .u = 0, .v = 1 },
        .{ .x = h, .y = -h, .z = -h, .nx = 1, .ny = 0, .nz = 0, .u = 1, .v = 1 },
        .{ .x = h, .y = h, .z = -h, .nx = 1, .ny = 0, .nz = 0, .u = 1, .v = 0 },
        .{ .x = h, .y = h, .z = h, .nx = 1, .ny = 0, .nz = 0, .u = 0, .v = 0 },
        // Left (-X)
        .{ .x = -h, .y = -h, .z = -h, .nx = -1, .ny = 0, .nz = 0, .u = 0, .v = 1 },
        .{ .x = -h, .y = -h, .z = h, .nx = -1, .ny = 0, .nz = 0, .u = 1, .v = 1 },
        .{ .x = -h, .y = h, .z = h, .nx = -1, .ny = 0, .nz = 0, .u = 1, .v = 0 },
        .{ .x = -h, .y = h, .z = -h, .nx = -1, .ny = 0, .nz = 0, .u = 0, .v = 0 },
    });
    errdefer allocator.free(verts);

    const inds = try allocator.dupe(u32, &.{
        0,  1,  2,  0,  2,  3,
        4,  5,  6,  4,  6,  7,
        8,  9,  10, 8,  10, 11,
        12, 13, 14, 12, 14, 15,
        16, 17, 18, 16, 18, 19,
        20, 21, 22, 20, 22, 23,
    });
    const bounds = computeBounds(verts);
    return .{
        .allocator = allocator,
        .vertices = verts,
        .indices = inds,
        .bounds_center = bounds.center,
        .bounds_radius = bounds.radius,
    };
}

test "loadGltfSceneFromMemory parses normalTexture.scale, occlusionTexture.strength, and handles texCoord" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}, {}],
        \\  "materials": [
        \\    {
        \\      "name": "CustomFactors",
        \\      "pbrMetallicRoughness": {
        \\        "baseColorTexture": { "index": 0, "texCoord": 0 },
        \\        "metallicRoughnessTexture": { "index": 1, "texCoord": 1 }
        \\      },
        \\      "normalTexture": { "index": 0, "scale": 0.35, "texCoord": 2 },
        \\      "occlusionTexture": { "index": 1, "strength": 0.65 },
        \\      "emissiveTexture": { "index": 0 }
        \\    },
        \\    {
        \\      "name": "DefaultFactors",
        \\      "normalTexture": { "index": 0 },
        \\      "occlusionTexture": { "index": 1 }
        \\    }
        \\  ]
        \\}
    ;

    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();

    try std.testing.expectEqual(@as(usize, 2), sc.materials.len);
    const custom = sc.materials[0];
    try std.testing.expectEqual(@as(?usize, 0), custom.base_color_tex);
    try std.testing.expectEqual(@as(?usize, 1), custom.metallic_roughness_tex);
    try std.testing.expectEqual(@as(?usize, 0), custom.normal_tex);
    try std.testing.expectEqual(@as(?usize, 1), custom.occlusion_tex);
    try std.testing.expectEqual(@as(?usize, 0), custom.emissive_tex);
    try std.testing.expectApproxEqAbs(@as(f32, 0.35), custom.normal_scale, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.65), custom.occlusion_strength, 1e-6);

    const defaults = sc.materials[1];
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), defaults.normal_scale, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), defaults.occlusion_strength, 1e-6);
    try std.testing.expectEqual(@as(f32, 0), defaults.uv_offset[0]);
    try std.testing.expectEqual(@as(f32, 1), defaults.uv_scale[0]);
}

test "KHR_texture_transform is imported and absent materials stay identity" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}],
        \\  "materials": [{
        \\    "pbrMetallicRoughness": {
        \\      "baseColorTexture": {
        \\        "index": 0,
        \\        "extensions": { "KHR_texture_transform": { "offset": [0.25, 0.5], "scale": [2.0, 3.0], "rotation": 0.1 } }
        \\      }
        \\    }
        \\  }]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sc.materials[0].uv_offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), sc.materials[0].uv_scale[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), sc.materials[0].uv_rotation, 1e-6);
}

test "texCoord 1 is imported and TEXCOORD_1 is kept beside TEXCOORD_0" {
    const allocator = std.testing.allocator;
    var bin: [36 + 24 + 24]u8 = @splat(0);
    // Three positions, then TEXCOORD_0, then TEXCOORD_1 with distinct values.
    const uvs0 = [_]f32{ 0, 0, 1, 0, 0, 1 };
    const uvs1 = [_]f32{ 0.25, 0.5, 0.75, 0.5, 0.25, 1 };
    @memcpy(bin[36..][0..24], std.mem.sliceAsBytes(&uvs0));
    @memcpy(bin[60..][0..24], std.mem.sliceAsBytes(&uvs1));
    const encoded_len = std.base64.standard.Encoder.calcSize(bin.len);
    const encoded = try allocator.alloc(u8, encoded_len);
    defer allocator.free(encoded);
    _ = std.base64.standard.Encoder.encode(encoded, &bin);
    const json = try std.fmt.allocPrint(allocator,
        \\{{
        \\  "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "byteLength": 84, "uri": "data:application/octet-stream;base64,{s}" }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 24 }},
        \\    {{ "buffer": 0, "byteOffset": 60, "byteLength": 24 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2" }},
        \\    {{ "bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC2" }}
        \\  ],
        \\  "meshes": [{{ "primitives": [{{ "attributes": {{ "POSITION": 0, "TEXCOORD_0": 1, "TEXCOORD_1": 2 }} }}] }}],
        \\  "textures": [{{}}]
        \\  ,"materials": [{{
        \\    "pbrMetallicRoughness": {{
        \\      "baseColorTexture": {{
        \\        "index": 0,
        \\        "texCoord": 1,
        \\        "extensions": {{ "KHR_texture_transform": {{ "offset": [0.1, 0.2], "scale": [2.0, 3.0], "texCoord": 1 }} }}
        \\      }}
        \\    }}
        \\  }}]
        \\}}
    , .{encoded});
    defer allocator.free(json);
    var scene = try loadGltfSceneFromMemory(allocator, json, null);
    defer scene.deinit();
    try std.testing.expectEqual(@as(u32, 1), scene.materials[0].tex_coord);
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), scene.materials[0].uv_offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), scene.materials[0].uv_scale[0], 1e-6);
    const uv1 = scene.meshes[0].primitives[0].mesh_data.uv1 orelse return error.MissingUv1;
    try std.testing.expectApproxEqAbs(@as(f32, 0), scene.meshes[0].primitives[0].mesh_data.vertices[0].u, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), uv1[0][0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), uv1[0][1], 1e-6);
}

test "material extensions import and an unextended material keeps the previous factors" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}],
        \\  "materials": [
        \\    { "extensions": {
        \\        "KHR_materials_transmission": { "transmissionFactor": 0.4 },
        \\        "KHR_materials_ior": { "ior": 1.3 },
        \\        "KHR_materials_specular": { "specularFactor": 0.5, "specularTexture": { "index": 0 }, "specularColorFactor": [1, 0.2, 0.2], "specularColorTexture": { "index": 0 } },
        \\        "KHR_materials_anisotropy": { "anisotropyStrength": 0.25 }
        \\    } },
        \\    {}
        \\  ]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), sc.materials[0].transmission, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.3), sc.materials[0].ior, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), sc.materials[0].specular_factor, 1e-6);
    try std.testing.expectEqual(@as(?usize, 0), sc.materials[0].specular_tex);
    try std.testing.expectApproxEqAbs(@as(f32, 1), sc.materials[0].specular_color[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), sc.materials[0].specular_color[1], 1e-6);
    try std.testing.expectEqual(@as(?usize, 0), sc.materials[0].specular_color_tex);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), sc.materials[0].anisotropy, 1e-6);
    try std.testing.expectEqual(@as(f32, 0), sc.materials[1].transmission);
    try std.testing.expectEqual(@as(f32, 1), sc.materials[1].specular_factor);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[1].specular_tex);
    try std.testing.expectEqual([3]f32{ 1, 1, 1 }, sc.materials[1].specular_color);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[1].specular_color_tex);
    try std.testing.expectEqual(@as(f32, 0), sc.materials[0].thickness);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[0].transmission_tex);
    try std.testing.expectEqual(@as(f32, 0), sc.materials[0].anisotropy_rotation);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[0].anisotropy_tex);
    try std.testing.expectEqual(@as(f32, 0), sc.materials[1].thickness);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[1].transmission_tex);
    try std.testing.expectEqual(@as(f32, 0), sc.materials[1].anisotropy_rotation);
    try std.testing.expectEqual(@as(?usize, null), sc.materials[1].anisotropy_tex);
}

test "authored volume, transmission texture, anisotropy, and a non-base-color transform survive import" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}, {}, {}],
        \\  "materials": [
        \\    {
        \\      "pbrMetallicRoughness": {
        \\        "baseColorTexture": { "index": 0 },
        \\        "metallicRoughnessTexture": {
        \\          "index": 1,
        \\          "extensions": { "KHR_texture_transform": { "offset": [0.3, 0.4], "scale": [1.5, 2.5], "rotation": 0.2 } }
        \\        }
        \\      },
        \\      "extensions": {
        \\        "KHR_materials_transmission": { "transmissionFactor": 0.8, "transmissionTexture": { "index": 2 } },
        \\        "KHR_materials_volume": { "thicknessFactor": 1.25 },
        \\        "KHR_materials_anisotropy": { "anisotropyStrength": 0.5, "anisotropyRotation": 0.7, "anisotropyTexture": { "index": 2 } }
        \\      }
        \\    },
        \\    {}
        \\  ]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    const authored = sc.materials[0];
    try std.testing.expectApproxEqAbs(@as(f32, 1.25), authored.thickness, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), authored.transmission, 1e-6);
    try std.testing.expectEqual(@as(?usize, 2), authored.transmission_tex);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), authored.anisotropy, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), authored.anisotropy_rotation, 1e-6);
    try std.testing.expectEqual(@as(?usize, 2), authored.anisotropy_tex);
    try std.testing.expectEqual(@as(f32, 0), authored.uv_offset[0]);
    try std.testing.expectEqual(@as(f32, 1), authored.uv_scale[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 0.3), authored.metallic_roughness_uv.offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), authored.metallic_roughness_uv.offset[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 1.5), authored.metallic_roughness_uv.scale[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), authored.metallic_roughness_uv.scale[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), authored.metallic_roughness_uv.rotation, 1e-6);

    const defaults = sc.materials[1];
    try std.testing.expectEqual(@as(f32, 0), defaults.thickness);
    try std.testing.expectEqual(@as(f32, 0), defaults.transmission);
    try std.testing.expectEqual(@as(?usize, null), defaults.transmission_tex);
    try std.testing.expectEqual(@as(f32, 0), defaults.anisotropy);
    try std.testing.expectEqual(@as(f32, 0), defaults.anisotropy_rotation);
    try std.testing.expectEqual(@as(?usize, null), defaults.anisotropy_tex);
    try std.testing.expectEqual(@as(f32, 0), defaults.uv_offset[0]);
    try std.testing.expectEqual(@as(f32, 1), defaults.uv_scale[0]);
    try std.testing.expectEqual(@as(f32, 0), defaults.uv_rotation);
    try std.testing.expectEqual(@as(f32, 0), defaults.metallic_roughness_uv.offset[0]);
}

test "each sampled map keeps its own KHR_texture_transform" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [{}, {}, {}],
        \\  "materials": [{
        \\    "pbrMetallicRoughness": {
        \\      "baseColorTexture": {
        \\        "index": 0,
        \\        "extensions": { "KHR_texture_transform": { "offset": [0.1, 0.2], "scale": [2.0, 3.0], "rotation": 0.4 } }
        \\      },
        \\      "metallicRoughnessTexture": {
        \\        "index": 1,
        \\        "extensions": { "KHR_texture_transform": { "offset": [0.5, 0.6], "scale": [0.5, 0.25] } }
        \\      }
        \\    },
        \\    "extensions": {
        \\      "KHR_materials_transmission": {
        \\        "transmissionFactor": 1,
        \\        "transmissionTexture": {
        \\          "index": 2,
        \\          "texCoord": 1,
        \\          "extensions": { "KHR_texture_transform": { "offset": [0.7, 0.8], "rotation": 0.9 } }
        \\        }
        \\      }
        \\    }
        \\  }]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    const mat = sc.materials[0];
    try std.testing.expectApproxEqAbs(@as(f32, 0.1), mat.uv_offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.2), mat.uv_offset[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 2), mat.uv_scale[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.4), mat.uv_rotation, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mat.metallic_roughness_uv.offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.6), mat.metallic_roughness_uv.offset[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), mat.metallic_roughness_uv.scale[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), mat.metallic_roughness_uv.scale[1], 1e-6);
    try std.testing.expectEqual(@as(f32, 0), mat.metallic_roughness_uv.rotation);
    try std.testing.expectApproxEqAbs(@as(f32, 0.7), mat.transmission_uv.offset[0], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.8), mat.transmission_uv.offset[1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 0.9), mat.transmission_uv.rotation, 1e-6);
    try std.testing.expectEqual(@as(u32, 1), mat.transmission_uv.tex_coord);
    try std.testing.expectEqual(@as(u32, 0), mat.tex_coord);
}

test "third-party glTF extensions distinguish required from optional and keep node extras" {
    const extras_json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "extensionsUsed": [ "ZENGY_fictional_material" ],
        \\  "nodes": [{ "name": "Anchor", "extras": { "kind": "marker" } }]
        \\}
    ;
    const required_unknown =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "extensionsUsed": [ "ZENGY_fictional_material" ],
        \\  "extensionsRequired": [ "ZENGY_fictional_material" ],
        \\  "nodes": [{ "name": "Anchor", "extras": { "kind": "marker" } }]
        \\}
    ;

    var optional_scene = try loadGltfSceneFromMemory(std.testing.allocator, extras_json, null);
    defer optional_scene.deinit();
    try std.testing.expectEqual(@as(usize, 1), optional_scene.nodes.len);
    const extras = optional_scene.nodes[0].extras_json orelse return error.MissingPreservedExtras;
    try std.testing.expect(std.mem.indexOf(u8, extras, "marker") != null);

    try std.testing.expectError(error.UnsupportedGltfExtension, loadGltfSceneFromMemory(std.testing.allocator, required_unknown, null));

    var registry = GltfExtensionRegistry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.register("ZENGY_fictional_material");
    try std.testing.expect(registry.supports("ZENGY_fictional_material"));
    try std.testing.expect(!registry.supports("ZENGY_other_optional"));

    var registered = try loadGltfSceneFromMemoryWithRegistry(std.testing.allocator, required_unknown, null, &registry);
    defer registered.deinit();
    const registered_extras = registered.nodes[0].extras_json orelse return error.MissingPreservedExtras;
    try std.testing.expect(std.mem.indexOf(u8, registered_extras, "marker") != null);

    const optional_other =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "extensionsUsed": [ "ZENGY_other_optional" ],
        \\  "nodes": [{ "extras": { "kind": "kept" } }]
        \\}
    ;
    var ignored = try loadGltfSceneFromMemoryWithRegistry(std.testing.allocator, optional_other, null, &registry);
    defer ignored.deinit();
    const kept = ignored.nodes[0].extras_json orelse return error.MissingPreservedExtras;
    try std.testing.expect(std.mem.indexOf(u8, kept, "kept") != null);
}

test "loadGltfSceneFromMemory frees node and skin names when a later field is invalid" {
    // Each document allocates the object's `name` and then fails on a later field of the same object.
    const docs = [_][]const u8{
        \\{ "asset": { "version": "2.0" }, "textures": [{ "name": "tex", "source": -1 }] }
        ,
        \\{ "asset": { "version": "2.0" }, "nodes": [{ "name": "node", "mesh": "not-an-index" }] }
        ,
        \\{ "asset": { "version": "2.0" }, "nodes": [{}], "skins": [{ "name": "skin", "skeleton": -1 }] }
        ,
    };
    for (docs) |doc| {
        try std.testing.expectError(error.InvalidGltf, loadGltfSceneFromMemory(std.testing.allocator, doc, null));
    }
}

test "loadGltfSceneFromMemory does not leak image data when an image has both a data uri and a bufferView" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "byteLength": 3, "uri": "data:application/octet-stream;base64,AQID" }],
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 3 }],
        \\  "images": [{ "uri": "data:image/png;base64,BAUG", "bufferView": 0 }]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    try std.testing.expectEqualSlices(u8, &.{ 1, 2, 3 }, sc.images[0].data.?);
}

test "loadGltfSceneFromMemory applies sparse accessor substitutions" {
    // Buffer (little-endian f32 / u16):
    //   [0..36)  base POSITION: (0,0,0) (1,1,1) (2,2,2)
    //   [36..38) sparse index: 1 (u16)
    //   [38..40) padding
    //   [40..52) sparse value: (9,8,7)
    const allocator = std.testing.allocator;
    var bin: [52]u8 = @splat(0);
    for (0..3) |vi| for (0..3) |c| {
        std.mem.writeInt(u32, bin[(vi * 3 + c) * 4 ..][0..4], @bitCast(@as(f32, @floatFromInt(vi))), .little);
    };
    std.mem.writeInt(u16, bin[36..38], 1, .little);
    std.mem.writeInt(u32, bin[40..44], @bitCast(@as(f32, 9)), .little);
    std.mem.writeInt(u32, bin[44..48], @bitCast(@as(f32, 8)), .little);
    std.mem.writeInt(u32, bin[48..52], @bitCast(@as(f32, 7)), .little);

    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "byteLength": 52 }],
        \\  "bufferViews": [
        \\    { "buffer": 0, "byteOffset": 0, "byteLength": 36 },
        \\    { "buffer": 0, "byteOffset": 36, "byteLength": 2 },
        \\    { "buffer": 0, "byteOffset": 40, "byteLength": 12 }
        \\  ],
        \\  "accessors": [{
        \\    "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3",
        \\    "sparse": {
        \\      "count": 1,
        \\      "indices": { "bufferView": 1, "componentType": 5123 },
        \\      "values": { "bufferView": 2 }
        \\    }
        \\  }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        \\}
    ;
    var mesh = try loadGltfFromMemory(allocator, json, &bin);
    defer mesh.deinit();
    try std.testing.expectEqual(@as(usize, 3), mesh.vertices.len);
    try std.testing.expectEqual(@as(f32, 0), mesh.vertices[0].x);
    try std.testing.expectEqual(@as(f32, 9), mesh.vertices[1].x);
    try std.testing.expectEqual(@as(f32, 8), mesh.vertices[1].y);
    try std.testing.expectEqual(@as(f32, 7), mesh.vertices[1].z);
    try std.testing.expectEqual(@as(f32, 2), mesh.vertices[2].x);
}

test "sparse accessor without bufferView starts from zeros and rejects out-of-range indices" {
    const allocator = std.testing.allocator;
    var bin: [16]u8 = @splat(0);
    bin[0] = 2; // sparse index (u8) = 2
    std.mem.writeInt(u32, bin[4..8], @bitCast(@as(f32, 5)), .little);
    std.mem.writeInt(u32, bin[8..12], @bitCast(@as(f32, 6)), .little);
    std.mem.writeInt(u32, bin[12..16], @bitCast(@as(f32, 7)), .little);
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "buffers": [{ "byteLength": 16 }],
        \\  "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 1 }, { "buffer": 0, "byteOffset": 4, "byteLength": 12 }],
        \\  "accessors": [{
        \\    "componentType": 5126, "count": 3, "type": "VEC3",
        \\    "sparse": { "count": 1, "indices": { "bufferView": 0, "componentType": 5121 }, "values": { "bufferView": 1 } }
        \\  }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }]
        \\}
    ;
    var mesh = try loadGltfFromMemory(allocator, json, &bin);
    defer mesh.deinit();
    try std.testing.expectEqual(@as(f32, 0), mesh.vertices[0].x);
    try std.testing.expectEqual(@as(f32, 0), mesh.vertices[1].z);
    try std.testing.expectEqual(@as(f32, 5), mesh.vertices[2].x);
    try std.testing.expectEqual(@as(f32, 7), mesh.vertices[2].z);

    bin[0] = 3; // index == count
    try std.testing.expectError(error.InvalidGltf, loadGltfFromMemory(allocator, json, &bin));
}

test "a texture without a core source uses its KTX2 or DDS extension image" {
    const json =
        \\{
        \\  "asset": { "version": "2.0" },
        \\  "textures": [
        \\    { "source": 0, "extensions": { "MSFT_texture_dds": { "source": 1 } } },
        \\    { "extensions": { "MSFT_texture_dds": { "source": 1 } } },
        \\    { "extensions": { "KHR_texture_basisu": { "source": 2 } } },
        \\    { "extensions": {} }
        \\  ]
        \\}
    ;
    var sc = try loadGltfSceneFromMemory(std.testing.allocator, json, null);
    defer sc.deinit();
    for ([_]?usize{ 0, 1, 2, null }, sc.textures) |want, texture| try std.testing.expectEqual(want, texture.source);
}
