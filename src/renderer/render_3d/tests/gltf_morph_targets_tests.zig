//! glTF morph target displacement import (`primitive.targets`): dense, sparse and normalized-integer
//! accessors, the 64-target cap, `GltfMeshAsset` propagation, the GPU displacement buffer layout and the
//! CPU reference deformation used to check the vertex-shader math.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const window = @import("window");
const graphics = @import("graphics");
const scene = @import("scene");
const camera = @import("camera");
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
/// `extra_targets` appends further copies of target 0 to exercise the import cap; `two_primitives`
/// duplicates the primitive so the node spawns one child entity per primitive.
fn morphTargetsGltfWith(extra_targets: usize, two_primitives: bool) ![]u8 {
    const bin = morphTargetsBin();
    const b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.len));
    defer testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, &bin);

    var targets: std.ArrayList(u8) = .empty;
    defer targets.deinit(testing.allocator);
    try targets.appendSlice(testing.allocator, "{ \"POSITION\": 2, \"NORMAL\": 3 }, { \"POSITION\": 4, \"NORMAL\": 5 }");
    for (0..extra_targets) |_| try targets.appendSlice(testing.allocator, ", { \"POSITION\": 2 }");
    const prim = try std.fmt.allocPrint(testing.allocator, "{{ \"attributes\": {{ \"POSITION\": 0, \"NORMAL\": 1 }}, \"targets\": [{s}] }}", .{targets.items});
    defer testing.allocator.free(prim);
    const prims = try std.fmt.allocPrint(testing.allocator, "{s}{s}{s}", .{ prim, if (two_primitives) ", " else "", if (two_primitives) prim else "" });
    defer testing.allocator.free(prims);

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
        \\  "meshes": [{{ "weights": [0.5, 1.0], "primitives": [{s}] }}],
        \\  "scene": 0,
        \\  "scenes": [{{ "nodes": [0] }}],
        \\  "nodes": [{{ "name": "Face", "mesh": 0 }}]
        \\}}
    , .{ b64, bin.len, prims });
}

