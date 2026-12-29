//! glTF 2.0 & GLB AssetLoader, Sub-Asset Publisher & Runtime Bridge (`src/renderer/render_3d/gltf_asset_loader.zig`).
//!
//! Provides:
//! - `registerGltfLoaders(svc, owner_id)` registering `.gltf` and `.glb` `AssetLoaderVTable`s
//!   that resolve external relative buffer/image dependencies via `AssetLoadContext.loadDependency`
//!   and publish typed sub-assets (`#Mesh{i}/Primitive{j}`, `#Material{i}`, `#Texture{i}`,
//!   `#Skeleton{i}`, `#Animation{i}`, `#Scene{i}`) alongside the primary `GltfScene`.
//! - `GltfRuntimeBridge`: headless-safe runtime mapper between `AssetHandle` and
//!   `pbr.MaterialHandle` / mesh IDs / `AssetService.setGpuState`, reacting to
//!   `AssetEvent` (`.modified`, `.invalidated`, `.removed`) for hot reload and unload.

const std = @import("std");
const assets = @import("assets");
const gltf = @import("gltf.zig");
const animation = @import("animation");
const pbr = @import("pbr.zig");

const gltf_loader_vtable = assets.AssetLoaderVTable{
    .load = loadGltfAsset,
};

/// Typed glTF primitive asset (`#Mesh{i}/Primitive{j}/Skin`) preserving mesh geometry alongside skinning
/// data and morph target displacements. Every buffer is owned by `allocator`.
pub const GltfMeshAsset = struct {
    allocator: std.mem.Allocator,
    mesh_data: gltf.MeshData,
    joint_indices: ?[][4]u16 = null,
    joint_weights: ?[][4]f32 = null,
    /// Number of morph targets authored on the primitive (may exceed `gltf.MAX_MORPH_TARGETS`).
    morph_target_count: u32 = 0,
    /// Imported morph target displacements (at most `gltf.MAX_MORPH_TARGETS` targets), or `null`.
    morph_targets: ?gltf.MorphTargets = null,

    pub fn deinit(self: *GltfMeshAsset) void {
        self.mesh_data.deinit();
        if (self.joint_indices) |ji| self.allocator.free(ji);
        if (self.joint_weights) |jw| self.allocator.free(jw);
        if (self.morph_targets) |*mt| mt.deinit(self.allocator);
    }

    /// Deep-copies geometry, skinning and morph target buffers from a parsed `gltf.GltfPrimitive`.
    pub fn fromPrimitive(allocator: std.mem.Allocator, prim: *const gltf.GltfPrimitive) !GltfMeshAsset {
        var mesh_copy = try prim.mesh_data.clone(allocator);
        errdefer mesh_copy.deinit();
        const ji_copy = if (prim.joint_indices) |ji| try allocator.dupe([4]u16, ji) else null;
        errdefer if (ji_copy) |ji| allocator.free(ji);
        const jw_copy = if (prim.joint_weights) |jw| try allocator.dupe([4]f32, jw) else null;
        errdefer if (jw_copy) |jw| allocator.free(jw);
        const mt_copy: ?gltf.MorphTargets = if (prim.morph_targets) |*mt| try mt.clone(allocator) else null;
        return .{
            .allocator = allocator,
            .mesh_data = mesh_copy,
            .joint_indices = ji_copy,
            .joint_weights = jw_copy,
            .morph_target_count = @intCast(prim.morph_target_count),
            .morph_targets = mt_copy,
        };
    }
};

const MeshDataCodec = struct {
    const header_size: usize = 24;
    const native_endian = @import("builtin").cpu.arch.endian();

    fn writeU32At(bytes: []u8, off: usize, v: u32) void {
        std.mem.writeInt(u32, bytes[off..][0..4], v, .little);
    }

    fn readU32(bytes: []const u8, off: usize) u32 {
        return std.mem.readInt(u32, bytes[off..][0..4], .little);
    }

    fn readF32(bytes: []const u8, off: usize) f32 {
        return @bitCast(readU32(bytes, off));
    }

    fn encode(allocator: std.mem.Allocator, raw_ptr: *const anyopaque) ![]u8 {
        const mesh: *const gltf.MeshData = @ptrCast(@alignCast(raw_ptr));
        const vert_count: u32 = @intCast(mesh.vertices.len);
        const idx_count: u32 = @intCast(mesh.indices.len);
        const uv1_bytes: usize = if (mesh.uv1 != null) @as(usize, vert_count) * 8 else 0;
        const out = try allocator.alloc(u8, header_size + @as(usize, vert_count) * 32 + @as(usize, idx_count) * 4 + uv1_bytes);

        for (mesh.bounds_center, 0..) |c, i| writeU32At(out, i * 4, @bitCast(c));
        writeU32At(out, 12, @bitCast(mesh.bounds_radius));
        writeU32At(out, 16, vert_count);
        writeU32At(out, 20, idx_count);

        // The payload is little-endian `f32`/`u32` words in field order: on a little-endian target that is
        // exactly the in-memory layout of the `extern struct` vertices and of the indices.
        const verts_out = out[header_size..][0 .. mesh.vertices.len * 32];
        const inds_out = out[header_size + verts_out.len ..][0 .. mesh.indices.len * 4];
        if (native_endian == .little) {
            @memcpy(verts_out, std.mem.sliceAsBytes(mesh.vertices));
            @memcpy(inds_out, std.mem.sliceAsBytes(mesh.indices));
            if (mesh.uv1) |uv| @memcpy(out[header_size + verts_out.len + inds_out.len ..], std.mem.sliceAsBytes(uv));
        } else {
            for (mesh.vertices, 0..) |v, vi| {
                const fields = [8]f32{ v.x, v.y, v.z, v.nx, v.ny, v.nz, v.u, v.v };
                for (fields, 0..) |f, fi| writeU32At(verts_out, vi * 32 + fi * 4, @bitCast(f));
            }
            for (mesh.indices, 0..) |idx, ii| writeU32At(inds_out, ii * 4, idx);
            if (mesh.uv1) |uv| {
                const uv_out = out[header_size + verts_out.len + inds_out.len ..];
                for (uv, 0..) |pair, i| {
                    writeU32At(uv_out, i * 8 + 0, @bitCast(pair[0]));
                    writeU32At(uv_out, i * 8 + 4, @bitCast(pair[1]));
                }
            }
        }
        return out;
    }

    fn decode(allocator: std.mem.Allocator, bytes: []const u8) !*anyopaque {
        if (bytes.len < header_size) return error.InvalidCookedAsset;

        const bounds_center = [3]f32{
            readF32(bytes, 0),
            readF32(bytes, 4),
            readF32(bytes, 8),
        };
        const bounds_radius = readF32(bytes, 12);
        const vert_count: usize = readU32(bytes, 16);
        const idx_count: usize = readU32(bytes, 20);

        const verts_bytes = std.math.mul(usize, vert_count, 32) catch return error.InvalidCookedAsset;
        const inds_bytes = std.math.mul(usize, idx_count, 4) catch return error.InvalidCookedAsset;
        const payload_bytes = std.math.add(usize, verts_bytes, inds_bytes) catch return error.InvalidCookedAsset;
        const expected_len = std.math.add(usize, header_size, payload_bytes) catch return error.InvalidCookedAsset;
        const uv1_bytes = std.math.mul(usize, vert_count, 8) catch return error.InvalidCookedAsset;
        const with_uv1 = std.math.add(usize, expected_len, uv1_bytes) catch return error.InvalidCookedAsset;
        // Older cooked meshes end after the indices. A second UV set is an optional trailing payload.
        if (bytes.len != expected_len and bytes.len != with_uv1) return error.InvalidCookedAsset;
        const verts_in = bytes[header_size..][0..verts_bytes];
        const inds_in = bytes[header_size + verts_bytes ..][0..inds_bytes];

        const verts = try allocator.alloc(gltf.Vertex3D, vert_count);
        errdefer allocator.free(verts);
        const inds = try allocator.alloc(u32, idx_count);
        errdefer allocator.free(inds);
        if (native_endian == .little) {
            @memcpy(std.mem.sliceAsBytes(verts), verts_in);
            @memcpy(std.mem.sliceAsBytes(inds), inds_in);
        } else {
            for (verts, 0..) |*v, vi| {
                const off = vi * 32;
                v.* = .{
                    .x = readF32(verts_in, off + 0),
                    .y = readF32(verts_in, off + 4),
                    .z = readF32(verts_in, off + 8),
                    .nx = readF32(verts_in, off + 12),
                    .ny = readF32(verts_in, off + 16),
                    .nz = readF32(verts_in, off + 20),
                    .u = readF32(verts_in, off + 24),
                    .v = readF32(verts_in, off + 28),
                };
            }
            for (inds, 0..) |*idx, ii| idx.* = readU32(inds_in, ii * 4);
        }
        // A stale or corrupted cache entry must not hand out-of-range indices to the GPU or CPU users.
        for (inds) |idx| {
            if (idx >= vert_count) return error.InvalidCookedAsset;
        }

        var uv1: ?[][2]f32 = null;
        errdefer if (uv1) |uv| allocator.free(uv);
        if (bytes.len == with_uv1) {
            const uv_in = bytes[expected_len..];
            const coords = try allocator.alloc([2]f32, vert_count);
            uv1 = coords;
            if (native_endian == .little) {
                @memcpy(std.mem.sliceAsBytes(coords), uv_in);
            } else {
                for (coords, 0..) |*pair, i| {
                    pair.* = .{ readF32(uv_in, i * 8), readF32(uv_in, i * 8 + 4) };
                }
            }
        }

        const ptr = try allocator.create(gltf.MeshData);
        ptr.* = .{
            .allocator = allocator,
            .vertices = verts,
            .indices = inds,
            .bounds_center = bounds_center,
            .bounds_radius = bounds_radius,
            .uv1 = uv1,
        };
        return @ptrCast(ptr);
    }

    fn destroy(allocator: std.mem.Allocator, raw_ptr: *anyopaque) void {
        const mesh: *gltf.MeshData = @ptrCast(@alignCast(raw_ptr));
        mesh.deinit();
        allocator.destroy(mesh);
    }
};

