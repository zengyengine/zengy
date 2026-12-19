//! glTF morph target displacement import (`primitive.targets`): dense, sparse and normalized-integer
//! accessors, the 64-target cap, `GltfMeshAsset` propagation, the GPU displacement buffer layout and the
//! CPU reference deformation used to check the vertex-shader math.

const std = @import("std");
const testing = std.testing;
const assets = @import("assets");
const render_3d = @import("render_3d");
const gltf = render_3d.gltf;
const animation = render_3d.animation;

fn writeF32s(dst: []u8, values: []const f32) void {
    for (values, 0..) |v, i| std.mem.writeInt(u32, dst[i * 4 ..][0..4], @bitCast(v), .little);
}

/// Binary payload of `morphTargetsGltf`, see the accessor list there.
fn morphTargetsBin() [172]u8 {
    var bin: [172]u8 = @splat(0);
    writeF32s(bin[0..36], &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    writeF32s(bin[36..72], &.{ 0, 0, 1, 0, 0, 1, 0, 0, 1 });
    writeF32s(bin[72..108], &.{ 0, 0, 1, 0, 0, 2, 0, 0, 3 });
    writeF32s(bin[108..144], &.{ 1, 0, 0, 1, 0, 0, 1, 0, 0 });
    std.mem.writeInt(u16, bin[144..146], 2, .little);
    writeF32s(bin[148..160], &.{ 0.5, 0, 0 });
    // Normalized signed bytes with a 4-byte stride: (1, 0, 0), (0, 1, 0), (0, 0, -1).
    bin[160] = 127;
    bin[165] = 127;
    bin[170] = @bitCast(@as(i8, -127));
    return bin;
}

/// One triangle with two morph targets on node `Face`:
/// - target 0: dense float `POSITION` (+z by 1, 2, 3) and float `NORMAL` (+x);
/// - target 1: sparse `POSITION` without a buffer view (only vertex 2 moves by +0.5 x) and a
///   normalized signed byte `NORMAL`.
/// `extra_targets` appends further copies of target 0 to exercise the import cap.
fn morphTargetsGltf(extra_targets: usize) ![]u8 {
    const bin = morphTargetsBin();
    const b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.len));
    defer testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, &bin);

    var targets: std.ArrayList(u8) = .empty;
    defer targets.deinit(testing.allocator);
    try targets.appendSlice(testing.allocator, "{ \"POSITION\": 2, \"NORMAL\": 3 }, { \"POSITION\": 4, \"NORMAL\": 5 }");
    for (0..extra_targets) |_| try targets.appendSlice(testing.allocator, ", { \"POSITION\": 2 }");

    return std.fmt.allocPrint(testing.allocator,
        \\{{ "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 72, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 108, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 144, "byteLength": 2 }},
        \\    {{ "buffer": 0, "byteOffset": 148, "byteLength": 12 }},
        \\    {{ "buffer": 0, "byteOffset": 160, "byteLength": 12, "byteStride": 4 }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0] }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 2, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "bufferView": 3, "componentType": 5126, "count": 3, "type": "VEC3" }},
        \\    {{ "componentType": 5126, "count": 3, "type": "VEC3",
        \\       "sparse": {{ "count": 1, "indices": {{ "bufferView": 4, "componentType": 5123 }}, "values": {{ "bufferView": 5 }} }} }},
        \\    {{ "bufferView": 6, "componentType": 5120, "normalized": true, "count": 3, "type": "VEC3" }}
        \\  ],
        \\  "meshes": [{{ "weights": [0.5, 1.0], "primitives": [{{ "attributes": {{ "POSITION": 0, "NORMAL": 1 }},
        \\    "targets": [{s}] }}] }}],
        \\  "scene": 0,
        \\  "scenes": [{{ "nodes": [0] }}],
        \\  "nodes": [{{ "name": "Face", "mesh": 0 }}]
        \\}}
    , .{ b64, bin.len, targets.items });
}

fn expectVec3(expected: [3]f32, actual: [3]f32) !void {
    for (0..3) |c| try testing.expectApproxEqAbs(expected[c], actual[c], 1e-6);
}