fn morphTargetsGltf(extra_targets: usize) ![]u8 {
    return morphTargetsGltfWith(extra_targets, false);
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

/// Line-for-line Zig mirror of `applyMorphTargets` in `pbr_skinned_morph_vs.wgsl`, reading the packed buffer.
fn shaderMorph(deltas: []const [4]f32, weights: []const f32, weight_offset: u32, weight_count: u32, vertex_index: u32, pos: [3]f32, normal: [3]f32) [2][3]f32 {
    var out = [2][3]f32{ pos, normal };
    const header = [2]u32{ @bitCast(deltas[0][0]), @bitCast(deltas[0][1]) };
    const vertex_count = header[1];
    if (weight_count == 0 or vertex_index >= vertex_count) return out;
    const target_count = @min(header[0], weight_count);
    var t: u32 = 0;
    while (t < target_count) : (t += 1) {
        const w = weights[weight_offset + t];
        if (w != 0.0) {
            const base = 1 + (t * vertex_count + vertex_index) * 2;
            for (0..3) |c| {
                out[0][c] += w * deltas[base][c];
                out[1][c] += w * deltas[base + 1][c];
            }
        }
    }
    return out;
}

test "the shader's packed-buffer indexing reproduces applyMorphTargetsCpu" {
    const src = try morphTargetsGltf(0);
    defer testing.allocator.free(src);
    var sc = try gltf.loadGltfSceneFromMemory(testing.allocator, src, &.{});
    defer sc.deinit();
    const prim = sc.meshes[0].primitives[0];
    const mt = &prim.morph_targets.?;
    var packed_buf: [13][4]f32 = undefined;
    mt.packGpuDisplacements(&packed_buf);

    // Weights live at an offset inside a frame-wide weight buffer, as in the renderer.
    const frame_weights = [_]f32{ 9, 9, 9, 0.5, 1.0, 9 };
    var expected: [3]gltf.Vertex3D = undefined;
    gltf.applyMorphTargetsCpu(prim.mesh_data.vertices, mt, frame_weights[3..5], &expected);
    for (prim.mesh_data.vertices, 0..) |v, vi| {
        const r = shaderMorph(&packed_buf, &frame_weights, 3, 2, @intCast(vi), .{ v.x, v.y, v.z }, .{ v.nx, v.ny, v.nz });
        try expectVec3(.{ expected[vi].x, expected[vi].y, expected[vi].z }, r[0]);
        const len = @sqrt(r[1][0] * r[1][0] + r[1][1] * r[1][1] + r[1][2] * r[1][2]);
        try expectVec3(.{ expected[vi].nx, expected[vi].ny, expected[vi].nz }, .{ r[1][0] / len, r[1][1] / len, r[1][2] / len });
    }
    // A zero weight count (meshes drawn without weights) and out-of-range vertices are untouched.
    const v0 = prim.mesh_data.vertices[2];
    try testing.expectEqual([2][3]f32{ .{ v0.x, v0.y, v0.z }, .{ v0.nx, v0.ny, v0.nz } }, shaderMorph(&packed_buf, &frame_weights, 3, 0, 2, .{ v0.x, v0.y, v0.z }, .{ v0.nx, v0.ny, v0.nz }));
    try testing.expectEqual([2][3]f32{ .{ 1, 2, 3 }, .{ 0, 0, 1 } }, shaderMorph(&packed_buf, &frame_weights, 3, 2, 3, .{ 1, 2, 3 }, .{ 0, 0, 1 }));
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

test "spawnGltfScene binds multi-primitive morph meshes to the node's MorphWeights" {
    const src = try morphTargetsGltfWith(0, true);
    defer testing.allocator.free(src);

    var app = engine.App.init(testing.allocator, .{});
    defer app.deinit();
    try app.registerModule(animation.module());
    try app.initialize();
    var mem_src = assets.MemoryAssetSource.init(testing.allocator);
    defer mem_src.deinit();
    try mem_src.put("models/morph2.gltf", src);
    var svc = assets.AssetService.init(testing.allocator);
    defer svc.deinit();
    try svc.registerSource(mem_src.descriptor("mem", "memory", 100, 0));
    try render_3d.registerGltfLoaders(&svc, render_3d.MODULE_OWNER_ID);
    var bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
    defer bridge.deinit();
    const scene_h = try svc.load(gltf.GltfScene, "memory://models/morph2.gltf");
    var inst = try render_3d.spawnGltfScene(testing.allocator, &app.world, &svc, &bridge, scene_h.raw, .{});
    defer inst.deinit(&app.world, &svc);

    // The two primitive entities are ready before the node that owns them.
    try testing.expectEqual(inst.entities.len, try inst.announceReady(&app.world, &app.observers, .{}));
    for (inst.entities) |entity| try testing.expect(app.world.has(entity, scene.ready.Ready));

    const face = inst.getNodeEntity(0).?;
    const mw = app.world.getConst(face, animation.MorphWeights).?;
    try testing.expectEqualSlices(f32, &.{ 0.5, 1.0 }, mw.slice());

    var bound: usize = 0;
    var q = try app.world.query(.{ .read = .{ render_3d.MeshRef, render_3d.MorphWeightsBinding } });
    defer q.deinit();
    while (q.next()) |row| {
        try testing.expectEqual(face, row.read(render_3d.MorphWeightsBinding).source);
        bound += 1;
    }
    try testing.expectEqual(@as(usize, 2), bound);
}

const MorphCapture = struct {
    const Submission = struct {
        mesh_asset: u64,
        shadow: bool,
        weights: ?animation.MorphWeights,
    };

    pending: ?animation.MorphWeights = null,
    submissions: [8]Submission = undefined,
    count: usize = 0,
    empty_calls: usize = 0,

    fn self_(ctx: *anyopaque) *MorphCapture {
        return @ptrCast(@alignCast(ctx));
    }
    fn beginPbrFrame(_: *anyopaque, _: *const render_3d.pbr.ExtractedPbrFrame) anyerror!void {}
    fn endPbrFrame(_: *anyopaque) anyerror!void {}
    fn record(self: *MorphCapture, mesh_asset: u64, shadow: bool) void {
        self.submissions[self.count] = .{ .mesh_asset = mesh_asset, .shadow = shadow, .weights = self.pending };
        self.count += 1;
        self.pending = null;
    }
    fn submitLitMesh(ctx: *anyopaque, _: u64, mesh_asset: u64, _: [16]f32, _: [16]f32, _: render_3d.pbr.StandardMaterial, _: [4]f32) anyerror!void {
        self_(ctx).record(mesh_asset, false);
    }
    fn submitShadowCaster(ctx: *anyopaque, mesh_asset: u64, _: [16]f32) anyerror!void {
        self_(ctx).record(mesh_asset, true);
    }
    fn setMorphWeights(ctx: *anyopaque, weights: []const f32) void {
        const self = self_(ctx);
        if (weights.len == 0) self.empty_calls += 1;
        self.pending = animation.MorphWeights.fromSlice(weights);
    }
    fn find(self: *const MorphCapture, mesh_asset: u64) ?Submission {
        for (self.submissions[0..self.count]) |sub| if (sub.mesh_asset == mesh_asset) return sub;
        return null;
    }
};

test "extract3DSystem forwards MorphWeights from the draw, its binding source and its skeleton" {
    var app = engine.App.init(testing.allocator, .{ .max_frames = 1 });
    defer app.deinit();
    try app.registerModule(window.module());
    try app.registerModule(graphics.module());
    try app.registerModule(camera.module());
    try app.registerModule(render_3d.module());
    try app.initialize();

    const svc = app.resources.get(render_3d.Render3DService).?;
    var capture = MorphCapture{};
    svc.setPbrBackend(.{
        .ctx = &capture,
        .beginPbrFrame = MorphCapture.beginPbrFrame,
        .submitLitMesh = MorphCapture.submitLitMesh,
        .submitShadowCaster = MorphCapture.submitShadowCaster,
        .endPbrFrame = MorphCapture.endPbrFrame,
        .setMorphWeights = MorphCapture.setMorphWeights,
    });

    const cam = try app.world.spawn();
    try app.world.set(cam, camera.Camera, .{ .order = 0 });
    try app.world.set(cam, camera.Projection, .{ .perspective = .{} });
    try app.world.set(cam, camera.CameraPose, camera.CameraPose.lookAt(.{ 0, 0, 5 }, .{ 0, 0, 0 }, .{ 0, 1, 0 }));

    // Own weights.
    const own = try app.world.spawn();
    try app.world.set(own, render_3d.Transform3D, .{});
    try app.world.set(own, render_3d.MeshRef, .{ .mesh_asset = 1, .bounds_radius = 0.5, .bounds_override = true });
    try app.world.set(own, animation.MorphWeights, animation.MorphWeights.fromSlice(&.{ 0.25, 0.75 }));

    // Weights on a separate node, reached through MorphWeightsBinding.
    const node = try app.world.spawn();
    try app.world.set(node, animation.MorphWeights, animation.MorphWeights.fromSlice(&.{1.0}));
    const bound = try app.world.spawn();
    try app.world.set(bound, render_3d.Transform3D, .{ .position = .{ 0.5, 0, 0 } });
    try app.world.set(bound, render_3d.MeshRef, .{ .mesh_asset = 2, .bounds_radius = 0.5, .bounds_override = true });
    try app.world.set(bound, render_3d.MorphWeightsBinding, .{ .source = node });

    // Weights on the skeleton of a skinned primitive.
    const skeleton = try app.world.spawn();
    try app.world.set(skeleton, animation.MorphWeights, animation.MorphWeights.fromSlice(&.{ 0.0, 0.5, 1.0 }));
    const skinned = try app.world.spawn();
    try app.world.set(skinned, render_3d.Transform3D, .{ .position = .{ -0.5, 0, 0 } });
    try app.world.set(skinned, render_3d.MeshRef, .{ .mesh_asset = 3, .bounds_radius = 0.5, .bounds_override = true });
    try app.world.set(skinned, scene.skin.SkinBinding, .{ .skeleton = skeleton });

    // No morph weights at all, and an empty weight set: neither calls setMorphWeights.
    const plain = try app.world.spawn();
    try app.world.set(plain, render_3d.Transform3D, .{ .position = .{ 0, 0.5, 0 } });
    try app.world.set(plain, render_3d.MeshRef, .{ .mesh_asset = 4, .bounds_radius = 0.5, .bounds_override = true });
    const empty = try app.world.spawn();
    try app.world.set(empty, render_3d.Transform3D, .{ .position = .{ 0, -0.5, 0 } });
    try app.world.set(empty, render_3d.MeshRef, .{ .mesh_asset = 5, .bounds_radius = 0.5, .bounds_override = true });
    try app.world.set(empty, animation.MorphWeights, .{});

    // Behind the camera: culled, so it is submitted only as a shadow caster.
    const caster = try app.world.spawn();
    try app.world.set(caster, render_3d.Transform3D, .{ .position = .{ 0, 0, 50 } });
    try app.world.set(caster, render_3d.MeshRef, .{ .mesh_asset = 6, .bounds_radius = 0.5, .bounds_override = true });
    try app.world.set(caster, animation.MorphWeights, animation.MorphWeights.fromSlice(&.{0.5}));

    try app.tick(1.0 / 60.0);

    try testing.expectEqual(@as(usize, 6), capture.count);
    try testing.expectEqual(@as(usize, 0), capture.empty_calls);
    const s_own = capture.find(1).?;
    try testing.expect(!s_own.shadow);
    try testing.expectEqualSlices(f32, &.{ 0.25, 0.75 }, s_own.weights.?.slice());
    try testing.expectEqualSlices(f32, &.{1.0}, capture.find(2).?.weights.?.slice());
    try testing.expectEqualSlices(f32, &.{ 0.0, 0.5, 1.0 }, capture.find(3).?.weights.?.slice());
    try testing.expect(capture.find(4).?.weights == null);
    try testing.expect(capture.find(5).?.weights == null);
    const s_caster = capture.find(6).?;
    try testing.expect(s_caster.shadow);
    try testing.expectEqualSlices(f32, &.{0.5}, s_caster.weights.?.slice());

    // The extracted draw keeps its own copy of the weights.
    var found_copy = false;
    for (svc.extracted_draws.items) |draw| {
        if (draw.mesh_asset != 1) continue;
        try testing.expectEqualSlices(f32, &.{ 0.25, 0.75 }, draw.morph_weights.?.slice());
        found_copy = true;
    }
    try testing.expect(found_copy);
    try testing.expectEqualSlices(f32, &.{0.5}, svc.shadow_casters.items[0].morph_weights.?.slice());
}