const GltfMaterialCodec = struct {
    const NONE_U32: u32 = std.math.maxInt(u32);

    fn writeU32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: u32) !void {
        var buf: [4]u8 = undefined;
        std.mem.writeInt(u32, &buf, v, .little);
        try list.appendSlice(allocator, &buf);
    }

    fn writeF32(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: f32) !void {
        try writeU32(list, allocator, @bitCast(v));
    }

    fn writeOptIndex(list: *std.ArrayList(u8), allocator: std.mem.Allocator, v: ?usize) !void {
        // The importer accepts any non-negative index; one that does not fit below the "none" marker cannot be cooked.
        const encoded: u32 = if (v) |idx| (std.math.cast(u32, idx) orelse return error.InvalidTextureIndex) else NONE_U32;
        if (v != null and encoded == NONE_U32) return error.InvalidTextureIndex;
        try writeU32(list, allocator, encoded);
    }

    fn readU32(bytes: []const u8, off: *usize) !u32 {
        const end = std.math.add(usize, off.*, 4) catch return error.InvalidCookedAsset;
        if (end > bytes.len) return error.InvalidCookedAsset;
        const v = std.mem.readInt(u32, bytes[off.*..][0..4], .little);
        off.* = end;
        return v;
    }

    fn readF32(bytes: []const u8, off: *usize) !f32 {
        return @bitCast(try readU32(bytes, off));
    }

    fn readOptIndex(bytes: []const u8, off: *usize) !?usize {
        const v = try readU32(bytes, off);
        return if (v == NONE_U32) null else @intCast(v);
    }

    fn encode(allocator: std.mem.Allocator, raw_ptr: *const anyopaque) ![]u8 {
        const mat: *const gltf.GltfMaterial = @ptrCast(@alignCast(raw_ptr));
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);

        if (mat.name) |n| {
            try writeU32(&out, allocator, @intCast(n.len));
            try out.appendSlice(allocator, n);
        } else {
            try writeU32(&out, allocator, NONE_U32);
        }
        for (mat.base_color_factor) |c| try writeF32(&out, allocator, c);
        try writeF32(&out, allocator, mat.metallic_factor);
        try writeF32(&out, allocator, mat.roughness_factor);
        for (mat.emissive_factor) |e| try writeF32(&out, allocator, e);
        try out.append(allocator, @backingInt(mat.alpha_mode));
        try writeF32(&out, allocator, mat.alpha_cutoff);
        try out.append(allocator, @intFromBool(mat.double_sided));
        try writeOptIndex(&out, allocator, mat.base_color_tex);
        try writeOptIndex(&out, allocator, mat.metallic_roughness_tex);
        try writeOptIndex(&out, allocator, mat.normal_tex);
        try writeOptIndex(&out, allocator, mat.occlusion_tex);
        try writeOptIndex(&out, allocator, mat.emissive_tex);
        try writeF32(&out, allocator, mat.normal_scale);
        try writeF32(&out, allocator, mat.occlusion_strength);
        return try out.toOwnedSlice(allocator);
    }

    fn decode(allocator: std.mem.Allocator, bytes: []const u8) !*anyopaque {
        var off: usize = 0;
        const name_len = try readU32(bytes, &off);
        var name: ?[]u8 = null;
        errdefer if (name) |n| allocator.free(n);
        if (name_len != NONE_U32) {
            const end = std.math.add(usize, off, name_len) catch return error.InvalidCookedAsset;
            if (end > bytes.len) return error.InvalidCookedAsset;
            name = try allocator.dupe(u8, bytes[off..end]);
            off = end;
        }

        var mat = gltf.GltfMaterial{ .name = name };
        for (&mat.base_color_factor) |*c| c.* = try readF32(bytes, &off);
        mat.metallic_factor = try readF32(bytes, &off);
        mat.roughness_factor = try readF32(bytes, &off);
        for (&mat.emissive_factor) |*e| e.* = try readF32(bytes, &off);

        if (off >= bytes.len) return error.InvalidCookedAsset;
        const alpha_byte = bytes[off];
        off += 1;
        mat.alpha_mode = switch (alpha_byte) {
            0 => .opaque_,
            1 => .mask,
            2 => .blend,
            else => return error.InvalidCookedAsset,
        };
        mat.alpha_cutoff = try readF32(bytes, &off);
        if (off >= bytes.len) return error.InvalidCookedAsset;
        mat.double_sided = bytes[off] != 0;
        off += 1;
        mat.base_color_tex = try readOptIndex(bytes, &off);
        mat.metallic_roughness_tex = try readOptIndex(bytes, &off);
        mat.normal_tex = try readOptIndex(bytes, &off);
        mat.occlusion_tex = try readOptIndex(bytes, &off);
        mat.emissive_tex = try readOptIndex(bytes, &off);
        if (off != bytes.len) {
            if (bytes.len - off != 8) return error.InvalidCookedAsset;
            mat.normal_scale = try readF32(bytes, &off);
            mat.occlusion_strength = try readF32(bytes, &off);
        }
        if (off != bytes.len) return error.InvalidCookedAsset;

        const ptr = try allocator.create(gltf.GltfMaterial);
        ptr.* = mat;
        return @ptrCast(ptr);
    }

    fn destroy(allocator: std.mem.Allocator, raw_ptr: *anyopaque) void {
        const mat: *gltf.GltfMaterial = @ptrCast(@alignCast(raw_ptr));
        mat.deinit(allocator);
        allocator.destroy(mat);
    }
};

/// Registers the `.gltf` and `.glb` asset loaders and typed glTF codecs on `svc` under `owner_id`.
pub fn registerGltfLoaders(svc: *assets.AssetService, owner_id: u64) !void {
    try svc.registerLoader(.{
        .id = "render3d.gltf",
        .extension = ".gltf",
        .priority = 100,
        .owner_id = owner_id,
        .vtable = &gltf_loader_vtable,
    });
    try svc.registerLoader(.{
        .id = "render3d.glb",
        .extension = ".glb",
        .priority = 100,
        .owner_id = owner_id,
        .vtable = &gltf_loader_vtable,
    });
    try svc.registerCodec(.{
        .id = "render3d.mesh_data",
        .type_id = std.hash.Wyhash.hash(0, @typeName(gltf.MeshData)),
        .type_name = @typeName(gltf.MeshData),
        .kind = "mesh/gltf",
        .owner_id = owner_id,
        .encode = MeshDataCodec.encode,
        .decode = MeshDataCodec.decode,
        .destroy = MeshDataCodec.destroy,
    });
    try svc.registerCodec(.{
        .id = "render3d.gltf_material",
        .type_id = std.hash.Wyhash.hash(0, @typeName(gltf.GltfMaterial)),
        .type_name = @typeName(gltf.GltfMaterial),
        .kind = "material/gltf",
        .owner_id = owner_id,
        .encode = GltfMaterialCodec.encode,
        .decode = GltfMaterialCodec.decode,
        .destroy = GltfMaterialCodec.destroy,
    });
}

