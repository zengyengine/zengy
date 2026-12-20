//! Regression tests for glTF import bugs found in the 0.4 audit: primitive modes, quantized animation
//! outputs, node matrices that mirror or collapse an axis, and animation targets of nodes sharing a name;
//! plus the `AnimationRestPose` every animation target receives at spawn.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const scene = @import("scene");
const assets = @import("assets");
const render_3d = @import("render_3d");
const animation = render_3d.animation;
const gltf = render_3d.gltf;

/// Builds a `.gltf` document whose single buffer is `bin`, embedded as a base64 data URI.
fn gltfWithBuffer(bin: []const u8, body: []const u8) ![]u8 {
    const b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.len));
    defer testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, bin);
    return std.fmt.allocPrint(testing.allocator,
        \\{{ "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": {d} }}],
        \\{s}}}
    , .{ b64, bin.len, body });
}

fn writeF32s(dst: []u8, values: []const f32) void {
    for (values, 0..) |v, i| std.mem.writeInt(u32, dst[i * 4 ..][0..4], @bitCast(v), .little);
}

const quad_positions = [_]f32{ 0, 0, 0, 1, 0, 0, 0, 1, 0, 1, 1, 0 };

fn loadQuadWithMode(comptime mode: []const u8) !gltf.GltfScene {
    var bin: [48]u8 = undefined;
    writeF32s(&bin, &quad_positions);
    const src = try gltfWithBuffer(&bin,
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 48 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3" }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 }, "mode": 
    ++ mode ++ " }] }]");
    defer testing.allocator.free(src);
    return gltf.loadGltfSceneFromMemory(testing.allocator, src, null);
}

test "glTF TRIANGLE_STRIP primitives are converted to triangle lists" {
    var s = try loadQuadWithMode("5");
    defer s.deinit();
    // Strip triangle i is (v_i, v_{i+1+i%2}, v_{i+2-i%2}) per the glTF specification.
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 1, 3, 2 }, s.meshes[0].primitives[0].mesh_data.indices);
}

test "glTF TRIANGLE_FAN primitives are converted to triangle lists" {
    var s = try loadQuadWithMode("6");
    defer s.deinit();
    // Fan triangle i is (v_{i+1}, v_{i+2}, v_0) per the glTF specification.
    try testing.expectEqualSlices(u32, &.{ 1, 2, 0, 2, 3, 0 }, s.meshes[0].primitives[0].mesh_data.indices);
}

test "glTF primitives with an unknown mode are rejected" {
    try testing.expectError(error.InvalidGltf, loadQuadWithMode("7"));
}

test "glTF rotation outputs stored as normalized signed shorts load" {
    // Quantized exporters (gltfpack, KHR_mesh_quantization pipelines) store rotations as SHORT normalized.
    var bin: [24]u8 = @splat(0);
    writeF32s(bin[0..8], &.{ 0.0, 1.0 });
    const q = [_]i16{ 0, 0, 0, 32767, 0, -23170, 0, 23170 };
    for (q, 0..) |c, i| std.mem.writeInt(i16, bin[8 + i * 2 ..][0..2], c, .little);
    const src = try gltfWithBuffer(&bin,
        \\  "nodes": [{ "name": "Bone" }],
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 8 }, { "buffer": 0, "byteOffset": 8, "byteLength": 16 }],
        \\  "accessors": [
        \\    { "bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR" },
        \\    { "bufferView": 1, "componentType": 5122, "normalized": true, "count": 2, "type": "VEC4" }
        \\  ],
        \\  "animations": [{ "samplers": [{ "input": 0, "output": 1 }],
        \\    "channels": [{ "sampler": 0, "target": { "node": 0, "path": "rotation" } }] }]
    );
    defer testing.allocator.free(src);
    var s = try gltf.loadGltfSceneFromMemory(testing.allocator, src, null);
    defer s.deinit();
    const vals = s.animations[0].samplers[0].output_values;
    try testing.expectApproxEqAbs(@as(f32, 1.0), vals[3], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, -0.70711), vals[5], 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 0.70711), vals[7], 1e-4);
}

