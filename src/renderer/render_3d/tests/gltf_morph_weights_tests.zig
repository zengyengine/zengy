//! glTF morph target weight animation import: `weights` channels become clip weights tracks, and the
//! mesh default weights seed the node's `MorphWeights`.

const std = @import("std");
const testing = std.testing;
const engine = @import("engine");
const assets = @import("assets");
const render_3d = @import("render_3d");
const animation = render_3d.animation;
const gltf = render_3d.gltf;

fn writeF32s(dst: []u8, values: []const f32) void {
    for (values, 0..) |v, i| std.mem.writeInt(u32, dst[i * 4 ..][0..4], @bitCast(v), .little);
}

/// A triangle mesh with two morph targets and default weights `[0.25, 0.5]` on node `Face`, animated by one
/// `weights` channel with `interpolation` over keys at t = 0 and t = 1.
fn morphGltf(comptime interpolation: []const u8, keys: []const f32) ![]u8 {
    var bin: [36 + 8 + 4 * 12]u8 = @splat(0);
    writeF32s(bin[0..36], &.{ 0, 0, 0, 1, 0, 0, 0, 1, 0 });
    writeF32s(bin[36..44], &.{ 0.0, 1.0 });
    writeF32s(bin[44..][0 .. keys.len * 4], keys);
    const b64 = try testing.allocator.alloc(u8, std.base64.standard.Encoder.calcSize(bin.len));
    defer testing.allocator.free(b64);
    _ = std.base64.standard.Encoder.encode(b64, &bin);
    return std.fmt.allocPrint(testing.allocator,
        \\{{ "asset": {{ "version": "2.0" }},
        \\  "buffers": [{{ "uri": "data:application/octet-stream;base64,{s}", "byteLength": {d} }}],
        \\  "bufferViews": [
        \\    {{ "buffer": 0, "byteLength": 36 }},
        \\    {{ "buffer": 0, "byteOffset": 36, "byteLength": 8 }},
        \\    {{ "buffer": 0, "byteOffset": 44, "byteLength": {d} }}
        \\  ],
        \\  "accessors": [
        \\    {{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3", "min": [0, 0, 0], "max": [1, 1, 0] }},
        \\    {{ "bufferView": 1, "componentType": 5126, "count": 2, "type": "SCALAR" }},
        \\    {{ "bufferView": 2, "componentType": 5126, "count": {d}, "type": "SCALAR" }}
        \\  ],
        \\  "meshes": [{{ "weights": [0.25, 0.5], "primitives": [{{ "attributes": {{ "POSITION": 0 }},
        \\    "targets": [{{ "POSITION": 0 }}, {{ "POSITION": 0 }}] }}] }}],
        \\  "scene": 0,
        \\  "scenes": [{{ "nodes": [0] }}],
        \\  "nodes": [{{ "name": "Face", "mesh": 0 }}],
        \\  "animations": [{{ "name": "Blink", "samplers": [{{ "input": 1, "output": 2, "interpolation": "{s}" }}],
        \\    "channels": [{{ "sampler": 0, "target": {{ "node": 0, "path": "weights" }} }}] }}]
        \\}}
    , .{ b64, bin.len, keys.len * 4, keys.len, interpolation });
}

const Spawned = struct {
    app: engine.App,
    mem_src: assets.MemoryAssetSource,
    svc: assets.AssetService,
    bridge: render_3d.GltfRuntimeBridge,
    inst: render_3d.SceneInstance,

    /// Initializes in place; `self` must not move afterwards.
    fn spawn(self: *Spawned, src: []const u8) !void {
        self.app = engine.App.init(testing.allocator, .{});
        try self.app.registerModule(animation.module());
        try self.app.initialize();
        self.mem_src = assets.MemoryAssetSource.init(testing.allocator);
        try self.mem_src.put("models/morph.gltf", src);
        self.svc = assets.AssetService.init(testing.allocator);
        try self.svc.registerSource(self.mem_src.descriptor("mem", "memory", 100, 0));
        try render_3d.registerGltfLoaders(&self.svc, render_3d.MODULE_OWNER_ID);
        self.bridge = render_3d.GltfRuntimeBridge.init(testing.allocator);
        const scene_h = try self.svc.load(gltf.GltfScene, "memory://models/morph.gltf");
        self.inst = try render_3d.spawnGltfScene(testing.allocator, &self.app.world, &self.svc, &self.bridge, scene_h.raw, .{
            .animations = true,
            .animation_service = self.animService(),
        });
    }

    fn animService(self: *Spawned) *animation.AnimationService {
        return self.app.resources.get(animation.AnimationService).?;
    }

    fn deinit(self: *Spawned) void {
        self.inst.deinit(&self.app.world, &self.svc);
        self.bridge.deinit();
        self.svc.deinit();
        self.mem_src.deinit();
        self.app.deinit();
    }
};

test "glTF weights channels import as clip weights tracks" {
    const src = try morphGltf("LINEAR", &.{ 0.0, 0.0, 1.0, 0.5 });
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    const face = sp.inst.getNodeEntity(0).?;
    const tid = sp.app.world.getConst(face, animation.AnimationTarget).?.id;
    const clip = sp.animService().getClip(sp.inst.clips[0]).?;
    var found = false;
    for (clip.tracks.items) |track| {
        if (track.target == tid and track.path == .weights) found = true;
    }
    try testing.expect(found);
}

test "glTF weights channels sample their keyframes and drive MorphWeights" {
    const src = try morphGltf("LINEAR", &.{ 0.0, 0.0, 1.0, 0.5 });
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    const face = sp.inst.getNodeEntity(0).?;
    const tid = sp.app.world.getConst(face, animation.AnimationTarget).?.id;
    const clip = sp.animService().getClip(sp.inst.clips[0]).?;
    var out: [2]f32 = undefined;
    try testing.expectEqual(@as(usize, 2), clip.sampleWeights(tid, 0.0, &out));
    try testing.expectEqualSlices(f32, &.{ 0.0, 0.0 }, &out);
    _ = clip.sampleWeights(tid, 1.0, &out);
    try testing.expectEqualSlices(f32, &.{ 1.0, 0.5 }, &out);

    // The node starts from the mesh default weights.
    const initial = sp.app.world.getConst(face, animation.MorphWeights).?;
    try testing.expectEqualSlices(f32, &.{ 0.25, 0.5 }, initial.slice());

    sp.app.world.get(sp.inst.player_entity.?, animation.AnimationPlayer).?.play(sp.inst.clips[0], .once);
    try sp.app.tick(0.5);
    const mw = sp.app.world.getConst(face, animation.MorphWeights).?;
    try testing.expectEqual(@as(usize, 2), mw.count);
    try testing.expectApproxEqAbs(@as(f32, 0.5), mw.weights[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25), mw.weights[1], 1e-5);
}

test "glTF mesh default weights seed MorphWeights.rest_weights for from_rest players" {
    const src = try morphGltf("LINEAR", &.{ 0.0, 0.0, 1.0, 0.5 });
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    const face = sp.inst.getNodeEntity(0).?;
    try testing.expectEqualSlices(f32, &.{ 0.25, 0.5 }, sp.app.world.getConst(face, animation.MorphWeights).?.rest_weights[0..2]);

    const player = sp.app.world.get(sp.inst.player_entity.?, animation.AnimationPlayer).?;
    player.blend_mode = .from_rest;
    player.play(sp.inst.clips[0], .once);
    player.get(sp.inst.clips[0]).?.weight = 0.5;
    try sp.app.tick(0.5);
    // The clip samples (0.5, 0.25) at t = 0.5; at weight 0.5 the result lands halfway from the defaults.
    const mw = sp.app.world.getConst(face, animation.MorphWeights).?;
    try testing.expectApproxEqAbs(@as(f32, 0.375), mw.weights[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.375), mw.weights[1], 1e-5);
}

test "glTF cubic spline weights channels import with a three-part stride" {
    // Per key: in-tangents, values, out-tangents for two morphs; zero tangents.
    const src = try morphGltf("CUBICSPLINE", &.{ 0, 0, 0.0, 0.0, 0, 0, 0, 0, 1.0, 0.5, 0, 0 });
    defer testing.allocator.free(src);
    var sp: Spawned = undefined;
    try sp.spawn(src);
    defer sp.deinit();

    const tid = sp.app.world.getConst(sp.inst.getNodeEntity(0).?, animation.AnimationTarget).?.id;
    const clip = sp.animService().getClip(sp.inst.clips[0]).?;
    var out: [2]f32 = undefined;
    try testing.expectEqual(@as(usize, 2), clip.sampleWeights(tid, 0.5, &out));
    try testing.expectApproxEqAbs(@as(f32, 0.5), out[0], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.25), out[1], 1e-5);
    _ = clip.sampleWeights(tid, 1.0, &out);
    try testing.expectEqualSlices(f32, &.{ 1.0, 0.5 }, &out);
}