fn loadGltfAsset(ctx: *assets.AssetLoadContext, source: []const u8) anyerror!void {
    const chunks = try gltf.extractGlbChunks(source);

    var ext_buffers: std.ArrayList(gltf.ExternalBuffer) = .empty;
    defer ext_buffers.deinit(ctx.temp_allocator);

    const ImageDep = struct {
        index: usize,
        bytes: []const u8,
    };
    var ext_images: std.ArrayList(ImageDep) = .empty;
    defer ext_images.deinit(ctx.temp_allocator);

    // Pre-scan JSON for external relative buffer/image URIs and load them via AssetLoadContext.
    {
        var parsed = try std.json.parseFromSlice(std.json.Value, ctx.temp_allocator, chunks.json_bytes, .{});
        defer parsed.deinit();
        const root = try gltf.jsonObject(parsed.value);

        if (root.get("buffers")) |bufs_val| {
            for (try gltf.jsonArray(bufs_val)) |b_val| {
                const b_obj = try gltf.jsonObject(b_val);
                if (b_obj.get("uri")) |uri_val| {
                    const uri = try gltf.jsonString(uri_val);
                    if (!std.mem.startsWith(u8, uri, "data:")) {
                        const dep_uri = try ctx.resolveRelativeUri(ctx.temp_allocator, uri);
                        const dep_handle = try ctx.loadDependency(dep_uri);
                        const dep_bytes = ctx.getDependencyBytes(dep_handle) orelse return error.MissingExternalBuffer;
                        try ext_buffers.append(ctx.temp_allocator, .{ .uri = uri, .bytes = dep_bytes });
                    }
                }
            }
        }

        if (root.get("images")) |imgs_val| {
            for (try gltf.jsonArray(imgs_val), 0..) |img_val, ii| {
                const img_obj = try gltf.jsonObject(img_val);
                if (img_obj.get("uri")) |uri_val| {
                    const uri = try gltf.jsonString(uri_val);
                    if (!std.mem.startsWith(u8, uri, "data:")) {
                        const dep_uri = try ctx.resolveRelativeUri(ctx.temp_allocator, uri);
                        const dep_handle = try ctx.loadDependency(dep_uri);
                        if (ctx.getDependencyBytes(dep_handle)) |dep_bytes| {
                            try ext_images.append(ctx.temp_allocator, .{ .index = ii, .bytes = dep_bytes });
                        }
                    }
                }
            }
        }
    }

    var scene = try gltf.loadGltfSceneFromMemory(ctx.allocator, source, ext_buffers.items);
    var scene_owned_by_ctx = false;
    errdefer if (!scene_owned_by_ctx) scene.deinit();

    for (ext_images.items) |img_dep| {
        if (img_dep.index < scene.images.len and scene.images[img_dep.index].data == null) {
            scene.images[img_dep.index].data = try ctx.allocator.dupe(u8, img_dep.bytes);
        }
    }

    // Publish typed sub-assets with independent cloned ownership.
    for (scene.meshes, 0..) |mesh, mi| {
        for (mesh.primitives, 0..) |prim, pi| {
            const label = try std.fmt.allocPrint(ctx.temp_allocator, "Mesh{d}/Primitive{d}", .{ mi, pi });
            var mesh_copy = try prim.mesh_data.clone(ctx.allocator);
            var transferred = false;
            errdefer if (!transferred) mesh_copy.deinit();
            _ = try ctx.addTypedSubAssetValue(gltf.MeshData, label, "mesh/gltf", mesh_copy);
            transferred = true;

            const skin_label = try std.fmt.allocPrint(ctx.temp_allocator, "Mesh{d}/Primitive{d}/Skin", .{ mi, pi });
            var skin_mesh_copy = try GltfMeshAsset.fromPrimitive(ctx.allocator, &prim);
            var skin_transferred = false;
            errdefer if (!skin_transferred) skin_mesh_copy.deinit();
            _ = try ctx.addTypedSubAssetValue(GltfMeshAsset, skin_label, "mesh_skin/gltf", skin_mesh_copy);
            skin_transferred = true;
        }
    }

    for (scene.materials, 0..) |mat, mi| {
        const label = try std.fmt.allocPrint(ctx.temp_allocator, "Material{d}", .{mi});
        var mat_copy = try mat.clone(ctx.allocator);
        var transferred = false;
        errdefer if (!transferred) mat_copy.deinit(ctx.allocator);
        _ = try ctx.addTypedSubAssetValue(gltf.GltfMaterial, label, "material/gltf", mat_copy);
        transferred = true;
    }

    for (scene.textures, 0..) |tex, ti| {
        const label = try std.fmt.allocPrint(ctx.temp_allocator, "Texture{d}", .{ti});
        var tex_copy = try tex.clone(ctx.allocator);
        var transferred = false;
        errdefer if (!transferred) tex_copy.deinit(ctx.allocator);
        _ = try ctx.addTypedSubAssetValue(gltf.GltfTexture, label, "texture/gltf", tex_copy);
        transferred = true;
    }

    for (scene.skins, 0..) |skin, si| {
        const label = try std.fmt.allocPrint(ctx.temp_allocator, "Skeleton{d}", .{si});
        var skin_copy = try skin.clone(ctx.allocator);
        var transferred = false;
        errdefer if (!transferred) skin_copy.deinit(ctx.allocator);
        _ = try ctx.addTypedSubAssetValue(gltf.GltfSkin, label, "skeleton/gltf", skin_copy);
        transferred = true;
    }

    for (scene.animations, 0..) |anim, ai| {
        const label = try std.fmt.allocPrint(ctx.temp_allocator, "Animation{d}", .{ai});
        var anim_copy = try anim.clone(ctx.allocator);
        var transferred = false;
        errdefer if (!transferred) anim_copy.deinit(ctx.allocator);
        _ = try ctx.addTypedSubAssetValue(gltf.GltfAnimation, label, "animation/gltf", anim_copy);
        transferred = true;
    }

    for (scene.scenes, 0..) |sc, si| {
        const label = try std.fmt.allocPrint(ctx.temp_allocator, "Scene{d}", .{si});
        var sc_copy = try sc.clone(ctx.allocator);
        var transferred = false;
        errdefer if (!transferred) sc_copy.deinit(ctx.allocator);
        _ = try ctx.addTypedSubAssetValue(gltf.GltfSceneRoot, label, "scene_root/gltf", sc_copy);
        transferred = true;
    }

    try ctx.setPrimaryTyped(gltf.GltfScene, "scene/gltf", scene);
    scene_owned_by_ctx = true;
}

/// Color space for GPU texture uploads.
pub const ColorSpace = enum {
    srgb,
    linear,
};

/// Optional GPU resource upload/destruction callbacks for `GltfRuntimeBridge`.
/// When unbound (`null`), `GltfRuntimeBridge` operates in headless bookkeeping mode
/// with deterministic unique mesh and texture IDs.
pub const GpuResourceHooks = struct {
    context: *anyopaque,
    upload_mesh: *const fn (ctx: *anyopaque, mesh: *const gltf.MeshData) anyerror!u64,
    upload_skinned_mesh: ?*const fn (
        ctx: *anyopaque,
        mesh: *const gltf.MeshData,
        joint_indices: []const [4]u16,
        joint_weights: []const [4]f32,
    ) anyerror!u64 = null,
    destroy_mesh: *const fn (ctx: *anyopaque, mesh_id: u64) void,
    upload_texture: *const fn (ctx: *anyopaque, texture: *const gltf.GltfTexture, image: ?*const gltf.GltfImage, color_space: ColorSpace) anyerror!u64,
    destroy_texture: *const fn (ctx: *anyopaque, tex_id: u64) void,
    /// Optional: uploads a primitive that has morph targets (`asset.morph_targets != null`), with its
    /// skinning data when `joint_indices`/`joint_weights` are set. `geometry` is the `gltf.MeshData`
    /// sub-asset to draw (the same data as `asset.mesh_data` unless the mesh sub-asset was reloaded).
    /// The returned handle is destroyed through `destroy_mesh`. When null, morph primitives fall back to
    /// `upload_skinned_mesh`/`upload_mesh` and are drawn undeformed.
    upload_morph_mesh: ?*const fn (ctx: *anyopaque, geometry: *const gltf.MeshData, asset: *const GltfMeshAsset) anyerror!u64 = null,
};

/// Alias for `GpuResourceHooks`.
pub const RendererResourceBackend = GpuResourceHooks;

/// Local bounding sphere tracked by `GltfRuntimeBridge` for live frustum culling.
pub const MeshBounds = struct {
    center: [3]f32 = .{ 0.0, 0.0, 0.0 },
    radius: f32 = 0.0,
};

/// High namespace bit applied to all bridge-generated logical mesh and texture IDs
/// so they never collide with direct renderer resource IDs (`1, 2, 3...`).
pub const BRIDGE_ID_NAMESPACE_BIT: u64 = 0x8000_0000_0000_0000;

/// Headless-safe runtime bridge mapping glTF `AssetHandle`s to `pbr.MaterialHandle`s,
/// unique GPU texture IDs, runtime mesh IDs, and `AssetService` GPU residency states,
/// while reacting to `AssetEvent` hot-reload and unload notifications.
///
/// Per-resource transactional guarantee: `registerMesh`, `registerTexture`, and
/// `registerMaterialForScene` roll back any partial GPU resource uploads and map insertions
/// via `errdefer` if a subsequent step fails, leaving `GltfRuntimeBridge` and
/// `MaterialRegistry` in a consistent state.
/// Cache key for runtime textures, distinguishing sRGB and linear uploads of the same asset.
pub const TextureCacheKey = struct {
    asset: assets.AssetHandle,
    color_space: ColorSpace,
};

pub const SceneClipCacheKey = struct {
    asset: assets.AssetHandle,
    scene_index: usize,
};