const Spawned = struct {
    mem_src: assets.MemoryAssetSource,
    svc: assets.AssetService,
    anim_svc: animation.AnimationService,
    bridge: render_3d.GltfRuntimeBridge,
    world: engine.World,
    inst: render_3d.SceneInstance,

    fn spawn(self: *Spawned, src: []const u8) !void {
        self.mem_src = assets.MemoryAssetSource.init(testing.allocator);
        try self.mem_src.put("models/audit.gltf", src);
        self.svc = assets.AssetService.init(testing.allocator);
        try self.svc.registerSource(self.mem_src.descriptor("mem", "memory", 100, 0));
        try render_3d.registerGltfLoaders(&self.svc, render_3d.MODULE_OWNER_ID);
        self.anim_svc = animation.AnimationService.init(testing.allocator);
        self.bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
        self.world = engine.World.init(testing.allocator, @bitCast(@as(u64, 1)));
        const scene_h = try self.svc.load(gltf.GltfScene, "memory://models/audit.gltf");
        self.inst = try render_3d.spawnGltfScene(testing.allocator, &self.world, &self.svc, &self.bridge, scene_h.raw, .{
            .animations = true,
            .animation_service = &self.anim_svc,
        });
    }

    fn deinit(self: *Spawned) void {
        self.inst.deinit(&self.world, &self.svc);
        self.world.deinit();
        self.bridge.deinit();
        self.anim_svc.deinit();
        self.svc.deinit();
        self.mem_src.deinit();
    }
};

fn expectNodeMatrix(comptime matrix: []const u8, expected: [16]f32) !void {
    const src = "{ \"asset\": { \"version\": \"2.0\" }, \"scene\": 0, \"scenes\": [{ \"nodes\": [0] }]," ++
        " \"nodes\": [{ \"name\": \"N\", \"matrix\": " ++ matrix ++ " }] }";
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();
    const local = sp.world.getConst(sp.inst.getNodeEntity(0).?, scene.incremental.LocalTransform3D).?;
    const actual = scene.incremental.trs4(local.*);
    for (expected, actual) |e, a| try testing.expectApproxEqAbs(e, a, 1e-5);
}

test "glTF node matrix with a mirrored axis keeps the mirror" {
    try expectNodeMatrix("[-1,0,0,0, 0,1,0,0, 0,0,1,0, 2,3,4,1]", .{ -1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 2, 3, 4, 1 });
}

test "glTF node matrix with zero scale stays collapsed" {
    // Exporters hide objects by scaling them to zero; the node must not come back at unit scale.
    try expectNodeMatrix("[0,0,0,0, 0,0,0,0, 0,0,0,0, 1,2,3,1]", .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 1 });
}

test "glTF node matrix with one zero-scaled axis keeps the other axes" {
    // Scale (2, 0, 1) after a 90 degree rotation about +z.
    try expectNodeMatrix("[0,2,0,0, 0,0,0,0, 0,0,1,0, 5,0,0,1]", .{ 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 5, 0, 0, 1 });
}

test "glTF sibling nodes with the same name get distinct AnimationTarget ids" {
    var bin: [32]u8 = @splat(0);
    writeF32s(bin[0..8], &.{ 0.0, 1.0 });
    writeF32s(bin[20..24], &.{5.0});
    const src = try gltfWithBuffer(&bin,
        \\  "scene": 0,
        \\  "scenes": [{ "nodes": [0] }],
        \\  "nodes": [{ "name": "Root", "children": [1, 2] }, { "name": "Twin" }, { "name": "Twin" }],
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 8 }, { "buffer": 0, "byteOffset": 8, "byteLength": 24 }],
        \\  "accessors": [
        \\    { "bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR" },
        \\    { "bufferView": 1, "componentType": 5126, "count": 2, "type": "VEC3" }
        \\  ],
        \\  "animations": [{ "samplers": [{ "input": 0, "output": 1 }],
        \\    "channels": [{ "sampler": 0, "target": { "node": 1, "path": "translation" } }] }]
    );
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    const tid_a = sp.world.getConst(sp.inst.getNodeEntity(1).?, animation.AnimationTarget).?.id;
    const tid_b = sp.world.getConst(sp.inst.getNodeEntity(2).?, animation.AnimationTarget).?.id;
    const clip = sp.anim_svc.getClip(sp.inst.clips[0]).?;
    try testing.expect(tid_a != tid_b);
    try testing.expect(clip.sampleTarget(tid_a, 1.0).has_translation);
    // Only node 1 is animated; node 2 must not follow its track.
    try testing.expect(!clip.sampleTarget(tid_b, 1.0).has_translation);
}

