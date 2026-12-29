//! Agnostic PBR Materials, Lights, Sky/Atmosphere, & Post-Processing Contracts (`src/renderer/render_3d/pbr.zig`).
//!
//! Defines backend-neutral ECS components, resources, and `PbrBackendVTable`
//! so any GPU backend (e.g. `official.render.3d.gpu`) or headless mock can
//! implement PBR lighting, shadows, auto exposure, bloom, and tonemapping.

const std = @import("std");
const engine = @import("engine");
const materials = @import("materials.zig");
const shader_buffer = @import("shader_buffer.zig");

/// Generational handle to a `StandardMaterial` in `MaterialRegistry`.
pub const MaterialHandle = packed struct(u64) {
    index: u32,
    generation: u32,

    pub const default: MaterialHandle = .{ .index = 0, .generation = 1 };
    pub const invalid: MaterialHandle = .{ .index = 0, .generation = 0 };
};

/// Alpha blending mode for `StandardMaterial`.
pub const AlphaMode = enum {
    opaque_,
    mask,
    blend,
};

/// Physically-based metallic-roughness material (glTF 2.0 compatible).
/// Number of usable render layers. Masks are 24-bit so the GPU can carry them exactly in a float.
pub const LAYER_COUNT: u5 = 24;
/// Mask with every layer set; the default for lights, so existing scenes light everything as before.
pub const ALL_LAYERS: u32 = 0x00FF_FFFF;
/// Layer of a mesh without a `RenderLayers` component (bit 0).
pub const DEFAULT_LAYER: u32 = 1;

/// Layer membership of a mesh. A light affects a mesh only when their masks share a bit, and a mesh only casts
/// into a light's shadow maps under the same rule. Lights default to `ALL_LAYERS`, meshes to `DEFAULT_LAYER`.
/// Layers do not affect volumetric fog scattering, reflection probes or the sky.
pub const RenderLayers = struct {
    mask: u32 = DEFAULT_LAYER,
};

/// True when a light with layer mask `light` affects (and is shadowed by) a mesh with layer mask `mesh`.
pub fn layersOverlap(light: u32, mesh: u32) bool {
    return (light & mesh & ALL_LAYERS) != 0;
}

pub const StandardMaterial = struct {
    pub const is_standard_material = true;
    base_color: [4]f32 = .{ 1.0, 1.0, 1.0, 1.0 },
    emissive: [4]f32 = .{ 0.0, 0.0, 0.0, 1.0 },
    emissive_exposure_weight: f32 = 0.0,
    metallic: f32 = 0.0,
    roughness: f32 = 0.5,
    reflectance: f32 = 0.5,
    ao_strength: f32 = 1.0,
    normal_scale: f32 = 1.0,
    alpha_mode: AlphaMode = .opaque_,
    alpha_cutoff: f32 = 0.5,
    double_sided: bool = false,
    unlit: bool = false,
    /// Optional opaque texture asset IDs (`0` = none).
    base_color_tex: u64 = 0,
    normal_tex: u64 = 0,
    metallic_roughness_tex: u64 = 0,
    ao_tex: u64 = 0,
    emissive_tex: u64 = 0,
    /// 0 keeps the previous opaque result. Values above 0 mix toward the refracted background.
    transmission: f32 = 0,
    /// Index of refraction used when `transmission` is above 0. 1.5 is glass. A different IOR
    /// bends the transmitted sample, so the background lookup moves.
    ior: f32 = 1.5,
    /// 0 keeps the isotropic lobe and the ordinary environment reflection. The lit BRDF stretches
    /// roughness along the surface tangent, and the environment reflection bends with that frame,
    /// so rotating the tangent moves the highlight. Values are clamped to -1..1.
    anisotropy: f32 = 0,
    /// Scales the dielectric specular term. 1 keeps the previous result.
    specular_factor: f32 = 1,
    /// Optional `KHR_materials_specular.specularTexture`. The lit path multiplies the dielectric
    /// specular lobe by the texture alpha, which is where that extension stores the factor.
    /// RGB is not sampled. 0 means none, so old materials stay unchanged.
    specular_tex: u64 = 0,
    /// Parallax scale. 0 disables height and keeps the previous UVs.
    height_scale: f32 = 0,
    /// Optional height texture sampled by the lit path. 0 means none.
    height_tex: u64 = 0,
    /// `KHR_texture_transform` of the base-color map. Identity keeps the previous UVs.
    /// Other sampled maps use their own transform fields below.
    uv_offset: [2]f32 = .{ 0, 0 },
    uv_scale: [2]f32 = .{ 1, 1 },
    uv_rotation: f32 = 0,
    /// Texture coordinate set of the base-color map. Set 0 is `TEXCOORD_0`. Set 1 is `TEXCOORD_1`
    /// when the mesh uploaded that set; a missing set falls back to set 0. Other sets fall back to set 0.
    tex_coord: u32 = 0,
    /// Per-map `KHR_texture_transform` for the other sampled maps. Identity leaves that map on its mesh UV.
    metallic_roughness_uv: UvTransform = .{},
    normal_uv: UvTransform = .{},
    occlusion_uv: UvTransform = .{},
    emissive_uv: UvTransform = .{},
    specular_uv: UvTransform = .{},
    specular_color_uv: UvTransform = .{},
    height_uv: UvTransform = .{},
    transmission_uv: UvTransform = .{},
    anisotropy_uv: UvTransform = .{},
    /// Optical thickness of a transmissive surface. 0 keeps the previous transmission.
    /// A larger value tints the transmitted sample by `base_color` over that path length.
    thickness: f32 = 0,
    /// Dielectric specular tint. White keeps the previous highlight. The tint scales the
    /// specular lobe and leaves diffuse and emissive unchanged.
    specular_color: [3]f32 = .{ 1, 1, 1 },
    /// Optional `KHR_materials_specular.specularColorTexture`. The lit path multiplies the
    /// dielectric specular lobe by the sampled RGB. 0 means none.
    specular_color_tex: u64 = 0,
    /// Optional `KHR_materials_transmission.transmissionTexture`. The lit path multiplies
    /// `transmission` by the red channel. 0 means none, so a missing map keeps the factor-only result.
    transmission_tex: u64 = 0,
    /// Optional `KHR_materials_anisotropy.anisotropyTexture`. RG is the tangent-space direction
    /// and B scales `anisotropy`. 0 means none, so a missing map keeps the scalar strength.
    anisotropy_tex: u64 = 0,
    /// `KHR_materials_anisotropy.anisotropyRotation` in radians. 0 keeps the mesh tangent frame.
    anisotropy_rotation: f32 = 0,
    /// Parallax sample limit. Values below 1 use 1. The lit path stops at this many height samples.
    height_steps: u32 = 8,
};

/// One sampled map's `KHR_texture_transform`. Identity keeps the mesh UV.
pub const UvTransform = struct {
    offset: [2]f32 = .{ 0, 0 },
    scale: [2]f32 = .{ 1, 1 },
    rotation: f32 = 0,
    tex_coord: u32 = 0,

    /// Base-color transform stored in the legacy material fields.
    pub fn fromBase(material: StandardMaterial) UvTransform {
        return .{
            .offset = material.uv_offset,
            .scale = material.uv_scale,
            .rotation = material.uv_rotation,
            .tex_coord = material.tex_coord,
        };
    }
};

/// Applies `transform` to `uv`. Identity returns `uv` unchanged.
pub fn applyUvTransform(uv: [2]f32, transform: UvTransform) [2]f32 {
    const scaled = .{ uv[0] * transform.scale[0], uv[1] * transform.scale[1] };
    const c = @cos(transform.rotation);
    const s = @sin(transform.rotation);
    return .{
        c * scaled[0] - s * scaled[1] + transform.offset[0],
        s * scaled[0] + c * scaled[1] + transform.offset[1],
    };
}

/// Rotates a tangent frame by `rotation` radians. Zero leaves the mesh frame unchanged.
pub fn rotateAnisotropyFrame(tangent: [3]f32, bitangent: [3]f32, rotation: f32) struct { tangent: [3]f32, bitangent: [3]f32 } {
    if (rotation == 0) return .{ .tangent = tangent, .bitangent = bitangent };
    const c = @cos(rotation);
    const s = @sin(rotation);
    return .{
        .tangent = .{
            c * tangent[0] + s * bitangent[0],
            c * tangent[1] + s * bitangent[1],
            c * tangent[2] + s * bitangent[2],
        },
        .bitangent = .{
            c * bitangent[0] - s * tangent[0],
            c * bitangent[1] - s * tangent[1],
            c * bitangent[2] - s * tangent[2],
        },
    };
}

/// Transmission used by the lit path. A missing map (`mapped_red` null) keeps `factor`.
pub fn transmissionFromMap(factor: f32, mapped_red: ?f32) f32 {
    const base = std.math.clamp(factor, 0, 1);
    const red = mapped_red orelse return base;
    return base * std.math.clamp(red, 0, 1);
}