pub const GltfRuntimeBridge = struct {
    allocator: std.mem.Allocator,
    gpu_hooks: ?GpuResourceHooks = null,
    material_by_asset: std.AutoHashMapUnmanaged(u64, pbr.MaterialHandle) = .empty,
    asset_by_material: std.AutoHashMapUnmanaged(u64, assets.AssetHandle) = .empty,
    mesh_by_asset: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    asset_by_mesh: std.AutoHashMapUnmanaged(u64, assets.AssetHandle) = .empty,
    gpu_mesh_handles: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    mesh_bounds: std.AutoHashMapUnmanaged(u64, MeshBounds) = .empty,
    texture_by_asset: std.AutoHashMapUnmanaged(TextureCacheKey, u64) = .empty,
    texture_color_spaces: std.AutoHashMapUnmanaged(u64, ColorSpace) = .empty,
    asset_by_texture: std.AutoHashMapUnmanaged(u64, assets.AssetHandle) = .empty,
    gpu_texture_handles: std.AutoHashMapUnmanaged(u64, u64) = .empty,
    asset_versions: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    texture_versions: std.AutoHashMapUnmanaged(TextureCacheKey, u32) = .empty,
    scene_by_asset: std.AutoHashMapUnmanaged(u64, assets.AssetHandle) = .empty,
    skin_by_mesh: std.AutoHashMapUnmanaged(u64, assets.AssetHandle) = .empty,
    scene_clips: std.AutoHashMapUnmanaged(SceneClipCacheKey, []u64) = .empty,
    animation_service: ?*animation.AnimationService = null,
    uploaded_scenes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    next_mesh_id: u64 = 1,
    next_texture_id: u64 = 1,
    reload_failure_count: usize = 0,
    reloaded_count: usize = 0,
    removed_count: usize = 0,

    /// Removes and frees all cached clip lists associated with `asset`.
    pub fn invalidateSceneClips(self: *GltfRuntimeBridge, asset: assets.AssetHandle) void {
        var to_remove: [16]SceneClipCacheKey = undefined;
        while (true) {
            var count: usize = 0;
            var it = self.scene_clips.keyIterator();
            while (it.next()) |kp| {
                if (std.meta.eql(kp.asset, asset)) {
                    to_remove[count] = kp.*;
                    count += 1;
                    if (count == to_remove.len) break;
                }
            }
            if (count == 0) break;
            for (to_remove[0..count]) |k| {
                if (self.scene_clips.fetchRemove(k)) |kv| {
                    if (self.animation_service) |asvc| {
                        for (kv.value) |cid| _ = asvc.releaseClip(cid);
                    }
                    self.allocator.free(kv.value);
                }
            }
        }
    }

    pub fn init(allocator: std.mem.Allocator) GltfRuntimeBridge {
        return .{ .allocator = allocator };
    }

    /// Destroys all tracked GPU meshes and textures via `gpu_hooks` (when bound) and frees
    /// bridge-owned bookkeeping maps.
    ///
    /// Ownership note: `pbr.MaterialRegistry` is externally owned; `deinit()` does NOT remove
    /// registered `pbr.MaterialHandle`s from any external `MaterialRegistry`. Call
    /// `releaseScene()` (or process `.removed` events) before `deinit()` if material handles
    /// should also be removed from an external registry.
    /// Destroys all tracked GPU meshes and textures via `gpu_hooks` (when bound)
    /// and clears the GPU handle maps.
    pub fn releaseAllGpuResources(self: *GltfRuntimeBridge) void {
        if (self.gpu_hooks) |hooks| {
            var mesh_it = self.gpu_mesh_handles.valueIterator();
            while (mesh_it.next()) |gpu_h| hooks.destroy_mesh(hooks.context, gpu_h.*);
            var tex_it = self.gpu_texture_handles.valueIterator();
            while (tex_it.next()) |gpu_h| hooks.destroy_texture(hooks.context, gpu_h.*);
        }
        self.gpu_mesh_handles.clearRetainingCapacity();
        self.gpu_texture_handles.clearRetainingCapacity();
    }

    pub fn deinit(self: *GltfRuntimeBridge) void {
        self.releaseAllGpuResources();
        self.material_by_asset.deinit(self.allocator);
        self.asset_by_material.deinit(self.allocator);
        self.mesh_by_asset.deinit(self.allocator);
        self.asset_by_mesh.deinit(self.allocator);
        self.gpu_mesh_handles.deinit(self.allocator);
        self.mesh_bounds.deinit(self.allocator);
        self.texture_by_asset.deinit(self.allocator);
        self.texture_color_spaces.deinit(self.allocator);
        self.asset_by_texture.deinit(self.allocator);
        self.gpu_texture_handles.deinit(self.allocator);
        self.asset_versions.deinit(self.allocator);
        self.texture_versions.deinit(self.allocator);
        var clip_it = self.scene_clips.valueIterator();
        while (clip_it.next()) |sl| {
            if (self.animation_service) |asvc| {
                for (sl.*) |cid| _ = asvc.releaseClip(cid);
            }
            self.allocator.free(sl.*);
        }
        self.scene_clips.deinit(self.allocator);
        self.skin_by_mesh.deinit(self.allocator);
        self.scene_by_asset.deinit(self.allocator);
        self.uploaded_scenes.deinit(self.allocator);
    }

    /// Binds or clears optional GPU resource upload/destruction callbacks.
    /// Returns `error.ActiveGpuResources` if GPU resources are still uploaded under the previous hooks.
    pub fn setGpuHooks(self: *GltfRuntimeBridge, hooks: ?GpuResourceHooks) error{ActiveGpuResources}!void {
        if (self.gpu_hooks != null and (self.gpu_mesh_handles.count() > 0 or self.gpu_texture_handles.count() > 0)) {
            return error.ActiveGpuResources;
        }
        self.gpu_hooks = hooks;
    }

    /// Converts a parsed `gltf.GltfMaterial` into a `pbr.StandardMaterial` without
    /// scene-scoped texture bindings (all texture slots remain `0`).
    /// `thickness` comes from `KHR_materials_volume.thicknessFactor` and is 0 when that extension is absent.
    /// `anisotropy_rotation` and each map's `KHR_texture_transform` are copied even when textures stay unbound.
    pub fn toStandardMaterial(gmat: *const gltf.GltfMaterial) pbr.StandardMaterial {
        return .{
            .base_color = gmat.base_color_factor,
            .emissive = .{ gmat.emissive_factor[0], gmat.emissive_factor[1], gmat.emissive_factor[2], 1.0 },
            .normal_scale = gmat.normal_scale,
            .ao_strength = gmat.occlusion_strength,
            .metallic = gmat.metallic_factor,
            .roughness = gmat.roughness_factor,
            .alpha_mode = gmat.alpha_mode,
            .alpha_cutoff = gmat.alpha_cutoff,
            .double_sided = gmat.double_sided,
            .uv_offset = gmat.uv_offset,
            .uv_scale = gmat.uv_scale,
            .uv_rotation = gmat.uv_rotation,
            .tex_coord = gmat.tex_coord,
            .metallic_roughness_uv = gmat.metallic_roughness_uv,
            .normal_uv = gmat.normal_uv,
            .occlusion_uv = gmat.occlusion_uv,
            .emissive_uv = gmat.emissive_uv,
            .specular_uv = gmat.specular_uv,
            .specular_color_uv = gmat.specular_color_uv,
            .transmission_uv = gmat.transmission_uv,
            .anisotropy_uv = gmat.anisotropy_uv,
            .transmission = gmat.transmission,
            .ior = gmat.ior,
            .thickness = gmat.thickness,
            .specular_factor = gmat.specular_factor,
            .specular_color = gmat.specular_color,
            .anisotropy = gmat.anisotropy,
            .anisotropy_rotation = gmat.anisotropy_rotation,
        };
    }

    /// Reloads GPU residency for `scene` after the caller has observed a lost device.
    /// The previous GPU handles are released first. Simulation state is left to the caller.
    pub fn recoverAfterDeviceLoss(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        scene: assets.AssetHandle,
    ) !void {
        self.releaseScene(asset_svc, mat_reg, scene);
        try self.uploadScene(asset_svc, mat_reg, scene);
    }

    fn resolveSceneImageForTexture(
        asset_svc: *const assets.AssetService,
        scene_handle: assets.AssetHandle,
        gtex: *const gltf.GltfTexture,
    ) ?*const gltf.GltfImage {
        const src_idx = gtex.source orelse return null;
        const gscene = asset_svc.getTyped(gltf.GltfScene, scene_handle) orelse return null;
        if (src_idx >= gscene.images.len) return null;
        return &gscene.images[src_idx];
    }

    fn inferTextureColorSpace(gscene: *const gltf.GltfScene, tex_index: usize) ColorSpace {
        for (gscene.materials) |mat| {
            if (mat.normal_tex == tex_index or mat.metallic_roughness_tex == tex_index or mat.occlusion_tex == tex_index or
                mat.transmission_tex == tex_index or mat.anisotropy_tex == tex_index or mat.specular_tex == tex_index)
            {
                return .linear;
            }
        }
        return .srgb;
    }

    fn resolveSceneTextureId(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        scene_handle: ?assets.AssetHandle,
        tex_index: ?usize,
        color_space: ColorSpace,
    ) !u64 {
        const sc_h = scene_handle orelse return 0;
        const ti = tex_index orelse return 0;
        var buf: [64]u8 = undefined;
        const label = std.fmt.bufPrint(&buf, "Texture{d}", .{ti}) catch return 0;
        const tex_sub = asset_svc.getSubAsset(sc_h, label) orelse return 0;
        const gtex = asset_svc.getTyped(gltf.GltfTexture, tex_sub) orelse return error.InvalidAssetHandle;
        const image_opt = resolveSceneImageForTexture(asset_svc, sc_h, gtex);
        const tex_id = try self.registerTextureWithImage(asset_svc, tex_sub, image_opt, color_space);
        try self.scene_by_asset.put(self.allocator, @bitCast(tex_sub), sc_h);
        return tex_id;
    }

    /// Converts `gmat` into a `pbr.StandardMaterial` and remaps any glTF texture indices
    /// through `scene_handle`'s `#Texture{i}` sub-assets to unique runtime GPU texture IDs.
    pub fn toStandardMaterialForScene(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        scene_handle: ?assets.AssetHandle,
        gmat: *const gltf.GltfMaterial,
    ) !pbr.StandardMaterial {
        var std_mat = toStandardMaterial(gmat);
        std_mat.base_color_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.base_color_tex, .srgb);
        std_mat.metallic_roughness_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.metallic_roughness_tex, .linear);
        std_mat.normal_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.normal_tex, .linear);
        std_mat.ao_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.occlusion_tex, .linear);
        std_mat.emissive_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.emissive_tex, .srgb);
        std_mat.specular_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.specular_tex, .linear);
        std_mat.specular_color_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.specular_color_tex, .srgb);
        std_mat.transmission_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.transmission_tex, .linear);
        std_mat.anisotropy_tex = try self.resolveSceneTextureId(asset_svc, scene_handle, gmat.anisotropy_tex, .linear);
        return std_mat;
    }

    fn registerTextureWithImage(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        tex_asset_handle: assets.AssetHandle,
        image_opt: ?*const gltf.GltfImage,
        color_space: ColorSpace,
    ) !u64 {
        const cache_key: TextureCacheKey = .{ .asset = tex_asset_handle, .color_space = color_space };
        const cur_ver = asset_svc.getVersion(tex_asset_handle) orelse 0;
        if (self.texture_by_asset.get(cache_key)) |existing| {
            if (self.gpu_hooks) |hooks| {
                const prev_ver = self.texture_versions.get(cache_key);
                const needs_reupload = !self.gpu_texture_handles.contains(existing) or
                    (prev_ver != null and prev_ver.? != cur_ver);
                if (needs_reupload) {
                    const gtex = asset_svc.getTyped(gltf.GltfTexture, tex_asset_handle) orelse return error.InvalidAssetHandle;
                    const old_gpu_h = self.gpu_texture_handles.get(existing);
                    if (old_gpu_h == null) {
                        try self.gpu_texture_handles.ensureUnusedCapacity(self.allocator, 1);
                    }
                    try self.texture_versions.ensureUnusedCapacity(self.allocator, 1);
                    const gpu_h = try hooks.upload_texture(hooks.context, gtex, image_opt, color_space);
                    self.gpu_texture_handles.putAssumeCapacity(existing, gpu_h);
                    self.texture_versions.putAssumeCapacity(cache_key, cur_ver);
                    if (old_gpu_h) |old_h| hooks.destroy_texture(hooks.context, old_h);
                }
            } else {
                try self.texture_versions.put(self.allocator, cache_key, cur_ver);
            }
            return existing;
        }

        const gtex = asset_svc.getTyped(gltf.GltfTexture, tex_asset_handle) orelse return error.InvalidAssetHandle;
        const tex_id = BRIDGE_ID_NAMESPACE_BIT | self.next_texture_id;

        if (self.gpu_hooks != null) {
            try self.gpu_texture_handles.ensureUnusedCapacity(self.allocator, 1);
        }
        try self.texture_by_asset.ensureUnusedCapacity(self.allocator, 1);
        try self.texture_color_spaces.ensureUnusedCapacity(self.allocator, 1);
        try self.asset_by_texture.ensureUnusedCapacity(self.allocator, 1);
        try self.texture_versions.ensureUnusedCapacity(self.allocator, 1);

        if (self.gpu_hooks) |hooks| {
            const gpu_h = try hooks.upload_texture(hooks.context, gtex, image_opt, color_space);
            self.gpu_texture_handles.putAssumeCapacity(tex_id, gpu_h);
        }

        self.next_texture_id += 1;
        self.texture_by_asset.putAssumeCapacity(cache_key, tex_id);
        self.texture_color_spaces.putAssumeCapacity(tex_id, color_space);
        self.asset_by_texture.putAssumeCapacity(tex_id, tex_asset_handle);
        self.texture_versions.putAssumeCapacity(cache_key, cur_ver);
        return tex_id;
    }

    /// Registers a `gltf.GltfTexture` sub-asset and assigns a unique runtime GPU texture ID.
    pub fn registerTexture(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        tex_asset_handle: assets.AssetHandle,
    ) !u64 {
        return self.registerTextureWithImage(asset_svc, tex_asset_handle, null, .srgb);
    }

    /// Registers a `gltf.GltfMaterial` sub-asset in `mat_reg` with texture bindings
    /// resolved from `scene_handle` (when provided) and records the bidirectional mapping.
    /// If already registered, updates the existing `MaterialHandle` in place.
    pub fn registerMaterialForScene(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        scene_handle: ?assets.AssetHandle,
        mat_asset_handle: assets.AssetHandle,
    ) !pbr.MaterialHandle {
        const key: u64 = @bitCast(mat_asset_handle);
        const gmat = asset_svc.getTyped(gltf.GltfMaterial, mat_asset_handle) orelse return error.InvalidAssetHandle;
        const resolved_scene = scene_handle orelse self.scene_by_asset.get(key);
        const ver_opt = asset_svc.getVersion(mat_asset_handle);

        if (self.material_by_asset.get(key)) |existing| {
            const std_mat = try self.toStandardMaterialForScene(asset_svc, resolved_scene, gmat);
            if (ver_opt != null) {
                try self.asset_versions.ensureUnusedCapacity(self.allocator, 1);
            }
            if (!mat_reg.update(existing, std_mat)) return error.InvalidMaterialHandle;
            if (ver_opt) |ver| {
                self.asset_versions.putAssumeCapacity(key, ver);
            }
            return existing;
        }

        const std_mat = try self.toStandardMaterialForScene(asset_svc, resolved_scene, gmat);
        try self.material_by_asset.ensureUnusedCapacity(self.allocator, 1);
        try self.asset_by_material.ensureUnusedCapacity(self.allocator, 1);
        if (resolved_scene != null) {
            try self.scene_by_asset.ensureUnusedCapacity(self.allocator, 1);
        }
        if (ver_opt != null) {
            try self.asset_versions.ensureUnusedCapacity(self.allocator, 1);
        }

        const mat_h = try mat_reg.add(std_mat);
        self.material_by_asset.putAssumeCapacity(key, mat_h);
        self.asset_by_material.putAssumeCapacity(@bitCast(mat_h), mat_asset_handle);
        if (resolved_scene) |sc_h| {
            self.scene_by_asset.putAssumeCapacity(key, sc_h);
        }
        if (ver_opt) |ver| {
            self.asset_versions.putAssumeCapacity(key, ver);
        }
        return mat_h;
    }

    /// Registers a `gltf.GltfMaterial` sub-asset in `mat_reg` and records the bidirectional mapping.
    pub fn registerMaterial(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        mat_asset_handle: assets.AssetHandle,
    ) !pbr.MaterialHandle {
        return self.registerMaterialForScene(asset_svc, mat_reg, null, mat_asset_handle);
    }

    /// Registers a `gltf.MeshData` sub-asset and assigns a stable logical mesh ID.
    /// When `gpu_hooks` is bound, uploads the GPU mesh and maps `logical_id -> gpu_handle`.
    pub fn registerMesh(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        mesh_asset_handle: assets.AssetHandle,
    ) !u64 {
        return self.registerMeshWithSkin(asset_svc, mesh_asset_handle, null);
    }

    fn uploadMeshOrSkinned(
        hooks: GpuResourceHooks,
        asset_svc: *const assets.AssetService,
        gmesh: *const gltf.MeshData,
        skin_asset_handle: ?assets.AssetHandle,
    ) !u64 {
        if (skin_asset_handle) |sh| {
            if (hooks.upload_morph_mesh) |umm| {
                if (asset_svc.getTyped(GltfMeshAsset, sh)) |sma| {
                    if (sma.morph_targets != null and sma.mesh_data.vertices.len == gmesh.vertices.len) {
                        return try umm(hooks.context, gmesh, sma);
                    }
                }
            }
            if (hooks.upload_skinned_mesh) |usk| {
                if (asset_svc.getTyped(GltfMeshAsset, sh)) |sma| {
                    if (sma.joint_indices != null and sma.joint_weights != null) {
                        return try usk(hooks.context, gmesh, sma.joint_indices.?, sma.joint_weights.?);
                    }
                }
            }
        }
        return try hooks.upload_mesh(hooks.context, gmesh);
    }

    pub fn registerMeshWithSkin(
        self: *GltfRuntimeBridge,
        asset_svc: *const assets.AssetService,
        mesh_asset_handle: assets.AssetHandle,
        skin_asset_handle: ?assets.AssetHandle,
    ) !u64 {
        const key: u64 = @bitCast(mesh_asset_handle);
        if (skin_asset_handle) |sh| {
            try self.skin_by_mesh.put(self.allocator, key, sh);
        }
        const gmesh = asset_svc.getTyped(gltf.MeshData, mesh_asset_handle) orelse return error.InvalidAssetHandle;
        const cur_ver = asset_svc.getVersion(mesh_asset_handle) orelse 0;
        const bounds = MeshBounds{ .center = gmesh.bounds_center, .radius = gmesh.bounds_radius };

        if (self.mesh_by_asset.get(key)) |logical_id| {
            if (self.gpu_hooks) |hooks| {
                const prev_ver = self.asset_versions.get(key);
                const needs_reupload = !self.gpu_mesh_handles.contains(logical_id) or
                    (prev_ver != null and prev_ver.? != cur_ver);
                if (needs_reupload) {
                    const old_gpu_h = self.gpu_mesh_handles.get(logical_id);
                    if (old_gpu_h == null) {
                        try self.gpu_mesh_handles.ensureUnusedCapacity(self.allocator, 1);
                    }
                    try self.mesh_bounds.ensureUnusedCapacity(self.allocator, 1);
                    try self.asset_versions.ensureUnusedCapacity(self.allocator, 1);
                    const gpu_h = try uploadMeshOrSkinned(hooks, asset_svc, gmesh, skin_asset_handle);
                    self.gpu_mesh_handles.putAssumeCapacity(logical_id, gpu_h);
                    self.mesh_bounds.putAssumeCapacity(logical_id, bounds);
                    self.asset_versions.putAssumeCapacity(key, cur_ver);
                    if (old_gpu_h) |old_h| hooks.destroy_mesh(hooks.context, old_h);
                } else {
                    try self.mesh_bounds.put(self.allocator, logical_id, bounds);
                }
            } else {
                try self.mesh_bounds.ensureUnusedCapacity(self.allocator, 1);
                try self.asset_versions.ensureUnusedCapacity(self.allocator, 1);
                self.mesh_bounds.putAssumeCapacity(logical_id, bounds);
                self.asset_versions.putAssumeCapacity(key, cur_ver);
            }
            return logical_id;
        }

        const logical_id = BRIDGE_ID_NAMESPACE_BIT | self.next_mesh_id;

        if (self.gpu_hooks != null) {
            try self.gpu_mesh_handles.ensureUnusedCapacity(self.allocator, 1);
        }
        try self.mesh_by_asset.ensureUnusedCapacity(self.allocator, 1);
        try self.asset_by_mesh.ensureUnusedCapacity(self.allocator, 1);
        try self.mesh_bounds.ensureUnusedCapacity(self.allocator, 1);
        try self.asset_versions.ensureUnusedCapacity(self.allocator, 1);

        if (self.gpu_hooks) |hooks| {
            const gpu_h = try uploadMeshOrSkinned(hooks, asset_svc, gmesh, skin_asset_handle);
            self.gpu_mesh_handles.putAssumeCapacity(logical_id, gpu_h);
        }

        self.next_mesh_id += 1;
        self.mesh_by_asset.putAssumeCapacity(key, logical_id);
        self.asset_by_mesh.putAssumeCapacity(logical_id, mesh_asset_handle);
        self.mesh_bounds.putAssumeCapacity(logical_id, bounds);
        self.asset_versions.putAssumeCapacity(key, cur_ver);
        return logical_id;
    }

    fn registerSceneResources(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        scene_handle: assets.AssetHandle,
        mark_gpu_ready: bool,
    ) !void {
        const gscene = asset_svc.getTyped(gltf.GltfScene, scene_handle) orelse return error.InvalidAssetHandle;
        const scene_key: u64 = @bitCast(scene_handle);
        const was_uploaded = self.uploaded_scenes.contains(scene_key);
        try self.uploaded_scenes.put(self.allocator, scene_key, {});

        var uploaded_textures: std.ArrayList(TextureCacheKey) = .empty;
        defer uploaded_textures.deinit(self.allocator);
        var uploaded_materials: std.ArrayList(assets.AssetHandle) = .empty;
        defer uploaded_materials.deinit(self.allocator);
        var uploaded_meshes: std.ArrayList(assets.AssetHandle) = .empty;
        defer uploaded_meshes.deinit(self.allocator);
        var ready_assets: std.ArrayList(assets.AssetHandle) = .empty;
        defer ready_assets.deinit(self.allocator);

        var failed_sub: ?assets.AssetHandle = null;
        var succeeded = false;
        errdefer if (!succeeded) {
            for (uploaded_meshes.items) |sub_h| {
                const sub_key: u64 = @bitCast(sub_h);
                _ = self.scene_by_asset.remove(sub_key);
                _ = self.asset_versions.remove(sub_key);
                if (self.mesh_by_asset.fetchRemove(sub_key)) |kv| {
                    _ = self.asset_by_mesh.remove(kv.value);
                    _ = self.mesh_bounds.remove(kv.value);
                    if (self.gpu_mesh_handles.fetchRemove(kv.value)) |gpu_kv| {
                        if (self.gpu_hooks) |hooks| hooks.destroy_mesh(hooks.context, gpu_kv.value);
                    }
                }
                _ = asset_svc.setGpuState(sub_h, .cpu_only);
            }
            for (uploaded_materials.items) |sub_h| {
                const sub_key: u64 = @bitCast(sub_h);
                _ = self.scene_by_asset.remove(sub_key);
                _ = self.asset_versions.remove(sub_key);
                if (self.material_by_asset.fetchRemove(sub_key)) |kv| {
                    _ = self.asset_by_material.remove(@bitCast(kv.value));
                    _ = mat_reg.remove(kv.value);
                }
                _ = asset_svc.setGpuState(sub_h, .cpu_only);
            }
            for (uploaded_textures.items) |cache_key| {
                const sub_h = cache_key.asset;
                const sub_key: u64 = @bitCast(sub_h);
                _ = self.texture_versions.remove(cache_key);
                if (self.texture_by_asset.fetchRemove(cache_key)) |kv| {
                    _ = self.asset_by_texture.remove(kv.value);
                    _ = self.texture_color_spaces.remove(kv.value);
                    if (self.gpu_texture_handles.fetchRemove(kv.value)) |gpu_kv| {
                        if (self.gpu_hooks) |hooks| hooks.destroy_texture(hooks.context, gpu_kv.value);
                    }
                }
                const other_cs: ColorSpace = if (cache_key.color_space == .srgb) .linear else .srgb;
                if (!self.texture_by_asset.contains(.{ .asset = sub_h, .color_space = other_cs })) {
                    _ = self.scene_by_asset.remove(sub_key);
                    _ = asset_svc.setGpuState(sub_h, .cpu_only);
                }
            }
            if (!was_uploaded) {
                _ = self.uploaded_scenes.remove(scene_key);
            }
            if (mark_gpu_ready) {
                if (failed_sub) |fs| _ = asset_svc.setGpuState(fs, .gpu_failed);
                _ = asset_svc.setGpuState(scene_handle, .gpu_failed);
            }
        };

        var buf: [64]u8 = undefined;
        for (gscene.textures, 0..) |gtex, ti| {
            const label = std.fmt.bufPrint(&buf, "Texture{d}", .{ti}) catch continue;
            if (asset_svc.getSubAsset(scene_handle, label)) |tex_sub| {
                const tex_key: u64 = @bitCast(tex_sub);
                const tex_cs = inferTextureColorSpace(gscene, ti);
                const tex_cache_key: TextureCacheKey = .{ .asset = tex_sub, .color_space = tex_cs };
                const already_tracked = self.texture_by_asset.contains(tex_cache_key);
                const image_opt: ?*const gltf.GltfImage = if (gtex.source) |src_i|
                    if (src_i < gscene.images.len) &gscene.images[src_i] else null
                else
                    null;
                failed_sub = tex_sub;
                if (!already_tracked) try uploaded_textures.ensureUnusedCapacity(self.allocator, 1);
                try self.scene_by_asset.ensureUnusedCapacity(self.allocator, 1);
                try ready_assets.ensureUnusedCapacity(self.allocator, 1);
                _ = try self.registerTextureWithImage(asset_svc, tex_sub, image_opt, tex_cs);
                if (!already_tracked) uploaded_textures.appendAssumeCapacity(tex_cache_key);
                self.scene_by_asset.putAssumeCapacity(tex_key, scene_handle);
                ready_assets.appendAssumeCapacity(tex_sub);
                failed_sub = null;
            }
        }

        for (gscene.materials, 0..) |gmat, mi| {
            const label = std.fmt.bufPrint(&buf, "Material{d}", .{mi}) catch continue;
            if (asset_svc.getSubAsset(scene_handle, label)) |mat_sub| {
                const mat_key: u64 = @bitCast(mat_sub);
                const already_tracked = self.material_by_asset.contains(mat_key);
                const tex_slots = [_]struct { idx: ?usize, cs: ColorSpace }{
                    .{ .idx = gmat.base_color_tex, .cs = .srgb },
                    .{ .idx = gmat.emissive_tex, .cs = .srgb },
                    .{ .idx = gmat.metallic_roughness_tex, .cs = .linear },
                    .{ .idx = gmat.normal_tex, .cs = .linear },
                    .{ .idx = gmat.occlusion_tex, .cs = .linear },
                };
                var pre_exists: [5]bool = .{ false, false, false, false, false };
                var slot_keys: [5]?TextureCacheKey = .{ null, null, null, null, null };
                var tex_buf: [64]u8 = undefined;
                for (tex_slots, 0..) |slot, si| {
                    if (slot.idx) |ti| {
                        const tex_label = std.fmt.bufPrint(&tex_buf, "Texture{d}", .{ti}) catch continue;
                        if (asset_svc.getSubAsset(scene_handle, tex_label)) |tex_sub| {
                            const ck: TextureCacheKey = .{ .asset = tex_sub, .color_space = slot.cs };
                            slot_keys[si] = ck;
                            pre_exists[si] = self.texture_by_asset.contains(ck);
                        }
                    }
                }
                failed_sub = mat_sub;
                if (!already_tracked) try uploaded_materials.ensureUnusedCapacity(self.allocator, 1);
                try uploaded_textures.ensureUnusedCapacity(self.allocator, 5);
                try ready_assets.ensureUnusedCapacity(self.allocator, 1);
                errdefer for (slot_keys, pre_exists) |ck_opt, existed| {
                    if (!existed) {
                        if (ck_opt) |ck| {
                            if (self.texture_by_asset.contains(ck)) {
                                var dup = false;
                                for (uploaded_textures.items) |existing_ck| {
                                    if (std.meta.eql(existing_ck, ck)) {
                                        dup = true;
                                        break;
                                    }
                                }
                                if (!dup) uploaded_textures.appendAssumeCapacity(ck);
                            }
                        }
                    }
                };
                _ = try self.registerMaterialForScene(asset_svc, mat_reg, scene_handle, mat_sub);
                for (slot_keys, pre_exists) |ck_opt, existed| {
                    if (!existed) {
                        if (ck_opt) |ck| {
                            if (self.texture_by_asset.contains(ck)) {
                                var dup = false;
                                for (uploaded_textures.items) |existing_ck| {
                                    if (std.meta.eql(existing_ck, ck)) {
                                        dup = true;
                                        break;
                                    }
                                }
                                if (!dup) uploaded_textures.appendAssumeCapacity(ck);
                            }
                        }
                    }
                }
                if (!already_tracked) uploaded_materials.appendAssumeCapacity(mat_sub);
                ready_assets.appendAssumeCapacity(mat_sub);
                failed_sub = null;
            }
        }

        for (gscene.meshes, 0..) |mesh, mi| {
            for (0..mesh.primitives.len) |pi| {
                const label = std.fmt.bufPrint(&buf, "Mesh{d}/Primitive{d}", .{ mi, pi }) catch continue;
                if (asset_svc.getSubAsset(scene_handle, label)) |mesh_sub| {
                    const mesh_key: u64 = @bitCast(mesh_sub);
                    const already_tracked = self.mesh_by_asset.contains(mesh_key);
                    failed_sub = mesh_sub;
                    if (!already_tracked) try uploaded_meshes.ensureUnusedCapacity(self.allocator, 1);
                    try self.scene_by_asset.ensureUnusedCapacity(self.allocator, 1);
                    try ready_assets.ensureUnusedCapacity(self.allocator, 1);
                    var skin_buf: [64]u8 = undefined;
                    const skin_sub = if (std.fmt.bufPrint(&skin_buf, "Mesh{d}/Primitive{d}/Skin", .{ mi, pi })) |sl|
                        asset_svc.getSubAsset(scene_handle, sl)
                    else |_|
                        null;
                    _ = try self.registerMeshWithSkin(asset_svc, mesh_sub, skin_sub);
                    if (!already_tracked) uploaded_meshes.appendAssumeCapacity(mesh_sub);
                    self.scene_by_asset.putAssumeCapacity(mesh_key, scene_handle);
                    ready_assets.appendAssumeCapacity(mesh_sub);
                    failed_sub = null;
                }
            }
        }

        const target_state: assets.GpuResidencyState = if (mark_gpu_ready) .gpu_ready else .cpu_only;
        for (ready_assets.items) |sub_h| {
            _ = asset_svc.setGpuState(sub_h, target_state);
        }
        _ = asset_svc.setGpuState(scene_handle, target_state);
        succeeded = true;
    }

    /// Registers all textures, materials, and mesh primitives of `scene_handle` with
    /// GPU resource handles (via `gpu_hooks` when bound, or deterministic logical IDs headlessly),
    /// populates `mat_reg`, and marks the scene and its sub-assets `.gpu_ready` only when
    /// `gpu_hooks` is bound and all GPU uploads succeed (keeping `.cpu_only` headlessly, or
    /// rolling back and marking `.gpu_failed` on error).
    pub fn uploadScene(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        scene_handle: assets.AssetHandle,
    ) !void {
        try self.registerSceneResources(asset_svc, mat_reg, scene_handle, self.gpu_hooks != null);
    }

    fn releaseSceneSubAsset(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        sub_h: assets.AssetHandle,
    ) void {
        const sub_key: u64 = @bitCast(sub_h);
        _ = self.scene_by_asset.remove(sub_key);
        _ = self.asset_versions.remove(sub_key);
        _ = asset_svc.setGpuState(sub_h, .cpu_only);
        if (self.material_by_asset.fetchRemove(sub_key)) |kv| {
            _ = self.asset_by_material.remove(@bitCast(kv.value));
            _ = mat_reg.remove(kv.value);
        }
        if (self.mesh_by_asset.fetchRemove(sub_key)) |kv| {
            _ = self.asset_by_mesh.remove(kv.value);
            _ = self.mesh_bounds.remove(kv.value);
            if (self.gpu_mesh_handles.fetchRemove(kv.value)) |gpu_kv| {
                if (self.gpu_hooks) |hooks| hooks.destroy_mesh(hooks.context, gpu_kv.value);
            }
        }
        inline for ([_]ColorSpace{ .srgb, .linear }) |cs| {
            const cache_key: TextureCacheKey = .{ .asset = sub_h, .color_space = cs };
            _ = self.texture_versions.remove(cache_key);
            if (self.texture_by_asset.fetchRemove(cache_key)) |kv| {
                _ = self.asset_by_texture.remove(kv.value);
                _ = self.texture_color_spaces.remove(kv.value);
                if (self.gpu_texture_handles.fetchRemove(kv.value)) |gpu_kv| {
                    if (self.gpu_hooks) |hooks| hooks.destroy_texture(hooks.context, gpu_kv.value);
                }
            }
        }
    }

    /// Releases all runtime materials, meshes, and textures associated with `scene_handle`,
    /// invoking `gpu_hooks` destruction callbacks when bound and resetting live sub-assets
    /// back to `.cpu_only`. Uses fixed-size stack batches so release never fails on OOM.
    pub fn releaseScene(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        scene_handle: assets.AssetHandle,
    ) void {
        const scene_key: u64 = @bitCast(scene_handle);
        _ = self.uploaded_scenes.remove(scene_key);
        _ = asset_svc.setGpuState(scene_handle, .cpu_only);

        var batch: [64]assets.AssetHandle = undefined;
        while (true) {
            var count: usize = 0;
            var it = self.scene_by_asset.iterator();
            while (it.next()) |entry| {
                if (@as(u64, @bitCast(entry.value_ptr.*)) == scene_key) {
                    batch[count] = @bitCast(entry.key_ptr.*);
                    count += 1;
                    if (count == batch.len) break;
                }
            }
            if (count == 0) break;
            for (batch[0..count]) |sub_h| {
                self.releaseSceneSubAsset(asset_svc, mat_reg, sub_h);
            }
        }
    }

    pub fn getMaterialHandle(self: *const GltfRuntimeBridge, asset_handle: assets.AssetHandle) ?pbr.MaterialHandle {
        return self.material_by_asset.get(@bitCast(asset_handle));
    }

    pub fn getAssetForMaterial(self: *const GltfRuntimeBridge, mat_handle: pbr.MaterialHandle) ?assets.AssetHandle {
        return self.asset_by_material.get(@bitCast(mat_handle));
    }

    pub fn getMeshId(self: *const GltfRuntimeBridge, asset_handle: assets.AssetHandle) ?u64 {
        return self.mesh_by_asset.get(@bitCast(asset_handle));
    }

    pub fn getAssetForMesh(self: *const GltfRuntimeBridge, mesh_id: u64) ?assets.AssetHandle {
        return self.asset_by_mesh.get(mesh_id);
    }

    /// Returns the underlying GPU mesh handle for a logical `mesh_id`, if uploaded via `gpu_hooks`.
    pub fn getGpuMeshHandle(self: *const GltfRuntimeBridge, logical_mesh_id: u64) ?u64 {
        return self.gpu_mesh_handles.get(logical_mesh_id);
    }

    /// Returns the latest local bounding sphere for a logical `mesh_id`, if tracked.
    pub fn getMeshBounds(self: *const GltfRuntimeBridge, logical_mesh_id: u64) ?MeshBounds {
        return self.mesh_bounds.get(logical_mesh_id);
    }

    pub fn getTextureId(self: *const GltfRuntimeBridge, asset_handle: assets.AssetHandle) ?u64 {
        return self.texture_by_asset.get(.{ .asset = asset_handle, .color_space = .srgb }) orelse
            self.texture_by_asset.get(.{ .asset = asset_handle, .color_space = .linear });
    }

    pub fn getAssetForTexture(self: *const GltfRuntimeBridge, tex_id: u64) ?assets.AssetHandle {
        return self.asset_by_texture.get(tex_id);
    }

    /// Returns the underlying GPU texture handle for a logical `tex_id`, if uploaded via `gpu_hooks`.
    pub fn getGpuTextureHandle(self: *const GltfRuntimeBridge, logical_tex_id: u64) ?u64 {
        return self.gpu_texture_handles.get(logical_tex_id);
    }

    /// Marks `handle` as GPU-ready in `asset_svc`.
    pub fn markGpuReady(_: *GltfRuntimeBridge, asset_svc: *assets.AssetService, handle: assets.AssetHandle) bool {
        return asset_svc.setGpuState(handle, .gpu_ready);
    }

    /// Marks `handle` as CPU-only in `asset_svc`.
    pub fn markCpuOnly(_: *GltfRuntimeBridge, asset_svc: *assets.AssetService, handle: assets.AssetHandle) bool {
        return asset_svc.setGpuState(handle, .cpu_only);
    }

    /// Returns `true` when `handle`'s GPU residency state is `.gpu_ready`.
    pub fn isGpuReady(_: *const GltfRuntimeBridge, asset_svc: *const assets.AssetService, handle: assets.AssetHandle) bool {
        return asset_svc.getGpuState(handle) == .gpu_ready;
    }

    /// Processes asset lifecycle events, updating or removing tracked materials/meshes/textures,
    /// preserving logical mesh IDs and `MaterialHandle`s across hot reloads while replacing
    /// underlying GPU handles via `gpu_hooks`.
    pub fn processEvents(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
        evs: []const assets.AssetEvent,
    ) void {
        for (evs) |ev| {
            const key: u64 = @bitCast(ev.handle);
            switch (ev.kind) {
                .modified, .invalidated => {
                    self.invalidateSceneClips(ev.handle);
                    if (self.material_by_asset.get(key)) |mat_h| {
                        if (asset_svc.getTyped(gltf.GltfMaterial, ev.handle)) |gmat| {
                            const sc_h = self.scene_by_asset.get(key);
                            if (self.toStandardMaterialForScene(asset_svc, sc_h, gmat)) |std_mat| {
                                const ver_opt = asset_svc.getVersion(ev.handle);
                                var ver_reserved = true;
                                if (ver_opt != null) {
                                    self.asset_versions.ensureUnusedCapacity(self.allocator, 1) catch {
                                        ver_reserved = false;
                                    };
                                }
                                if (ver_reserved and mat_reg.update(mat_h, std_mat)) {
                                    if (ver_opt) |ver| {
                                        self.asset_versions.putAssumeCapacity(key, ver);
                                    }
                                    _ = asset_svc.setGpuState(ev.handle, if (self.gpu_hooks != null) .gpu_ready else .cpu_only);
                                } else {
                                    _ = asset_svc.setGpuState(ev.handle, .gpu_failed);
                                }
                            } else |_| {
                                _ = asset_svc.setGpuState(ev.handle, .gpu_failed);
                            }
                        } else {
                            _ = asset_svc.setGpuState(ev.handle, .cpu_only);
                        }
                        if (asset_svc.getGpuState(ev.handle) == .gpu_failed) {
                            self.reload_failure_count += 1;
                        } else {
                            self.reloaded_count += 1;
                        }
                    } else if (self.mesh_by_asset.get(key)) |logical_mesh_id| {
                        if (self.gpu_hooks) |hooks| {
                            const cur_ver = asset_svc.getVersion(ev.handle) orelse 0;
                            const prev_ver = self.asset_versions.get(key);
                            if (!self.gpu_mesh_handles.contains(logical_mesh_id) or (prev_ver != null and prev_ver.? != cur_ver)) {
                                if (asset_svc.getTyped(gltf.MeshData, ev.handle)) |gmesh| {
                                    const old_gpu_h = self.gpu_mesh_handles.get(logical_mesh_id);
                                    var reserved = true;
                                    if (old_gpu_h == null) {
                                        self.gpu_mesh_handles.ensureUnusedCapacity(self.allocator, 1) catch {
                                            reserved = false;
                                        };
                                    }
                                    if (reserved) {
                                        self.mesh_bounds.ensureUnusedCapacity(self.allocator, 1) catch {
                                            reserved = false;
                                        };
                                    }
                                    if (reserved) {
                                        self.asset_versions.ensureUnusedCapacity(self.allocator, 1) catch {
                                            reserved = false;
                                        };
                                    }
                                    if (!reserved) {
                                        _ = asset_svc.setGpuState(ev.handle, .gpu_failed);
                                    } else if (uploadMeshOrSkinned(hooks, asset_svc, gmesh, self.skin_by_mesh.get(key))) |new_gpu_h| {
                                        self.gpu_mesh_handles.putAssumeCapacity(logical_mesh_id, new_gpu_h);
                                        self.mesh_bounds.putAssumeCapacity(logical_mesh_id, .{
                                            .center = gmesh.bounds_center,
                                            .radius = gmesh.bounds_radius,
                                        });
                                        self.asset_versions.putAssumeCapacity(key, cur_ver);
                                        _ = asset_svc.setGpuState(ev.handle, .gpu_ready);
                                        if (old_gpu_h) |old_h| hooks.destroy_mesh(hooks.context, old_h);
                                    } else |_| {
                                        // Keep old_gpu_h and previous bounds intact on upload failure.
                                        _ = asset_svc.setGpuState(ev.handle, .gpu_failed);
                                    }
                                } else {
                                    _ = asset_svc.setGpuState(ev.handle, .cpu_only);
                                }
                            }
                        } else {
                            if (asset_svc.getTyped(gltf.MeshData, ev.handle)) |gmesh| {
                                self.mesh_bounds.put(self.allocator, logical_mesh_id, .{
                                    .center = gmesh.bounds_center,
                                    .radius = gmesh.bounds_radius,
                                }) catch {};
                            }
                            _ = asset_svc.setGpuState(ev.handle, .cpu_only);
                            if (asset_svc.getVersion(ev.handle)) |ver| {
                                self.asset_versions.put(self.allocator, key, ver) catch {};
                            }
                        }
                        if (asset_svc.getGpuState(ev.handle) == .gpu_failed) {
                            self.reload_failure_count += 1;
                        } else {
                            self.reloaded_count += 1;
                        }
                    } else if (self.texture_by_asset.contains(.{ .asset = ev.handle, .color_space = .srgb }) or
                        self.texture_by_asset.contains(.{ .asset = ev.handle, .color_space = .linear }))
                    {
                        if (self.gpu_hooks) |hooks| {
                            const cur_ver = asset_svc.getVersion(ev.handle) orelse 0;
                            if (asset_svc.getTyped(gltf.GltfTexture, ev.handle)) |gtex| {
                                const img_opt = if (self.scene_by_asset.get(key)) |sc_h|
                                    resolveSceneImageForTexture(asset_svc, sc_h, gtex)
                                else
                                    null;
                                var any_uploaded = false;
                                var any_failed = false;
                                inline for ([_]ColorSpace{ .srgb, .linear }) |cs| {
                                    const cache_key: TextureCacheKey = .{ .asset = ev.handle, .color_space = cs };
                                    if (self.texture_by_asset.get(cache_key)) |logical_tex_id| {
                                        const prev_ver = self.texture_versions.get(cache_key);
                                        if (!self.gpu_texture_handles.contains(logical_tex_id) or (prev_ver != null and prev_ver.? != cur_ver)) {
                                            const upload_cs = self.texture_color_spaces.get(logical_tex_id) orelse cs;
                                            const old_gpu_h = self.gpu_texture_handles.get(logical_tex_id);
                                            var reserved = true;
                                            if (old_gpu_h == null) {
                                                self.gpu_texture_handles.ensureUnusedCapacity(self.allocator, 1) catch {
                                                    reserved = false;
                                                };
                                            }
                                            if (reserved) {
                                                self.texture_versions.ensureUnusedCapacity(self.allocator, 1) catch {
                                                    reserved = false;
                                                };
                                            }
                                            if (!reserved) {
                                                any_failed = true;
                                            } else if (hooks.upload_texture(hooks.context, gtex, img_opt, upload_cs)) |new_gpu_h| {
                                                self.gpu_texture_handles.putAssumeCapacity(logical_tex_id, new_gpu_h);
                                                self.texture_versions.putAssumeCapacity(cache_key, cur_ver);
                                                any_uploaded = true;
                                                if (old_gpu_h) |old_h| hooks.destroy_texture(hooks.context, old_h);
                                            } else |_| {
                                                // Keep old_gpu_h intact on upload failure.
                                                any_failed = true;
                                            }
                                        }
                                    }
                                }
                                if (any_failed) {
                                    _ = asset_svc.setGpuState(ev.handle, .gpu_failed);
                                } else if (any_uploaded) {
                                    _ = asset_svc.setGpuState(ev.handle, .gpu_ready);
                                }
                            } else {
                                _ = asset_svc.setGpuState(ev.handle, .cpu_only);
                            }
                        } else {
                            _ = asset_svc.setGpuState(ev.handle, .cpu_only);
                            if (asset_svc.getVersion(ev.handle)) |ver| {
                                inline for ([_]ColorSpace{ .srgb, .linear }) |cs| {
                                    const cache_key: TextureCacheKey = .{ .asset = ev.handle, .color_space = cs };
                                    if (self.texture_by_asset.contains(cache_key)) {
                                        self.texture_versions.put(self.allocator, cache_key, ver) catch {};
                                    }
                                }
                            }
                        }
                        if (asset_svc.getGpuState(ev.handle) == .gpu_failed) {
                            self.reload_failure_count += 1;
                        } else {
                            self.reloaded_count += 1;
                        }
                    } else if (self.uploaded_scenes.contains(key)) {
                        self.registerSceneResources(asset_svc, mat_reg, ev.handle, self.gpu_hooks != null) catch {
                            self.reload_failure_count += 1;
                            continue;
                        };
                        if (asset_svc.getGpuState(ev.handle) == .gpu_failed) {
                            self.reload_failure_count += 1;
                        } else {
                            self.reloaded_count += 1;
                        }
                    }
                },
                .removed => {
                    _ = self.scene_by_asset.remove(key);
                    _ = self.asset_versions.remove(key);
                    self.invalidateSceneClips(ev.handle);
                    if (self.material_by_asset.fetchRemove(key)) |kv| {
                        _ = self.asset_by_material.remove(@bitCast(kv.value));
                        _ = mat_reg.remove(kv.value);
                        self.removed_count += 1;
                    } else if (self.mesh_by_asset.fetchRemove(key)) |kv| {
                        _ = self.asset_by_mesh.remove(kv.value);
                        _ = self.mesh_bounds.remove(kv.value);
                        _ = self.skin_by_mesh.remove(key);
                        if (self.gpu_mesh_handles.fetchRemove(kv.value)) |gpu_kv| {
                            if (self.gpu_hooks) |hooks| hooks.destroy_mesh(hooks.context, gpu_kv.value);
                        }
                        self.removed_count += 1;
                    } else if (self.texture_by_asset.contains(.{ .asset = ev.handle, .color_space = .srgb }) or
                        self.texture_by_asset.contains(.{ .asset = ev.handle, .color_space = .linear }))
                    {
                        inline for ([_]ColorSpace{ .srgb, .linear }) |cs| {
                            const cache_key: TextureCacheKey = .{ .asset = ev.handle, .color_space = cs };
                            _ = self.texture_versions.remove(cache_key);
                            if (self.texture_by_asset.fetchRemove(cache_key)) |kv| {
                                _ = self.asset_by_texture.remove(kv.value);
                                _ = self.texture_color_spaces.remove(kv.value);
                                if (self.gpu_texture_handles.fetchRemove(kv.value)) |gpu_kv| {
                                    if (self.gpu_hooks) |hooks| hooks.destroy_texture(hooks.context, gpu_kv.value);
                                }
                            }
                        }
                        self.removed_count += 1;
                    } else if (self.uploaded_scenes.contains(key)) {
                        self.releaseScene(asset_svc, mat_reg, ev.handle);
                        self.removed_count += 1;
                    }
                },
                .added, .loaded_with_dependencies, .failed => {},
            }
        }
    }

    /// Drains queued events from `asset_svc` and processes them.
    pub fn pollEvents(
        self: *GltfRuntimeBridge,
        asset_svc: *assets.AssetService,
        mat_reg: *pbr.MaterialRegistry,
    ) !usize {
        var drained: std.ArrayList(assets.AssetEvent) = .empty;
        defer drained.deinit(self.allocator);
        try asset_svc.drainEvents(&drained);
        self.processEvents(asset_svc, mat_reg, drained.items);
        return drained.items.len;
    }
};