test "glTF animation targets get an AnimationRestPose copied from their initial transform" {
    var bin: [32]u8 = @splat(0);
    writeF32s(bin[0..8], &.{ 0.0, 1.0 });
    writeF32s(bin[20..24], &.{5.0});
    const src = try gltfWithBuffer(&bin,
        \\  "scene": 0,
        \\  "scenes": [{ "nodes": [0] }],
        \\  "nodes": [
        \\    { "name": "Root", "children": [1], "translation": [1, 2, 3], "rotation": [0, 0, 0.6, 0.8], "scale": [2, 2, 2] },
        \\    { "name": "Arm", "translation": [0, 4, 0] }
        \\  ],
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 8 }, { "buffer": 0, "byteOffset": 8, "byteLength": 24 }],
        \\  "accessors": [
        \\    { "bufferView": 0, "componentType": 5126, "count": 2, "type": "SCALAR" },
        \\    { "bufferView": 1, "componentType": 5126, "count": 2, "type": "VEC3" }
        \\  ],
        \\  "animations": [{ "samplers": [{ "input": 0, "output": 1 }],
        \\    "channels": [{ "sampler": 0, "target": { "node": 1, "path": "translation" } }] }]
    );
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    // Both the animated node and its un-animated parent are targets, so both carry a rest pose.
    for ([_]usize{ 0, 1 }) |ni| {
        const ent = sp.inst.getNodeEntity(ni).?;
        try testing.expect(sp.world.getConst(ent, animation.AnimationTarget) != null);
        const local = sp.world.getConst(ent, scene.incremental.LocalTransform3D).?;
        const rest = sp.world.getConst(ent, animation.AnimationRestPose).?;
        try testing.expectEqualSlices(f32, &local.translation, &rest.translation);
        try testing.expectEqualSlices(f32, &local.rotation, &rest.rotation);
        try testing.expectEqualSlices(f32, &local.scale, &rest.scale);
    }
    const root_rest = sp.world.getConst(sp.inst.getNodeEntity(0).?, animation.AnimationRestPose).?;
    try testing.expectEqualSlices(f32, &.{ 1, 2, 3 }, &root_rest.translation);
    try testing.expectEqualSlices(f32, &.{ 0, 0, 0.6, 0.8 }, &root_rest.rotation);
    try testing.expectEqualSlices(f32, &.{ 2, 2, 2 }, &root_rest.scale);
    const arm_rest = sp.world.getConst(sp.inst.getNodeEntity(1).?, animation.AnimationRestPose).?;
    try testing.expectEqualSlices(f32, &.{ 0, 4, 0 }, &arm_rest.translation);
}

test "glTF LINES primitives are tagged and not drawn as triangles" {
    var lines = try loadQuadWithMode("1");
    defer lines.deinit();
    try testing.expectEqual(gltf.PrimitiveTopology.lines, lines.meshes[0].primitives[0].topology);
    var points = try loadQuadWithMode("0");
    defer points.deinit();
    try testing.expectEqual(gltf.PrimitiveTopology.points, points.meshes[0].primitives[0].topology);

    var bin: [48]u8 = undefined;
    writeF32s(&bin, &quad_positions);
    const src = try gltfWithBuffer(&bin,
        \\  "scene": 0,
        \\  "scenes": [{ "nodes": [0] }],
        \\  "nodes": [{ "name": "Wire", "mesh": 0 }],
        \\  "bufferViews": [{ "buffer": 0, "byteLength": 48 }],
        \\  "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3" }],
        \\  "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 }, "mode": 1 }] }]
    );
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();
    try testing.expect(sp.world.getConst(sp.inst.getNodeEntity(0).?, render_3d.MeshRef) == null);
}