/// Point-light slots reserved in the atlas. The lit path uploads at most this many point lights.
pub const feature_point_slots: u32 = 256;
/// Spot-light slots reserved in the atlas. The lit path uploads at most this many spot lights.
pub const feature_spot_slots: u32 = 256;
/// Rectangular-light slots reserved in the atlas. The lit path uploads at most this many rect lights.
pub const feature_rect_slots: u32 = 64;
/// Total atlas slots: specular, height, decal, then every reserved point, spot, and rect slot,
/// then the specular-color, transmission, and anisotropy maps.
pub const feature_slot_count: u32 = 6 + feature_point_slots + feature_spot_slots + feature_rect_slots;
/// Atlas slot of the specular-color map. Point, spot, and rect slots keep their previous indices.
pub const feature_specular_color_slot: u32 = 3 + feature_point_slots + feature_spot_slots + feature_rect_slots;
/// Atlas slot of the transmission map. The lit path multiplies the transmission factor by red.
pub const feature_transmission_slot: u32 = feature_specular_color_slot + 1;
/// Atlas slot of the anisotropy map. RG is direction and B scales strength.
pub const feature_anisotropy_slot: u32 = feature_specular_color_slot + 2;
/// Kept for callers that still size the old six-layer array. The lit path now uses `feature_slot_count`.
pub const feature_layer_count: u32 = 6;

/// Atlas slot of point light `index`.
pub fn featurePointSlot(index: u32) u32 {
    return 3 + index;
}

/// Atlas slot of spot light `index`.
pub fn featureSpotSlot(index: u32) u32 {
    return 3 + feature_point_slots + index;
}

/// Atlas slot of rectangular light `index`.
pub fn featureRectSlot(index: u32) u32 {
    return 3 + feature_point_slots + feature_spot_slots + index;
}

/// True when a lit-path blit can sample this format as `texture_2d<f32>`.
pub fn featureMapSampleable(is_depth: bool, is_uint: bool) bool {
    return !is_depth and !is_uint;
}

/// Tile grid that holds `count` maps inside `max_dim`. `tile` shrinks until the grid fits.
pub const FeatureAtlasGrid = struct {
    /// Side of one map tile, in texels. One extra texel separates neighboring tiles.
    tile: u32,
    /// Tiles across the atlas.
    cols: u32,
    /// Tiles down the atlas.
    rows: u32,
    /// Atlas width in texels, `cols * (tile + 1)`.
    width: u32,
    /// Atlas height in texels, `rows * (tile + 1)`.
    height: u32,
};

/// Chooses a tile grid for `count` maps. `max_source` is the largest source side, and `max_dim` is the device limit.
pub fn featureAtlasGrid(count: u32, max_source: u32, max_dim: u32) FeatureAtlasGrid {
    const n = @max(count, 1);
    var cols: u32 = 1;
    while (cols * cols < n) cols += 1;
    const rows = (n + cols - 1) / cols;
    var tile = @max(max_source, 1);
    const limit = @max(max_dim, 1);
    while (tile > 1 and (cols * (tile + 1) > limit or rows * (tile + 1) > limit)) tile -= 1;
    return .{
        .tile = tile,
        .cols = cols,
        .rows = rows,
        .width = cols * (tile + 1),
        .height = rows * (tile + 1),
    };
}

/// Flags packed into the lit uniform. A zero component leaves that sample unused, so default
/// materials and lights keep the previous result even though the array binding is always present.
pub fn litFeatureFlags(material: StandardMaterial, spot_light_texture: u64, point_light_texture: u64) [4]f32 {
    return .{
        if (material.specular_tex != 0) 1 else 0,
        if (material.height_tex != 0 and material.height_scale != 0) 1 else 0,
        if (spot_light_texture != 0) 1 else 0,
        if (point_light_texture != 0) 1 else 0,
    };
}

/// Projects `point` onto the receiving face of an axis-aligned decal box.
/// The dominant axis of `normal` selects the face: X uses YZ, Y uses XZ, and Z uses XY.
/// The returned UV is in 0..1 across that face. A zero normal falls back to the XY face.
pub fn decalProjectUv(decal: Decal, point: [3]f32, normal: [3]f32) [2]f32 {
    const local = [3]f32{ point[0] - decal.center[0], point[1] - decal.center[1], point[2] - decal.center[2] };
    const ax = @abs(normal[0]);
    const ay = @abs(normal[1]);
    const az = @abs(normal[2]);
    const extent_u: f32, const extent_v: f32, const local_u: f32, const local_v: f32 = if (ax >= ay and ax >= az)
        .{ decal.half_extents[1], decal.half_extents[2], local[1], local[2] }
    else if (ay >= az)
        .{ decal.half_extents[0], decal.half_extents[2], local[0], local[2] }
    else
        .{ decal.half_extents[0], decal.half_extents[1], local[0], local[1] };
    return .{
        local_u / @max(extent_u * 2, 0.0001) + 0.5,
        local_v / @max(extent_v * 2, 0.0001) + 0.5,
    };
}

/// Projected decal. The lit path samples `texture` on the receiving face and multiplies by `color` RGB.
/// A point outside keeps the previous color.
pub const Decal = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    color: [4]f32 = .{ 1, 1, 1, 1 },
    texture: u64 = 0,
    /// Receiver layers this decal paints. The default paints every layer.
    layers: u32 = ALL_LAYERS,
};

/// 1 inside the decal box, 0 outside. Used by content that applies decals without a GPU.
pub fn decalWeight(decal: Decal, point: [3]f32) f32 {
    if (@abs(point[0] - decal.center[0]) > decal.half_extents[0]) return 0;
    if (@abs(point[1] - decal.center[1]) > decal.half_extents[1]) return 0;
    if (@abs(point[2] - decal.center[2]) > decal.half_extents[2]) return 0;
    return decal.color[3];
}

/// Like `decalWeight`, and 0 when `receiver_layers` shares no bit with the decal.
pub fn decalWeightOnLayers(decal: Decal, point: [3]f32, receiver_layers: u32) f32 {
    if ((decal.layers & receiver_layers) == 0) return 0;
    return decalWeight(decal, point);
}

const MaterialSlot = struct {
    generation: u32 = 1,
    alive: bool = false,
    dirty: bool = true,
    revision: u32 = 1,
    type_id: u64 = 0,
    typed_index: u32 = 0,
    typed_generation: u32 = 0,
    packed_uniforms: ?[]u8 = null,
    custom_resources: ?[]materials.CustomResourceBinding = null,
    mat: StandardMaterial = .{},
};

fn freeCustomResources(allocator: std.mem.Allocator, res: []materials.CustomResourceBinding) void {
    for (res) |r| {
        if (r.uniform_bytes.len > 0) allocator.free(r.uniform_bytes);
    }
    allocator.free(res);
}