test "glTF material codec preserves normal scale and occlusion strength" {
    const allocator = std.testing.allocator;
    const material = gltf.GltfMaterial{ .normal_scale = 0.35, .occlusion_strength = 0.65 };
    const bytes = try GltfMaterialCodec.encode(allocator, &material);
    defer allocator.free(bytes);
    const decoded = try GltfMaterialCodec.decode(allocator, bytes);
    defer GltfMaterialCodec.destroy(allocator, decoded);
    const result: *const gltf.GltfMaterial = @ptrCast(@alignCast(decoded));
    try std.testing.expectApproxEqAbs(material.normal_scale, result.normal_scale, 1e-6);
    try std.testing.expectApproxEqAbs(material.occlusion_strength, result.occlusion_strength, 1e-6);
    const legacy = try GltfMaterialCodec.decode(allocator, bytes[0 .. bytes.len - 8]);
    defer GltfMaterialCodec.destroy(allocator, legacy);
    const legacy_mat: *const gltf.GltfMaterial = @ptrCast(@alignCast(legacy));
    try std.testing.expectEqual(@as(f32, 1), legacy_mat.normal_scale);
    try std.testing.expectEqual(@as(f32, 1), legacy_mat.occlusion_strength);
    try std.testing.expectError(error.InvalidCookedAsset, GltfMaterialCodec.decode(allocator, bytes[0 .. bytes.len - 1]));
}