test "glTF morph targets import dense, sparse and normalized displacements" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);
    var sc = try gltf.loadGltfSceneFromMemory(testing.allocator, src, &.{});
    defer sc.deinit();

    const prim = sc.meshes[0].primitives[0];
    try testing.expectEqual(@as(usize, 2), prim.morph_target_count);
    const mt = prim.morph_targets.?;
    try testing.expectEqual(@as(usize, 2), mt.target_count);
    try testing.expectEqual(@as(usize, 3), mt.vertex_count);
    try testing.expectEqual(@as(usize, 6), mt.positions.len);
    try testing.expectEqual(@as(usize, 6), mt.normals.len);

    // Target 0 (dense floats).
    try expectVec3(.{ 0, 0, 1 }, mt.positions[0]);
    try expectVec3(.{ 0, 0, 2 }, mt.positions[1]);
    try expectVec3(.{ 0, 0, 3 }, mt.positions[2]);
    for (mt.normals[0..3]) |n| try expectVec3(.{ 1, 0, 0 }, n);
    // Target 1: sparse positions over zeros, normalized byte normals.
    try expectVec3(.{ 0, 0, 0 }, mt.positions[3]);
    try expectVec3(.{ 0, 0, 0 }, mt.positions[4]);
    try expectVec3(.{ 0.5, 0, 0 }, mt.positions[5]);
    try expectVec3(.{ 1, 0, 0 }, mt.normals[3]);
    try expectVec3(.{ 0, 1, 0 }, mt.normals[4]);
    try expectVec3(.{ 0, 0, -1 }, mt.normals[5]);

    // The culling sphere grows by the largest displacement of each target (3 + 0.5).
    try testing.expectApproxEqAbs(@sqrt(@as(f32, 0.5)) + 3.5, prim.mesh_data.bounds_radius, 1e-5);
}

test "glTF morph targets past the 64-target cap are dropped at import" {
    try testing.expectEqual(animation.MorphWeights.MAX_WEIGHTS, gltf.MAX_MORPH_TARGETS);
    const src = try morphTargetsGltf(63);
    defer testing.allocator.free(src);
    var sc = try gltf.loadGltfSceneFromMemory(testing.allocator, src, &.{});
    defer sc.deinit();

    const prim = sc.meshes[0].primitives[0];
    try testing.expectEqual(@as(usize, 65), prim.morph_target_count);
    const mt = prim.morph_targets.?;
    try testing.expectEqual(gltf.MAX_MORPH_TARGETS, mt.target_count);
    try testing.expectEqual(gltf.MAX_MORPH_TARGETS * 3, mt.positions.len);
    try expectVec3(.{ 0, 0, 3 }, mt.positions[63 * 3 + 2]);
}

test "glTF morph target accessors with a wrong count or type are rejected" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);
    // Point target 0 at the 1-element sparse values view by rewriting its accessor to SCALAR.
    const bad = try std.mem.replaceOwned(u8, testing.allocator, src, "{ \"bufferView\": 3, \"componentType\": 5126, \"count\": 3, \"type\": \"VEC3\" }", "{ \"bufferView\": 3, \"componentType\": 5126, \"count\": 3, \"type\": \"SCALAR\" }");
    defer testing.allocator.free(bad);
    try testing.expect(!std.mem.eql(u8, src, bad));
    try testing.expectError(error.InvalidGltf, gltf.loadGltfSceneFromMemory(testing.allocator, bad, &.{}));

    // Unsigned normals are not a valid morph target encoding.
    const unsigned = try std.mem.replaceOwned(u8, testing.allocator, src, "\"componentType\": 5120, \"normalized\": true", "\"componentType\": 5121, \"normalized\": true");
    defer testing.allocator.free(unsigned);
    try testing.expectError(error.InvalidGltf, gltf.loadGltfSceneFromMemory(testing.allocator, unsigned, &.{}));
}

test "applyMorphTargetsCpu matches the expected deformed vertices" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);
    var sc = try gltf.loadGltfSceneFromMemory(testing.allocator, src, &.{});
    defer sc.deinit();
    const prim = sc.meshes[0].primitives[0];
    const mt = &prim.morph_targets.?;

    var out: [3]gltf.Vertex3D = undefined;
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, &.{ 0.5, 1.0 }, &out);
    try expectVec3(.{ 0, 0, 0.5 }, .{ out[0].x, out[0].y, out[0].z });
    try expectVec3(.{ 1, 0, 1.0 }, .{ out[1].x, out[1].y, out[1].z });
    try expectVec3(.{ 0.5, 1, 1.5 }, .{ out[2].x, out[2].y, out[2].z });
    // v0 normal: (0, 0, 1) + 0.5 * (1, 0, 0) + 1 * (1, 0, 0) = (1.5, 0, 1), renormalized.
    const len = @sqrt(@as(f32, 1.5 * 1.5 + 1.0));
    try expectVec3(.{ 1.5 / len, 0, 1.0 / len }, .{ out[0].nx, out[0].ny, out[0].nz });
    // v2 normal: (0, 0, 1) + 0.5 * (1, 0, 0) + 1 * (0, 0, -1) = (0.5, 0, 0) -> (1, 0, 0).
    try expectVec3(.{ 1, 0, 0 }, .{ out[2].nx, out[2].ny, out[2].nz });

    // Zero weights (and no weights) leave the mesh unchanged.
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, &.{}, &out);
    for (prim.mesh_data.vertices, out) |a, b| try testing.expectEqual(a, b);
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, &.{ 0, 0 }, &out);
    for (prim.mesh_data.vertices, out) |a, b| try testing.expectEqual(a, b);
    // Weights past target_count are ignored.
    var out_extra: [3]gltf.Vertex3D = undefined;
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, &.{ 0.5, 1.0, 7.0 }, &out_extra);
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, &.{ 0.5, 1.0 }, &out);
    for (out, out_extra) |a, b| try testing.expectEqual(a, b);
}