/// Resource storing `StandardMaterial`, `ExtendedMaterial`, and custom typed materials
/// behind unified generational `MaterialHandle`s.
pub const MaterialRegistry = struct {
    allocator: std.mem.Allocator,
    slots: std.ArrayList(MaterialSlot) = .empty,
    typed: materials.MaterialRegistry,

    /// Initializes `MaterialRegistry` with a default material at `MaterialHandle.default` (index 0).
    pub fn init(allocator: std.mem.Allocator) !MaterialRegistry {
        var reg = MaterialRegistry{
            .allocator = allocator,
            .typed = materials.MaterialRegistry.init(allocator),
        };
        errdefer reg.typed.deinit();
        try reg.slots.append(allocator, .{ .generation = 1, .alive = true, .dirty = true, .mat = .{} });
        return reg;
    }

    pub fn deinit(self: *MaterialRegistry) void {
        for (self.slots.items) |*slot| {
            if (slot.packed_uniforms) |buf| self.allocator.free(buf);
            if (slot.custom_resources) |res| freeCustomResources(self.allocator, res);
        }
        self.slots.deinit(self.allocator);
        self.slots = .empty;
        self.typed.deinit();
    }

    /// Registers a new `StandardMaterial` and returns its generational handle.
    pub fn add(self: *MaterialRegistry, mat: StandardMaterial) !MaterialHandle {
        for (self.slots.items[1..], 1..) |*slot, i| {
            if (!slot.alive) {
                if (slot.generation == 0) slot.generation = 1;
                slot.alive = true;
                slot.dirty = true;
                slot.custom_resources = null;
                slot.mat = mat;
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        const idx: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{
            .generation = 1,
            .alive = true,
            .dirty = true,
            .mat = mat,
        });
        return .{ .index = idx, .generation = 1 };
    }

    /// Returns a const pointer to the material for `handle`, or `null` if stale/invalid.
    pub fn getConst(self: *const MaterialRegistry, handle: MaterialHandle) ?*const StandardMaterial {
        if (handle.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return &slot.mat;
    }

    /// Updates an existing material and marks it dirty for GPU upload.
    pub fn update(self: *MaterialRegistry, handle: MaterialHandle, mat: StandardMaterial) bool {
        if (handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return false;
        slot.mat = mat;
        slot.dirty = true;
        return true;
    }

    /// Removes a material (except slot 0 `MaterialHandle.default`) and bumps generation.
    pub fn remove(self: *MaterialRegistry, handle: MaterialHandle) bool {
        if (handle.index == 0 or handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return false;
        if (slot.type_id != 0) {
            _ = self.typed.removeById(slot.type_id, slot.typed_index, slot.typed_generation);
        }
        if (slot.packed_uniforms) |buf| {
            self.allocator.free(buf);
            slot.packed_uniforms = null;
        }
        if (slot.custom_resources) |res| {
            freeCustomResources(self.allocator, res);
            slot.custom_resources = null;
        }
        slot.type_id = 0;
        slot.typed_index = 0;
        slot.typed_generation = 0;
        slot.alive = false;
        slot.generation +%= 1;
        return true;
    }

    /// Registers a custom or `ExtendedMaterial` type and its explicit GPU contract.
    pub fn registerType(self: *MaterialRegistry, comptime T: type, mat_desc: materials.MaterialDescriptor) !void {
        return self.typed.registerType(T, mat_desc);
    }

    /// Registers a custom or `ExtendedMaterial` type owned by `owner_id`.
    pub fn registerTypeWithOwner(self: *MaterialRegistry, comptime T: type, mat_desc: materials.MaterialDescriptor, owner_id: u64) !void {
        return self.typed.registerWithOwner(T, mat_desc, owner_id);
    }

    /// Updates compiled shader WGSL sources for `T` and bumps its shader revision.
    pub fn updateShaderSources(self: *MaterialRegistry, comptime T: type, vs_wgsl: ?[]const u8, fs_wgsl: ?[]const u8) !bool {
        return self.typed.updateShaderSources(T, vs_wgsl, fs_wgsl);
    }

    /// Updates compiled WGSL sources and revisions for any registered material descriptor
    /// referencing `shader_id` across forward, shadow, prepass, or motion shader stages.
    pub fn updateShaderSourcesById(self: *MaterialRegistry, shader_id: u64, wgsl_source: []const u8, new_revision: u32) !usize {
        if (shader_id == 0) return 0;
        var updated: usize = 0;
        for (self.typed.types.items) |*known| {
            var matched = false;
            const alloc = self.typed.allocator;
            if (known.descriptor.shaders.vertex.id == shader_id) {
                const copy = try alloc.dupe(u8, wgsl_source);
                if (known.descriptor.compiled_vs_wgsl) |old| alloc.free(old);
                known.descriptor.compiled_vs_wgsl = copy;
                known.descriptor.shaders.vertex.revision = if (new_revision != 0) new_revision else known.descriptor.shaders.vertex.revision +% 1;
                matched = true;
            }
            if (known.descriptor.shaders.fragment.id == shader_id) {
                const copy = try alloc.dupe(u8, wgsl_source);
                if (known.descriptor.compiled_fs_wgsl) |old| alloc.free(old);
                known.descriptor.compiled_fs_wgsl = copy;
                known.descriptor.shaders.fragment.revision = if (new_revision != 0) new_revision else known.descriptor.shaders.fragment.revision +% 1;
                matched = true;
            }
            if (known.descriptor.shaders.shadow_vertex) |*sv| {
                if (sv.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_shadow_vs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_shadow_vs_wgsl = copy;
                    sv.revision = if (new_revision != 0) new_revision else sv.revision +% 1;
                    matched = true;
                }
            }
            if (known.descriptor.shaders.shadow_fragment) |*sf| {
                if (sf.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_shadow_fs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_shadow_fs_wgsl = copy;
                    sf.revision = if (new_revision != 0) new_revision else sf.revision +% 1;
                    matched = true;
                }
            }
            if (known.descriptor.shaders.prepass_vertex) |*pv| {
                if (pv.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_prepass_vs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_prepass_vs_wgsl = copy;
                    pv.revision = if (new_revision != 0) new_revision else pv.revision +% 1;
                    matched = true;
                }
            }
            if (known.descriptor.shaders.prepass_fragment) |*pf| {
                if (pf.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_prepass_fs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_prepass_fs_wgsl = copy;
                    pf.revision = if (new_revision != 0) new_revision else pf.revision +% 1;
                    matched = true;
                }
            }
            if (known.descriptor.shaders.motion_vertex) |*mv| {
                if (mv.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_motion_vs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_motion_vs_wgsl = copy;
                    mv.revision = if (new_revision != 0) new_revision else mv.revision +% 1;
                    matched = true;
                }
            }
            if (known.descriptor.shaders.motion_fragment) |*mf| {
                if (mf.id == shader_id) {
                    const copy = try alloc.dupe(u8, wgsl_source);
                    if (known.descriptor.compiled_motion_fs_wgsl) |old| alloc.free(old);
                    known.descriptor.compiled_motion_fs_wgsl = copy;
                    mf.revision = if (new_revision != 0) new_revision else mf.revision +% 1;
                    matched = true;
                }
            }
            if (matched) updated += 1;
        }
        return updated;
    }

    /// Unregisters a previously registered custom or `ExtendedMaterial` type.
    pub fn unregisterType(self: *MaterialRegistry, comptime T: type) bool {
        return self.typed.unregisterType(T);
    }

    /// Unregisters all material types owned by `owner_id` that have no live instances.
    pub fn unregisterByOwner(self: *MaterialRegistry, owner_id: u64) usize {
        return self.typed.unregisterByOwner(owner_id);
    }

    /// Adds a typed custom or `ExtendedMaterial` instance and returns a unified `MaterialHandle`.
    pub fn addTyped(self: *MaterialRegistry, comptime T: type, value: T) !MaterialHandle {
        if (T == StandardMaterial) return self.add(value);
        const th = try self.typed.add(T, value);
        errdefer _ = self.typed.remove(T, th);

        const desc = self.typed.descriptor(T).?;
        var packed_buf: ?[]u8 = null;
        errdefer if (packed_buf) |b| self.allocator.free(b);
        if (desc.uniform_layout) |ul| {
            const buf = try self.allocator.alloc(u8, ul.total_size);
            packed_buf = buf;
            if (@hasDecl(T, "is_extended_material") and T.is_extended_material) {
                try materials.packUniformBytes(@TypeOf(value.extension), value.extension, ul, buf);
            } else {
                try materials.packUniformBytes(T, value, ul, buf);
            }
        }

        const base_mat: StandardMaterial = if (@hasDecl(T, "is_extended_material") and T.is_extended_material)
            value.base
        else
            .{};

        const tid = std.hash.Wyhash.hash(0x4D4154455249414C, @typeName(T));
        for (self.slots.items[1..], 1..) |*slot, i| {
            if (!slot.alive) {
                if (slot.generation == 0) slot.generation = 1;
                slot.alive = true;
                slot.dirty = true;
                slot.revision +%= 1;
                slot.type_id = tid;
                slot.typed_index = th.index;
                slot.typed_generation = th.generation;
                slot.packed_uniforms = packed_buf;
                slot.custom_resources = null;
                slot.mat = base_mat;
                return .{ .index = @intCast(i), .generation = slot.generation };
            }
        }
        const idx: u32 = @intCast(self.slots.items.len);
        try self.slots.append(self.allocator, .{
            .generation = 1,
            .alive = true,
            .dirty = true,
            .revision = 1,
            .type_id = tid,
            .typed_index = th.index,
            .typed_generation = th.generation,
            .packed_uniforms = packed_buf,
            .mat = base_mat,
        });
        return .{ .index = idx, .generation = 1 };
    }

    /// Returns a const pointer to a typed custom or `ExtendedMaterial` instance.
    pub fn getTyped(self: *const MaterialRegistry, comptime T: type, handle: MaterialHandle) ?*const T {
        if (T == StandardMaterial) return self.getConst(handle);
        if (handle.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[handle.index];
        const tid = std.hash.Wyhash.hash(0x4D4154455249414C, @typeName(T));
        if (!slot.alive or slot.generation != handle.generation or slot.type_id != tid) return null;
        return self.typed.get(T, .{ .index = slot.typed_index, .generation = slot.typed_generation });
    }

    /// Updates a typed custom or `ExtendedMaterial` instance, repacking its uniform buffer.
    pub fn updateTyped(self: *MaterialRegistry, comptime T: type, handle: MaterialHandle, value: T) !bool {
        if (T == StandardMaterial) return self.update(handle, value);
        if (handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        const tid = std.hash.Wyhash.hash(0x4D4154455249414C, @typeName(T));
        if (!slot.alive or slot.generation != handle.generation or slot.type_id != tid) return false;
        if (!self.typed.update(T, .{ .index = slot.typed_index, .generation = slot.typed_generation }, value)) return false;
        if (self.typed.descriptor(T)) |desc| {
            if (desc.uniform_layout) |ul| {
                if (slot.packed_uniforms) |buf| {
                    if (@hasDecl(T, "is_extended_material") and T.is_extended_material) {
                        try materials.packUniformBytes(@TypeOf(value.extension), value.extension, ul, buf);
                    } else {
                        try materials.packUniformBytes(T, value, ul, buf);
                    }
                }
            }
        }
        if (@hasDecl(T, "is_extended_material") and T.is_extended_material) {
            slot.mat = value.base;
        }
        slot.dirty = true;
        slot.revision +%= 1;
        return true;
    }

    /// Returns the registered `type_id` for `handle` (`0` for `StandardMaterial`).
    pub fn getSlotTypeId(self: *const MaterialRegistry, handle: MaterialHandle) u64 {
        if (handle.index >= self.slots.items.len) return 0;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return 0;
        return slot.type_id;
    }

    /// Returns the current prepared revision number for `handle`.
    pub fn getSlotRevision(self: *const MaterialRegistry, handle: MaterialHandle) u32 {
        if (handle.index >= self.slots.items.len) return 0;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return 0;
        return slot.revision;
    }

    /// Returns the packed GPU uniform bytes for a custom/extended material slot, if any.
    pub fn getSlotPackedUniforms(self: *const MaterialRegistry, handle: MaterialHandle) ?[]const u8 {
        if (handle.index >= self.slots.items.len) return null;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return null;
        return slot.packed_uniforms;
    }

    /// Returns the `MaterialDescriptor` for a custom/extended material slot, if any.
    pub fn getSlotDescriptor(self: *const MaterialRegistry, handle: MaterialHandle) ?materials.MaterialDescriptor {
        const tid = self.getSlotTypeId(handle);
        if (tid == 0) return null;
        for (self.typed.types.items) |known| {
            if (known.type_id == tid) return known.descriptor;
        }
        return null;
    }

    /// Replaces the custom resource bindings owned by `handle`, freeing any previous bindings.
    pub fn setCustomResources(
        self: *MaterialRegistry,
        handle: MaterialHandle,
        resources: []const materials.CustomResourceBinding,
    ) !bool {
        if (handle.index >= self.slots.items.len) return false;
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return false;

        if (resources.len == 0) {
            if (slot.custom_resources) |old| {
                freeCustomResources(self.allocator, old);
                slot.custom_resources = null;
            }
            slot.dirty = true;
            slot.revision +%= 1;
            return true;
        }

        const copy = try self.allocator.alloc(materials.CustomResourceBinding, resources.len);
        var copied: usize = 0;
        errdefer {
            for (copy[0..copied]) |r| {
                if (r.uniform_bytes.len > 0) self.allocator.free(r.uniform_bytes);
            }
            self.allocator.free(copy);
        }
        for (resources, 0..) |r, i| {
            copy[i] = r;
            if (r.uniform_bytes.len > 0) {
                copy[i].uniform_bytes = try self.allocator.dupe(u8, r.uniform_bytes);
            }
            copied += 1;
        }

        if (slot.custom_resources) |old| {
            freeCustomResources(self.allocator, old);
        }
        slot.custom_resources = copy;
        slot.dirty = true;
        slot.revision +%= 1;
        return true;
    }

    /// Returns the custom resource bindings for `handle`, or an empty slice if none/invalid.
    pub fn getSlotCustomResources(self: *const MaterialRegistry, handle: MaterialHandle) []const materials.CustomResourceBinding {
        if (handle.index >= self.slots.items.len) return &.{};
        const slot = &self.slots.items[handle.index];
        if (!slot.alive or slot.generation != handle.generation) return &.{};
        return slot.custom_resources orelse &.{};
    }
};

/// Exponential directional shadow cascade configuration.
pub const CascadeShadowConfig = struct {
    cascade_count: u8 = 4,
    minimum_distance: f32 = 0.1,
    maximum_distance: f32 = 120.0,
    first_cascade_far_bound: f32 = 10.0,
    overlap_proportion: f32 = 0.18,
};

/// Computes up to 4 exponentially spaced far distances for directional shadow cascades.
pub fn calculateCascadeBounds(cfg: CascadeShadowConfig) [4]f32 {
    var bounds = [4]f32{ cfg.maximum_distance, cfg.maximum_distance, cfg.maximum_distance, cfg.maximum_distance };
    const count = std.math.clamp(cfg.cascade_count, 1, 4);
    if (count == 1) return bounds;
    const near_b = @max(cfg.first_cascade_far_bound, 0.5);
    const far_b = @max(cfg.maximum_distance, near_b + 1.0);
    const base = std.math.pow(f32, far_b / near_b, 1.0 / @as(f32, @floatFromInt(count - 1)));
    for (0..count) |i| {
        bounds[i] = near_b * std.math.pow(f32, base, @as(f32, @floatFromInt(i)));
    }
    return bounds;
}

/// Directional light component (sun/moon). Direction is derived from `Transform3D` forward (`-Z` rotated) or explicit `direction`.
pub const DirectionalLight = struct {
    color: [3]f32 = .{ 1.0, 0.98, 0.94 },
    illuminance_lux: f32 = 10_000.0,
    direction: [3]f32 = .{ -0.4, -0.8, -0.45 },
    shadows_enabled: bool = true,
    shadow_depth_bias: f32 = 0.005,
    /// Receiver normal offset strength: `shadow_normal_bias * 50` shadow texels at grazing angles (needs
    /// `ShadowQuality.normal_offset`). 0.05 removes acne at zero depth bias in the acne study scenarios.
    shadow_normal_bias: f32 = 0.05,
    /// Layers this light affects (see `RenderLayers`).
    layers: u32 = ALL_LAYERS,
    pcss_enabled: bool = false,
    /// Tangent of the light's apparent half-size for blocker-search PCSS (`ShadowQuality.pcss`); larger values give
    /// wider penumbrae. 0.03 is a soft, readable default; the real sun is about 0.005.
    pcss_light_size: f32 = 0.03,
    cascade_count: u8 = 4,
    cascades: CascadeShadowConfig = .{},
};

/// Omnidirectional point light component (intensity in lumens).
pub const PointLight = struct {
    color: [3]f32 = .{ 1.0, 1.0, 1.0 },
    intensity_lumens: f32 = 800.0,
    range: f32 = 20.0,
    radius: f32 = 0.05,
    shadows_enabled: bool = false,
    shadow_depth_bias: f32 = 0.02,
    /// Layers this light affects (see `RenderLayers`).
    layers: u32 = ALL_LAYERS,
    /// Scale of the specular lobe: 1 is a normal light, 0 makes it diffuse-only (indirect bounce lights).
    specular_scale: f32 = 1.0,
    /// Optional light texture. 0 keeps the previous untextured light.
    light_texture: u64 = 0,
};

/// Gain applied to a light. A missing texture returns 1 so old lights stay unchanged.
pub fn lightTextureGain(light_texture: u64, sampled: f32) f32 {
    if (light_texture == 0) return 1;
    return std.math.clamp(sampled, 0, 1);
}

/// Scales one dielectric specular sample by `specular_factor`, `specular_color`, and the
/// specular-map alpha. Factor 1, white tint, and map alpha 1 leave `specular` unchanged.
/// Diffuse and emissive are not inputs: those stay outside this lobe.
pub fn scaleDielectricSpecular(specular: [3]f32, material: StandardMaterial, map_alpha: f32) [3]f32 {
    const factor = material.specular_factor * std.math.clamp(map_alpha, 0, 1);
    return .{
        specular[0] * factor * material.specular_color[0],
        specular[1] * factor * material.specular_color[1],
        specular[2] * factor * material.specular_color[2],
    };
}

/// Multiplies a dielectric specular sample by a specular-color texture. White leaves `specular` unchanged.
pub fn scaleSpecularColorMap(specular: [3]f32, mapped: [3]f32) [3]f32 {
    return .{ specular[0] * mapped[0], specular[1] * mapped[1], specular[2] * mapped[2] };
}

/// Width and height multiplier of the transmission scene-color capture. The presented view
/// occupies the center of that capture, so a refracted sample can look past the screen edge.
pub const transmission_capture_expand: u32 = 2;

/// Maps a presented-screen UV into the expanded transmission capture.
/// Expand 1 leaves `screen_uv` unchanged. A UV outside the presented screen stays inside the capture
/// while it remains within the expanded margin.
pub fn transmissionCaptureUv(screen_uv: [2]f32, expand: f32) [2]f32 {
    const scale = @max(expand, 1);
    return .{
        (screen_uv[0] - 0.5) / scale + 0.5,
        (screen_uv[1] - 0.5) / scale + 0.5,
    };
}

/// Applies the optional surface terms. Default material values return `color` unchanged.
/// Specular factor and tint are not applied here: they scale the dielectric specular lobe
/// through `scaleDielectricSpecular`. Anisotropy changes the specular lobe in `anisotropicSpecular`.
/// `transmitted` is the already sampled background. IOR selects that sample through `transmissionUv`.
pub fn applySurfaceExtension(color: [3]f32, material: StandardMaterial, transmitted: [3]f32) [3]f32 {
    var shaded = color;
    if (material.transmission > 0) {
        const t = std.math.clamp(material.transmission, 0, 1);
        var through = transmitted;
        if (material.thickness > 0) {
            const path = std.math.clamp(material.thickness, 0, 8);
            through = .{
                transmitted[0] * std.math.pow(f32, std.math.clamp(material.base_color[0], 0, 1), path),
                transmitted[1] * std.math.pow(f32, std.math.clamp(material.base_color[1], 0, 1), path),
                transmitted[2] * std.math.pow(f32, std.math.clamp(material.base_color[2], 0, 1), path),
            };
        }
        shaded = .{
            shaded[0] * (1 - t) + through[0] * t,
            shaded[1] * (1 - t) + through[1] * t,
            shaded[2] * (1 - t) + through[2] * t,
        };
    }
    return shaded;
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

fn normalize3(v: [3]f32) [3]f32 {
    const len = @sqrt(@max(dot3(v, v), 1e-12));
    return .{ v[0] / len, v[1] / len, v[2] / len };
}

/// Specular GGX term for one light. Anisotropy 0 matches the isotropic lobe.
/// A non-zero value stretches the lobe along `tangent`, so a rotated tangent changes the highlight.
/// The lit pass rotates that frame by `anisotropy_rotation` and, when an anisotropy map is bound,
/// by the map direction, then bends the environment reflection with the same frame.
pub fn anisotropicSpecular(normal: [3]f32, tangent: [3]f32, bitangent: [3]f32, view: [3]f32, light: [3]f32, roughness: f32, anisotropy: f32) f32 {
    const n = normalize3(normal);
    const v = normalize3(view);
    const l = normalize3(light);
    const h = normalize3(.{ v[0] + l[0], v[1] + l[1], v[2] + l[2] });
    const ndoth = @max(dot3(n, h), 0);
    const r = std.math.clamp(roughness, 0.045, 1);
    const aniso = std.math.clamp(anisotropy, -1, 1);
    if (aniso == 0) {
        const a = r * r;
        const one_minus = 1.0 - ndoth * ndoth;
        const denom = one_minus + (ndoth * a) * (ndoth * a);
        const k = a / @max(denom, 1e-12);
        return @min((k * k) / std.math.pi, 1e6);
    }
    const t = normalize3(tangent);
    const b = normalize3(bitangent);
    const alpha = r * r;
    const at = @max(alpha * (1.0 + aniso), 0.001);
    const ab = @max(alpha * (1.0 - aniso), 0.001);
    const tdh = dot3(t, h) / at;
    const bdh = dot3(b, h) / ab;
    const denom = tdh * tdh + bdh * bdh + ndoth * ndoth;
    return @min(1.0 / @max(std.math.pi * at * ab * denom * denom, 1e-12), 1e6);
}

/// Refracts the view ray with `ior` and offsets `screen_uv` by the tangent-plane bend.
/// IOR 1 leaves the sample on the unrefracted pixel. A higher IOR moves the sample.
pub fn transmissionUv(screen_uv: [2]f32, normal: [3]f32, tangent: [3]f32, bitangent: [3]f32, view: [3]f32, ior: f32) [2]f32 {
    const n = normalize3(normal);
    const v = normalize3(view);
    const incident = [3]f32{ -v[0], -v[1], -v[2] };
    const eta = 1.0 / @max(ior, 1.0);
    const cosi = std.math.clamp(-dot3(incident, n), -1, 1);
    const k = 1.0 - eta * eta * (1.0 - cosi * cosi);
    var refr = incident;
    if (k >= 0) {
        const scale = eta * cosi - @sqrt(k);
        refr = normalize3(.{
            eta * incident[0] + scale * n[0],
            eta * incident[1] + scale * n[1],
            eta * incident[2] + scale * n[2],
        });
    }
    const t = normalize3(tangent);
    const b = normalize3(bitangent);
    const bend = (@max(ior, 1.0) - 1.0) * 0.12;
    return .{
        screen_uv[0] + dot3(refr, t) * bend,
        screen_uv[1] + dot3(refr, b) * bend,
    };
}

/// Offsets `uv` by a sampled height. Scale 0 or a missing sample leaves `uv` unchanged.
pub fn parallaxUv(uv: [2]f32, height_sample: f32, height_scale: f32, view_xy: [2]f32) [2]f32 {
    return parallaxUvSteps(uv, height_sample, height_scale, view_xy, 8);
}

/// Offsets `uv` by `(height_sample - 0.5) * height_scale`, reached in at most `steps` layers.
/// A raised sample still moves the UV. A smaller step budget stops on a coarser layer.
/// `steps` below 1 is treated as 1. Scale 0 leaves `uv` unchanged.
pub fn parallaxUvSteps(uv: [2]f32, height_sample: f32, height_scale: f32, view_xy: [2]f32, steps: u32) [2]f32 {
    if (height_scale == 0) return uv;
    const limit = @max(steps, 1);
    const target = @abs(std.math.clamp(height_sample, 0, 1) - 0.5);
    if (target == 0) return uv;
    const layer = 1.0 / @as(f32, @floatFromInt(limit));
    const sign: f32 = if (height_sample >= 0.5) 1 else -1;
    var covered: f32 = 0;
    var current = uv;
    var i: u32 = 0;
    while (i < limit and covered < target) : (i += 1) {
        current[0] -= view_xy[0] * height_scale * layer * sign;
        current[1] -= view_xy[1] * height_scale * layer * sign;
        covered += layer;
    }
    return current;
}

/// Blends `color` toward the decal when `point` is inside it. A point outside keeps `color`.
pub fn applyDecal(color: [4]f32, decal: Decal, point: [3]f32) [4]f32 {
    const weight = decalWeight(decal, point);
    if (weight <= 0) return color;
    return .{
        color[0] * (1 - weight) + decal.color[0] * weight,
        color[1] * (1 - weight) + decal.color[1] * weight,
        color[2] * (1 - weight) + decal.color[2] * weight,
        color[3],
    };
}

/// Cone spotlight component (intensity in lumens, angles in radians).
pub const SpotLight = struct {
    color: [3]f32 = .{ 1.0, 1.0, 1.0 },
    intensity_lumens: f32 = 1200.0,
    range: f32 = 25.0,
    direction: [3]f32 = .{ 0.0, -1.0, 0.0 },
    inner_angle_rad: f32 = 0.35,
    outer_angle_rad: f32 = 0.65,
    /// Physical size of the light source in metres; sets the penumbra width with `ShadowQuality.pcss`.
    radius: f32 = 0.05,
    shadows_enabled: bool = false,
    shadow_depth_bias: f32 = 0.02,
    /// Layers this light affects (see `RenderLayers`).
    layers: u32 = ALL_LAYERS,
    /// Optional light texture. 0 keeps the previous untextured light.
    light_texture: u64 = 0,
};

/// Rectangular area light component (intensity in lumens).
pub const RectLight = struct {
    color: [3]f32 = .{ 1.0, 1.0, 1.0 },
    intensity_lumens: f32 = 1500.0,
    width: f32 = 2.0,
    height: f32 = 1.0,
    range: f32 = 20.0,
    two_sided: bool = false,
    /// Layers this light affects (see `RenderLayers`).
    layers: u32 = ALL_LAYERS,
    /// Optional light texture. 0 keeps the previous untextured light.
    light_texture: u64 = 0,
};

/// Global ambient light resource (or hemisphere fallback when sky ambient is disabled).
pub const AmbientLight = struct {
    color: [3]f32 = .{ 0.85, 0.90, 1.0 },
    brightness: f32 = 0.18,
};

/// Skybox rendering mode.
pub const SkyboxKind = enum {
    procedural,
    /// CPU-integrated Rayleigh, Mie, and ozone sky, shared by the visible sky and IBL.
    physical,
    solid_color,
    hdri,
};

/// Sun disc rendering quality in procedural sky mode.
pub const SunDisk = enum {
    none,
    simple,
    high_quality,
};

/// Scene sky & atmospheric scattering resource.
pub const SkyEnvironment = struct {
    kind: SkyboxKind = .procedural,
    sun_disk: SunDisk = .high_quality,
    sun_size: f32 = 0.035,
    atmosphere_thickness: f32 = 1.0,
    rayleigh_scale: f32 = 1.0,
    mie_scale: f32 = 1.0,
    /// Ozone absorption multiplier for physical atmosphere skies.
    ozone_scale: f32 = 1.0,
    /// Observer altitude above the reference sea-level planet surface, in metres.
    observer_altitude_m: f32 = 2_000.0,
    sky_tint: [3]f32 = .{ 0.08, 0.24, 0.62 },
    horizon_tint: [3]f32 = .{ 0.38, 0.52, 0.72 },
    ground_albedo: [3]f32 = .{ 0.06, 0.06, 0.07 },
    solid_color: [3]f32 = .{ 0.07, 0.09, 0.13 },
    hdri_texture: u64 = 0,
    hdri_pixels: ?[]const [4]f32 = null,
    hdri_width: u32 = 0,
    hdri_height: u32 = 0,
    hdri_exposure_ev: f32 = 0.0,
    hdri_rotation_rad: f32 = 0.0,
    /// Angular radius of an HDRI sun aligned with the directional light. Zero preserves the source.
    hdri_sun_radius_rad: f32 = 0.0,
};

/// Volumetric froxel fog configuration.
pub const VolumetricFogConfig = struct {
    enabled: bool = false,
    anisotropy: f32 = 0.6,
    scattering: f32 = 0.04,
    max_distance: f32 = 80.0,
    /// Ray-march budget per pixel, clamped to 8..128 by the backend.
    raymarch_steps: u32 = 64,
    froxel_enabled: bool = false,
    froxel_pixel_size: u32 = 12,
    froxel_slices: u32 = 32,
    /// Treat scattering as a single-scattering albedo fraction of extinction.
    physical_scattering: bool = false,
    /// Ray-march at half resolution and upsample depth-aware (about 4x fewer marched pixels).
    /// Off by default: full resolution keeps thin shafts sharp; opt in on GPUs where the cost matters.
    half_resolution: bool = false,
    /// Accumulate the scatter over frames: the ray-march jitter changes every frame and the previous result is
    /// reprojected, clamped to the current neighbourhood and blended. Smooths the sampling noise of 64 steps.
    /// Off by default; history is dropped on resize, camera cuts and when the effect is toggled.
    temporal: bool = false,
    /// Weight of the current frame in the temporal blend (0.05 = smooth and laggy, 1.0 = no history).
    temporal_blend: f32 = 0.1,
};

/// Exponential/height distance fog resource.
pub const FogSettings = struct {
    enabled: bool = false,
    color: [3]f32 = .{ 0.72, 0.77, 0.84 },
    density: f32 = 0.015,
    start_distance: f32 = 10.0,
    height_falloff: f32 = 0.0,
    volumetric: VolumetricFogConfig = .{},
};

/// Opt-in physical camera model; scale converts one existing scene RGB luminance
/// unit to cd/m². It does not recalibrate light emitters or the GI transport.
pub const PhysicalExposureSettings = struct {
    enabled: bool = false,
    luminance_scale: f32 = 1.0,
    /// Internal scene buffer gain in stops; zero leaves storage unchanged.
    pre_exposure_stops: f32 = 0.0,
    /// Optional bounded spatial metering after global exposure; 0 disables it.
    local_exposure_strength: f32 = 0.0,
    local_exposure_radius: f32 = 0.05,
    local_exposure_max_stops: f32 = 1.0,
    aperture: f32 = 4.0,
    shutter_seconds: f32 = 1.0 / 60.0,
    iso: f32 = 100.0,
    min_ev100: f32 = -6.0,
    max_ev100: f32 = 20.0,

    pub fn scaleLog2(self: PhysicalExposureSettings) f32 {
        const scale = if (std.math.isFinite(self.luminance_scale)) std.math.clamp(self.luminance_scale, 1e-6, 1e6) else 1.0;
        return @log2(scale);
    }

    pub fn manualEv100(self: PhysicalExposureSettings) f32 {
        const aperture = if (std.math.isFinite(self.aperture)) std.math.clamp(self.aperture, 0.5, 64.0) else 4.0;
        const shutter = if (std.math.isFinite(self.shutter_seconds)) std.math.clamp(self.shutter_seconds, 1e-6, 60.0) else 1.0 / 60.0;
        const iso = if (std.math.isFinite(self.iso)) std.math.clamp(self.iso, 1.0, 204800.0) else 100.0;
        return @log2(aperture * aperture / shutter * 100.0 / iso);
    }
};

/// Histogram-based automatic camera exposure settings.
pub const AutoExposureSettings = struct {
    physical: PhysicalExposureSettings = .{},
    history_epoch: u64 = 0,
    enabled: bool = false,
    min_ev100: f32 = -4.0,
    max_ev100: f32 = 8.0,
    low_percent: f32 = 0.10,
    high_percent: f32 = 0.90,
    /// Adaptation speed (stops/s in hybrid mode, 1/s in legacy mode) while exposure gain rises (moving into the
    /// dark). Human eyes adapt to darkness slowly, so this is the smaller default.
    speed_brighten: f32 = 1.0,
    /// Adaptation speed (stops/s in hybrid mode, 1/s in legacy mode) while exposure gain falls (moving into light).
    speed_darken: f32 = 3.0,
    compensation_ev: f32 = 0.0,
    metering_mask_tex: u64 = 0,
    /// One sample per stride x stride pixels; 1 restores full-resolution metering.
    metering_stride: u32 = 4,
    histogram_min_log2: f32 = -12.0,
    histogram_max_log2: f32 = 12.0,
    /// 0 = uniform histogram; 1 = strong center weighting.
    metering_center_weight: f32 = 0.0,
    /// 0 preserves exponential adaptation (rates in 1/s). Positive values use stops/s.
    hybrid_transition_stops: f32 = 0.0,
    /// Set for a single frame on a camera cut; do not leave enabled every frame.
    reset_history: bool = false,
};

/// HDR bloom settings.
pub const BloomSettings = struct {
    enabled: bool = true,
    intensity: f32 = 0.3,
    threshold: f32 = 1.0,
    scatter: f32 = 0.7,
    tint: [3]f32 = .{ 1.0, 1.0, 1.0 },
};

/// Motion blur integrated along the renderer's motion vectors.
pub const MotionBlurSettings = struct {
    enabled: bool = false,
    /// Exposure interval in degrees, clamped to 0..360 by the renderer.
    shutter_angle: f32 = 180.0,
    /// Maximum blur radius in output pixels.
    max_radius_pixels: f32 = 24.0,
    /// Number of integration taps, clamped to 4..16.
    sample_count: u32 = 8,
};

/// Depth-of-field gather settings. Focus distance and focal length use metres and millimetres respectively.
pub const DepthOfFieldSettings = struct {
    enabled: bool = false,
    focus_distance_m: f32 = 8.0,
    focal_length_mm: f32 = 50.0,
    f_stop: f32 = 2.8,
    sensor_width_mm: f32 = 36.0,
    max_radius_pixels: f32 = 12.0,
    sample_count: u32 = 12,
};

/// Tonemapping curve applied during HDR -> SDR composite.
pub const TonemapMode = enum {
    none,
    neutral,
    aces,
    agx,
    pbr_neutral,
};

/// AgX creative grade look.
pub const TonemapLook = enum {
    base,
    punchy,
};

/// Color grading adjustments applied post-tonemap/composite.
pub const ColorAdjustments = struct {
    exposure_ev: f32 = 0.0,
    contrast: f32 = 1.0,
    saturation: f32 = 1.0,
    filter_tint: [3]f32 = .{ 1.0, 1.0, 1.0 },
};

/// Screen-edge vignette settings.
pub const VignetteSettings = struct {
    enabled: bool = false,
    intensity: f32 = 0.35,
    smoothness: f32 = 0.45,
    color: [3]f32 = .{ 0.0, 0.0, 0.0 },
};

/// Screen-space ambient occlusion settings.
pub const SsaoSettings = struct {
    /// Horizon-direction AO alternative to legacy hemisphere sampling.
    horizon_based: bool = false,
    enabled: bool = false,
    radius: f32 = 0.5,
    intensity: f32 = 1.0,
    bias: f32 = 0.025,
    /// View-space distance at which ambient occlusion starts fading out.
    fade_start: f32 = 60.0,
    /// View-space distance at which ambient occlusion is fully faded out.
    fade_end: f32 = 120.0,
};

/// Screen-space ray-marched contact shadow settings.
pub const ContactShadowSettings = struct {
    enabled: bool = false,
    length: f32 = 0.45,
    thickness: f32 = 0.12,
    opacity: f32 = 0.85,
    sample_count: u32 = 12,
    distance_fade: f32 = 35.0,
};

/// Local box-projected reflection & irradiance probe component.
pub const ReflectionProbe = struct {
    environment_texture: u64 = 0,
    environment_mips: u32 = 1,
    half_extents: [3]f32 = .{ 6.0, 4.0, 6.0 },
    blend_distance: f32 = 1.5,
    intensity: f32 = 1.0,
    box_projection: bool = true,
    sky_tint: [3]f32 = .{ 0.25, 0.28, 0.34 },
    ground_tint: [3]f32 = .{ 0.12, 0.11, 0.10 },
    /// Scale of the probe's diffuse irradiance (reflections are not scaled). A sealed room wants almost no diffuse
    /// ambient, so the outside sky cannot light it, but still wants visible reflections of its dim interior.
    diffuse_scale: f32 = 1.0,
};

/// Extracted reflection probe snapshot for backend submission.
pub const ExtractedReflectionProbe = struct {
    environment_texture: u64 = 0,
    environment_mips: u32 = 1,
    position: [3]f32,
    half_extents: [3]f32,
    blend_distance: f32,
    intensity: f32,
    box_projection: bool,
    sky_tint: [3]f32,
    ground_tint: [3]f32,
    diffuse_scale: f32 = 1.0,
};

/// Camera component configuring the HDR & post-processing stack.
/// Screen-space anti-aliasing applied in the post-process pass. Future modes (SMAA, TAA) extend this enum.
pub const AntiAliasingMode = enum(u32) {
    none = 0,
    fxaa = 1,
};

/// How the CPU work of an environment (IBL) rebuild is scheduled.
pub const IblRebuildBudget = enum(u32) {
    /// Rebuild everything in the frame that notices the change. Simple, but a large HDRI causes one long frame.
    unlimited = 0,
    /// Spread the rebuild over several frames (HDRI conversion in slices, one prefiltered mip per frame).
    /// The old environment stays visible until the new one is complete, then both swap in one frame.
    sliced = 1,
};

/// Shadow scalability switches. Every field defaults to the established behaviour.
pub const ShadowQuality = struct {
    /// Offset the receiver along its normal before the cascade lookup, by `shadow_normal_bias * 50` shadow texels
    /// scaled by the surface slope. Removes acne without a large depth bias that would detach contacts.
    normal_offset: bool = false,
    /// Give the limited local shadow tiles to the most relevant lights (intensity attenuated by distance to the
    /// light's range sphere) instead of the first ones submitted.
    prioritize_local_lights: bool = false,
    /// Re-render the cascades and the local atlas only when casters, lights or cascade frustums changed.
    static_cache: bool = false,
    /// Choose each local light's tile size (256..1024) from its apparent size instead of a fixed 512.
    adaptive_atlas: bool = false,
    /// Contact-hardening penumbra from a blocker search. Directional lights need `pcss_enabled` (size from
    /// `pcss_light_size`); point and spot lights use their `radius` as the source size. Without this switch
    /// `pcss_enabled` only widens the sun's filter with distance and local lights keep a fixed filter.
    pcss: bool = false,
    /// Smallest depth bias, in metres, applied to the cascade lookup. The default is conservative enough to hide
    /// acne on any surface; lowering it (with a normal offset) tightens contact shadows.
    depth_bias_floor_m: f32 = 0.055,
};

/// Quality and cost switches that do not change what the scene means, only how the backend renders it.
pub const ScreenTransportSettings = struct {
    ssr_strength: f32 = 0.0,
    ssgi_strength: f32 = 0.0,
    max_distance: f32 = 20.0,
    thickness: f32 = 0.15,
    max_iterations: u32 = 48,
    diffuse_rays: u32 = 4,
    /// Trace and temporally accumulate screen-space transport at half output resolution, then reconstruct at full resolution.
    half_resolution: bool = false,
    /// GGX reflection rays per pixel. Higher counts reduce SSR grain at additional GPU cost.
    specular_rays: u32 = 4,
};

pub const RenderQuality = struct {
    screen_transport: ScreenTransportSettings = .{},
    /// Four finite emitter samples instead of the legacy closest-point approximation.
    area_light_quadrature: bool = false,
    ltc_area_lights: bool = false,
    specular_aa: bool = false,
    /// Reuse the depth prepass (written for SSAO and contact shadows) as the depth buffer of the lit pass, so
    /// opaque fragments are shaded once. Only takes effect while the prepass runs. Off by default until the
    /// capture suite shows identical silhouettes on the target GPUs.
    reuse_depth_prepass: bool = false,
    ibl_rebuild_budget: IblRebuildBudget = .unlimited,
    /// Keep the sun disc and halo out of the diffuse (SH9) irradiance of a procedural sky when a directional light
    /// already lights the scene. The sun is then added once, by the shadowed analytic light, instead of twice (the
    /// second time unshadowed). Reflections keep the disc. HDRI skies cannot be separated and are unaffected.
    sun_in_ibl_diffuse: bool = false,
    shadows: ShadowQuality = .{},
};

pub const PostProcessSettings = struct {
    auto_exposure: AutoExposureSettings = .{},
    bloom: BloomSettings = .{},
    motion_blur: MotionBlurSettings = .{},
    depth_of_field: DepthOfFieldSettings = .{},
    tonemap_mode: TonemapMode = .agx,
    tonemap_look: TonemapLook = .base,
    color_adjustments: ColorAdjustments = .{},
    vignette: VignetteSettings = .{},
    ssao: SsaoSettings = .{},
    contact_shadows: ContactShadowSettings = .{},
    anti_aliasing: AntiAliasingMode = .fxaa,
    quality: RenderQuality = .{},
};

/// Extracted directional light snapshot for backend submission.
pub const ExtractedDirectionalLight = struct {
    direction: [3]f32,
    color: [3]f32,
    illuminance_lux: f32,
    shadows_enabled: bool,
    shadow_depth_bias: f32,
    shadow_normal_bias: f32,
    pcss_enabled: bool = false,
    pcss_light_size: f32 = 0.03,
    layers: u32 = ALL_LAYERS,
    cascade_count: u8,
    cascade_bounds: [4]f32 = .{ 10.0, 23.0, 52.0, 120.0 },
    overlap_proportion: f32 = 0.18,
    minimum_distance: f32 = 0.1,
};

/// Extracted point light snapshot for backend submission.
pub const ExtractedPointLight = struct {
    position: [3]f32,
    color: [3]f32,
    intensity_lumens: f32,
    range: f32,
    radius: f32,
    shadows_enabled: bool,
    shadow_depth_bias: f32 = 0.02,
    layers: u32 = ALL_LAYERS,
    specular_scale: f32 = 1.0,
    light_texture: u64 = 0,
};

/// Extracted spotlight snapshot for backend submission.
pub const ExtractedSpotLight = struct {
    position: [3]f32,
    direction: [3]f32,
    color: [3]f32,
    intensity_lumens: f32,
    range: f32,
    inner_angle_rad: f32,
    outer_angle_rad: f32,
    radius: f32 = 0.05,
    shadows_enabled: bool,
    shadow_depth_bias: f32 = 0.02,
    layers: u32 = ALL_LAYERS,
    /// Optional light texture. 0 keeps the previous untextured light.
    light_texture: u64 = 0,
};

/// Extracted rectangular area light snapshot for backend submission.
pub const ExtractedRectLight = struct {
    position: [3]f32,
    direction: [3]f32,
    right: [3]f32,
    up: [3]f32,
    color: [3]f32,
    intensity_lumens: f32,
    half_extents: [2]f32,
    range: f32,
    two_sided: bool,
    layers: u32 = ALL_LAYERS,
    /// Optional light texture. 0 keeps the previous untextured light.
    light_texture: u64 = 0,
};

/// One projected decal extracted for the lit path. The first decal in the frame is applied.
pub const ExtractedDecal = struct {
    center: [3]f32 = .{ 0, 0, 0 },
    half_extents: [3]f32 = .{ 0.5, 0.5, 0.5 },
    color: [4]f32 = .{ 1, 1, 1, 1 },
    texture: u64 = 0,
    /// Receiver layers this decal paints. The default paints every layer.
    layers: u32 = ALL_LAYERS,
};

/// Per-frame extracted PBR lighting, environment, and post-processing view.
/// CPU/GPU layout shared with Helios' dynamic six-lobe probe grid.
pub const DynamicGiProbe = extern struct {
    lobes: [6][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    moments: [6][4]f32 = @splat(.{ 0, 0, 0, 0 }),
    offset_validity: [4]f32 = .{ 0, 0, 0, 0 },
};
pub const DynamicGiGrid = extern struct {
    origin_enabled: [4]f32 = .{ 0, 0, 0, 0 },
    spacing: [4]f32 = .{ 1, 1, 1, 0 },
    probes: [64]DynamicGiProbe = @splat(.{}),
};
comptime {
    if (@sizeOf(DynamicGiProbe) != 208 or @sizeOf(DynamicGiGrid) != 13344) @compileError("Dynamic GI GPU layout mismatch");
}

pub const GpuGiNode = extern struct { aabb_min: [3]f32, left_or_first: u32, aabb_max: [3]f32, prim_count: u32 };
pub const GpuGiTriangle = extern struct { v0: [3]f32, material: u32, v1: [3]f32, mask: u32, v2: [3]f32, pad: u32 = 0 };
pub const GpuGiMaterial = extern struct { albedo_metal: [4]f32, emissive_rough: [4]f32 };
comptime {
    if (@sizeOf(GpuGiNode) != 32 or @sizeOf(GpuGiTriangle) != 48 or @sizeOf(GpuGiMaterial) != 32) @compileError("GPU GI geometry ABI mismatch");
}
/// Borrowed read-only geometry snapshot. Producer must retain slices through render recording.
pub const GpuGiInput = struct {
    enabled: bool = false,
    geometry_revision: u64 = 0,
    grid_epoch: u64 = 0,
    nodes: []const GpuGiNode = &.{},
    triangles: []const GpuGiTriangle = &.{},
    materials: []const GpuGiMaterial = &.{},
    rays_per_probe: u32 = 32,
    probes_per_frame: u32 = 2,
};
/// Binds a `ShaderBufferHandle` to a WGSL bind group and binding index.
pub const ShaderBufferBinding = struct {
    group: u32,
    binding: u32,
    buffer: shader_buffer.ShaderBufferHandle,
};

pub const ExtractedPbrFrame = struct {
    gpu_gi: GpuGiInput = .{},
    dynamic_gi: DynamicGiGrid = .{},
    camera_key: u64 = 0,
    /// Physical-pixel origin of this view in the presentation surface.
    viewport_origin: [2]u32 = .{ 0, 0 },
    /// Physical-pixel extent of this view and its intermediate render targets.
    viewport_size: [2]u32 = .{ 1280, 720 },
    /// MSAA sample count for the forward pass.
    sample_count: u8 = 1,
    camera_position: [3]f32 = .{ 0, 0, 0 },
    camera_forward: [3]f32 = .{ 0, 0, -1 },
    view_matrix: [16]f32 = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    },
    view_proj: [16]f32 = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    },
    proj_matrix: [16]f32 = .{
        1, 0, 0, 0,
        0, 1, 0, 0,
        0, 0, 1, 0,
        0, 0, 0, 1,
    },
    ambient: AmbientLight = .{},
    sky: SkyEnvironment = .{},
    fog: FogSettings = .{},
    post_process: PostProcessSettings = .{},
    directional_lights: []const ExtractedDirectionalLight = &.{},
    point_lights: []const ExtractedPointLight = &.{},
    spot_lights: []const ExtractedSpotLight = &.{},
    rect_lights: []const ExtractedRectLight = &.{},
    /// First extracted decal, or null when the frame has none. Null keeps the previous lit result.
    decal: ?ExtractedDecal = null,
    reflection_probes: []const ExtractedReflectionProbe = &.{},
    compute_dispatches: []const materials.ComputeDispatchDesc = &.{},
    shader_buffer_bindings: []const ShaderBufferBinding = &.{},
    dt: f32 = 0.0,
};

/// Backend-neutral PBR rendering vtable implemented by `official.render.3d.gpu` or mocks.
pub const PbrBackendVTable = struct {
    ctx: *anyopaque,
    beginPbrFrame: *const fn (ctx: *anyopaque, frame: *const ExtractedPbrFrame) anyerror!void,
    submitLitMesh: *const fn (
        ctx: *anyopaque,
        entity_key: u64,
        mesh_asset: u64,
        model_matrix: [16]f32,
        mvp_matrix: [16]f32,
        material: StandardMaterial,
        tint: [4]f32,
    ) anyerror!void,
    submitShadowCaster: ?*const fn (
        ctx: *anyopaque,
        mesh_asset: u64,
        model_matrix: [16]f32,
    ) anyerror!void = null,
    /// Optional: sets the layer mask of the next `submitLitMesh` / `submitShadowCaster` call; the backend resets it to
    /// `DEFAULT_LAYER` afterwards. Backends without layer support leave it null and treat every mesh as layer 0.
    setDrawLayers: ?*const fn (ctx: *anyopaque, layers: u32) void = null,
    /// Optional: sets the joint palette for the next `submitLitMesh` call; the backend resets it to null afterwards.
    setJointMatrices: ?*const fn (ctx: *anyopaque, joint_matrices: []const [16]f32) void = null,
    /// Optional: sets custom/extended material identity and packed instance uniforms for the next `submitLitMesh` call.
    setCustomMaterial: ?*const fn (
        ctx: *anyopaque,
        handle: ?MaterialHandle,
        type_id: u64,
        spec_key_hash: u64,
        pipeline_state: materials.MaterialPipelineState,
        uniforms: ?[]const u8,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
    ) void = null,
    /// Optional shader entry points for the next custom material submission.
    setCustomShaderEntries: ?*const fn (ctx: *anyopaque, vertex_entry: []const u8, fragment_entry: []const u8) void = null,
    /// Optional: sets pass-specific custom WGSL overrides and entry points for the next `submitLitMesh` or `submitShadowCaster` call.
    setCustomPassShaders: ?*const fn (
        ctx: *anyopaque,
        pass: materials.PassKind,
        vertex_entry: []const u8,
        fragment_entry: []const u8,
        vs_wgsl: ?[]const u8,
        fs_wgsl: ?[]const u8,
    ) void = null,
    /// Optional: sets custom binding declarations and resolved custom resources for the next draw call.
    setCustomBindings: ?*const fn (
        ctx: *anyopaque,
        bindings: []const materials.BindingDesc,
        resources: []const materials.CustomResourceBinding,
    ) void = null,
    /// Optional: submits a compute dispatch recorded for the current frame.
    dispatchCompute: ?*const fn (ctx: *anyopaque, desc: materials.ComputeDispatchDesc) anyerror!void = null,
    endPbrFrame: *const fn (ctx: *anyopaque) anyerror!void,
    /// Optional: records the culling mode the recorder used for the next lit submission.
    noteCullingDiagnostics: ?*const fn (ctx: *anyopaque, execution_mode: u8, fallback_reason: u8) void = null,
    /// Optional: sets the morph target weights of the next `submitLitMesh` / `submitShadowCaster` call; the backend
    /// copies them (the slice is only valid during the call) and resets them afterwards. Weight `i` scales morph
    /// target `i` of the submitted mesh; weights past the mesh's target count are ignored, missing ones count as 0.
    /// Never called with an empty slice. Backends without morph support leave it null and draw meshes undeformed.
    setMorphWeights: ?*const fn (ctx: *anyopaque, weights: []const f32) void = null,
};

test "MaterialRegistry: 10k updateTyped calls keep shader revision constant and remove frees typed slots" {
    const TestMat = struct {
        color: [4]f32 = .{ 1, 0, 0, 1 },
        time: f32 = 0,
    };
    var reg = try MaterialRegistry.init(std.testing.allocator);
    defer reg.deinit();
    try reg.registerType(TestMat, .{
        .name = "stress_test_mat",
        .shaders = .{ .vertex = .{ .id = 1, .revision = 1 }, .fragment = .{ .id = 2, .revision = 7 } },
        .uniform_layout = .{
            .total_size = 32,
            .fields = &.{
                .{ .field_name = "color", .offset = 0, .kind = .vec4f },
                .{ .field_name = "time", .offset = 16, .kind = .f32 },
            },
        },
    });
    const h = try reg.addTyped(TestMat, .{});
    const initial_shader_rev = reg.getSlotDescriptor(h).?.shaders.fragment.revision;
    for (0..10_000) |i| {
        const ok = try reg.updateTyped(TestMat, h, .{ .time = @floatFromInt(i) });
        try std.testing.expect(ok);
        try std.testing.expectEqual(@as(f32, @floatFromInt(i)), reg.getTyped(TestMat, h).?.time);
        try std.testing.expectEqual(initial_shader_rev, reg.getSlotDescriptor(h).?.shaders.fragment.revision);
    }
    try std.testing.expect(reg.getSlotRevision(h) > 1);
    try std.testing.expect(reg.remove(h));

    for (0..10_000) |_| {
        const tmp = try reg.addTyped(TestMat, .{});
        try std.testing.expect(reg.remove(tmp));
    }
    try std.testing.expectEqual(@as(usize, 1), reg.typed.slots.items.len);
}

test "MaterialRegistry.updateShaderSourcesById and setCustomResources" {
    const CustomPassMat = struct {
        gain: f32 = 1.0,
    };
    var reg = try MaterialRegistry.init(std.testing.allocator);
    defer reg.deinit();

    try reg.registerType(CustomPassMat, .{
        .name = "custom_pass_mat",
        .shaders = .{
            .vertex = .{ .id = 100, .revision = 1 },
            .fragment = .{ .id = 200, .revision = 1 },
            .shadow_vertex = .{ .id = 101, .revision = 1 },
            .prepass_fragment = .{ .id = 202, .revision = 1 },
        },
    });
    const h = try reg.addTyped(CustomPassMat, .{});

    try std.testing.expectEqual(@as(usize, 1), try reg.updateShaderSourcesById(200, "fs_v2", 4));
    try std.testing.expectEqual(@as(usize, 1), try reg.updateShaderSourcesById(101, "shadow_vs_v2", 5));
    try std.testing.expectEqual(@as(usize, 1), try reg.updateShaderSourcesById(202, "prepass_fs_v2", 6));
    try std.testing.expectEqual(@as(usize, 0), try reg.updateShaderSourcesById(999, "unused", 2));

    const desc = reg.getSlotDescriptor(h).?;
    try std.testing.expectEqualStrings("fs_v2", desc.compiled_fs_wgsl.?);
    try std.testing.expectEqual(@as(u32, 4), desc.shaders.fragment.revision);
    try std.testing.expectEqualStrings("shadow_vs_v2", desc.compiled_shadow_vs_wgsl.?);
    try std.testing.expectEqual(@as(u32, 5), desc.shaders.shadow_vertex.?.revision);
    try std.testing.expectEqualStrings("prepass_fs_v2", desc.compiled_prepass_fs_wgsl.?);
    try std.testing.expectEqual(@as(u32, 6), desc.shaders.prepass_fragment.?.revision);

    try std.testing.expect(try reg.setCustomResources(h, &.{
        .{ .group = 2, .binding = 0, .kind = .sampled_texture, .texture_id = 42 },
        .{ .group = 2, .binding = 1, .kind = .uniform_bytes, .uniform_bytes = "abcd" },
    }));
    try std.testing.expectEqual(@as(usize, 2), reg.getSlotCustomResources(h).len);
    try std.testing.expectEqual(@as(u64, 42), reg.getSlotCustomResources(h)[0].texture_id);
    try std.testing.expectEqualStrings("abcd", reg.getSlotCustomResources(h)[1].uniform_bytes);

    // Updating replaces and frees previous owned slices.
    try std.testing.expect(try reg.setCustomResources(h, &.{
        .{ .group = 2, .binding = 2, .kind = .sampler, .sampler_id = 99 },
    }));
    try std.testing.expectEqual(@as(usize, 1), reg.getSlotCustomResources(h).len);
    try std.testing.expectEqual(@as(u64, 99), reg.getSlotCustomResources(h)[0].sampler_id);

    const frame = ExtractedPbrFrame{};
    try std.testing.expectEqual(@as(u8, 1), frame.sample_count);
    try std.testing.expectEqual(@as(usize, 0), frame.compute_dispatches.len);
    try std.testing.expectEqual(@as(usize, 0), frame.shader_buffer_bindings.len);
}