test "cooked mesh decoding rejects indices that point past the vertex array" {
    const allocator = std.testing.allocator;
    const vertex = gltf.Vertex3D{ .x = 0, .y = 0, .z = 0, .nx = 0, .ny = 1, .nz = 0, .u = 0, .v = 0 };
    var vertices = [_]gltf.Vertex3D{ vertex, vertex, vertex };
    var indices = [_]u32{ 0, 1, 2 };
    const mesh = gltf.MeshData{ .allocator = allocator, .vertices = &vertices, .indices = &indices, .bounds_center = .{ 0, 0, 0 }, .bounds_radius = 1 };
    const bytes = try MeshDataCodec.encode(allocator, &mesh);
    defer allocator.free(bytes);
    const good = try MeshDataCodec.decode(allocator, bytes);
    MeshDataCodec.destroy(allocator, good);
    // A stale or corrupted cache entry whose last index is out of range must not reach the GPU or CPU users.
    std.mem.writeInt(u32, bytes[bytes.len - 4 ..][0..4], 3, .little);
    try std.testing.expectError(error.InvalidCookedAsset, MeshDataCodec.decode(allocator, bytes));
}

test "glTF material codec refuses texture indices that a u32 cannot hold" {
    const allocator = std.testing.allocator;
    // The importer keeps any non-negative texture index (an unknown one just resolves to no texture).
    var scene = try gltf.loadGltfSceneFromMemory(allocator,
        \\{ "asset": { "version": "2.0" }, "materials": [{ "emissiveTexture": { "index": 4294967296 } }] }
    , null);
    defer scene.deinit();
    try std.testing.expectEqual(@as(?usize, 4294967296), scene.materials[0].emissive_tex);
    try std.testing.expectError(error.InvalidTextureIndex, GltfMaterialCodec.encode(allocator, &scene.materials[0]));
    // The largest u32 is the "no texture" marker, so it cannot round-trip either.
    const marker = gltf.GltfMaterial{ .normal_tex = std.math.maxInt(u32) };
    try std.testing.expectError(error.InvalidTextureIndex, GltfMaterialCodec.encode(allocator, &marker));
}