test "packGpuDisplacements writes a header and target-major position/normal pairs" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);
    var sc = try gltf.loadGltfSceneFromMemory(testing.allocator, src, &.{});
    defer sc.deinit();
    const mt = &sc.meshes[0].primitives[0].morph_targets.?;

    try testing.expectEqual(@as(usize, 1 + 2 * 3 * 2), mt.gpuDisplacementLen());
    var buf: [13][4]f32 = undefined;
    mt.packGpuDisplacements(&buf);
    try testing.expectEqual(@as(u32, 2), @as(u32, @bitCast(buf[0][0])));
    try testing.expectEqual(@as(u32, 3), @as(u32, @bitCast(buf[0][1])));
    // Target 1, vertex 2: slot 1 + (1 * 3 + 2) * 2.
    try testing.expectEqual([4]f32{ 0.5, 0, 0, 0 }, buf[11]);
    try testing.expectEqual([4]f32{ 0, 0, -1, 0 }, buf[12]);
    // Target 0, vertex 1.
    try testing.expectEqual([4]f32{ 0, 0, 2, 0 }, buf[3]);
    try testing.expectEqual([4]f32{ 1, 0, 0, 0 }, buf[4]);
}

const UploadCapture = struct {
    morph_uploads: usize = 0,
    plain_uploads: usize = 0,
    target_count: usize = 0,
    vertex_count: usize = 0,

    fn uploadMesh(ctx: *anyopaque, _: *const gltf.MeshData) anyerror!u64 {
        const self: *UploadCapture = @ptrCast(@alignCast(ctx));
        self.plain_uploads += 1;
        return 100 + self.plain_uploads;
    }
    fn uploadMorphMesh(ctx: *anyopaque, geometry: *const gltf.MeshData, asset: *const render_3d.GltfMeshAsset) anyerror!u64 {
        const self: *UploadCapture = @ptrCast(@alignCast(ctx));
        self.morph_uploads += 1;
        self.target_count = asset.morph_targets.?.target_count;
        self.vertex_count = geometry.vertices.len;
        return 200 + self.morph_uploads;
    }
    fn destroyMesh(_: *anyopaque, _: u64) void {}
    fn uploadTexture(_: *anyopaque, _: *const gltf.GltfTexture, _: ?*const gltf.GltfImage, _: render_3d.ColorSpace) anyerror!u64 {
        return 1;
    }
    fn destroyTexture(_: *anyopaque, _: u64) void {}
};

test "GltfMeshAsset sub-asset carries morph targets to the upload_morph_mesh hook" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);

    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/morph.gltf", src);
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);
    const scene_h = try svc.load(gltf.GltfScene, "memory://models/morph.gltf");

    const skin_sub = svc.getSubAsset(scene_h.raw, "Mesh0/Primitive0/Skin").?;
    const mesh_asset = svc.getTyped(render_3d.GltfMeshAsset, skin_sub).?;
    try testing.expectEqual(@as(u32, 2), mesh_asset.morph_target_count);
    const mt = mesh_asset.morph_targets.?;
    try testing.expectEqual(@as(usize, 2), mt.target_count);
    try expectVec3(.{ 0.5, 0, 0 }, mt.positions[5]);
    try expectVec3(.{ 0, 0, -1 }, mt.normals[5]);
    // The asset owns an independent copy of the scene's displacements.
    const scene_mt = svc.getTyped(gltf.GltfScene, scene_h.raw).?.meshes[0].primitives[0].morph_targets.?;
    try testing.expect(mt.positions.ptr != scene_mt.positions.ptr);

    var capture = UploadCapture{};
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    try bridge.setGpuHooks(.{
        .context = &capture,
        .upload_mesh = UploadCapture.uploadMesh,
        .destroy_mesh = UploadCapture.destroyMesh,
        .upload_texture = UploadCapture.uploadTexture,
        .destroy_texture = UploadCapture.destroyTexture,
        .upload_morph_mesh = UploadCapture.uploadMorphMesh,
    });
    const mesh_sub = svc.getSubAsset(scene_h.raw, "Mesh0/Primitive0").?;
    const logical = try bridge.registerMeshWithSkin(&svc, mesh_sub, skin_sub);
    try testing.expectEqual(@as(usize, 1), capture.morph_uploads);
    try testing.expectEqual(@as(usize, 0), capture.plain_uploads);
    try testing.expectEqual(@as(usize, 2), capture.target_count);
    try testing.expectEqual(@as(usize, 3), capture.vertex_count);
    try testing.expectEqual(@as(u64, 201), bridge.getGpuMeshHandle(logical).?);
    bridge.releaseAllGpuResources();
}
